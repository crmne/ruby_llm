# frozen_string_literal: true

require 'digest'
require 'json'
require 'ruby_llm/error'

module RubyLLM
  # A Provider connects RubyLLM to one AI service. It knows where to talk
  # (host, authentication headers, configuration) and which protocol to
  # speak for a given model and request. The wire formats themselves live
  # under RubyLLM::Protocols.
  #
  # Subclass Provider to support a new service, then make it available
  # with ::register:
  #
  #   class Acme < RubyLLM::Provider
  #     protocol :chat_completions, RubyLLM::Protocols::ChatCompletions
  #
  #     def self.configuration_options
  #       %i[acme_api_key]
  #     end
  #
  #     def api_base
  #       'https://api.acme.ai/v1'
  #     end
  #
  #     def headers
  #       { 'Authorization' => "Bearer #{@config.acme_api_key}" }
  #     end
  #   end
  #
  #   RubyLLM::Provider.register :acme, Acme
  #
  # See the custom providers guide for the full walkthrough.
  class Provider
    include Support::Inspectable

    BATCH_RATE_BY_COMPONENT = {
      input: :input_per_million,
      output: :output_per_million,
      cache_read: :cache_read_input_per_million,
      cache_write: :cache_write_input_per_million,
      thinking: :reasoning_output_per_million
    }.freeze
    private_constant :BATCH_RATE_BY_COMPONENT

    # The Configuration the provider was built with.
    attr_reader :config

    attr_reader :connection # :nodoc:

    def initialize(config) # :nodoc:
      @config = config
      ensure_configured!
      @connection = Transport::Connection.new(self, @config)
    end

    # Returns the base URL that relative endpoint paths resolve against.
    # The base implementation raises NotImplementedError, so every
    # subclass must define it.
    #
    #   def api_base
    #     @config.acme_api_base || 'https://api.acme.ai/v1'
    #   end
    #
    def api_base
      raise NotImplementedError
    end

    # Returns the headers merged into every request. The default is an
    # empty hash. Override to supply authentication.
    #
    #   def headers
    #     { 'Authorization' => "Bearer #{@config.acme_api_key}" }
    #   end
    #
    def headers
      {}
    end

    # The configuration's request_headers with #headers over them, for
    # requests that bypass the provider's connection.
    def request_headers # :nodoc:
      Faraday::Utils::Headers.new.merge!(@config.request_headers).merge!(headers).to_h
    end

    # Returns how many seconds the service asked us to wait before
    # retrying a rate-limited request, or +nil+ when the response carries
    # no timing information. The retry middleware already honors the
    # standard <tt>Retry-After</tt> header; override this to read
    # provider-specific rate-limit headers or the error body.
    #
    #   def retry_delay(response)
    #     response.response_headers['x-acme-ratelimit-reset']&.to_f
    #   end
    #
    def retry_delay(_response)
      nil
    end

    # Returns the provider slug, delegating to ::slug.
    def slug
      self.class.slug
    end

    # Returns the human-readable provider name, delegating to
    # ::display_name.
    def name # :nodoc:
      self.class.display_name
    end

    def capabilities # :nodoc:
      self.class.capabilities
    end

    def configuration_requirements # :nodoc:
      self.class.configuration_requirements
    end

    def same_credentials?(other) # :nodoc:
      settings == other.settings
    end

    def transcription_done_event_required? # :nodoc:
      false
    end

    def original_image_detail? # :nodoc:
      false
    end

    def protocols # :nodoc:
      self.class.protocols
    end

    # Returns the protocol class to use for +model+. Override to route
    # between registered protocols per model or request operation. An
    # explicit <tt>protocol:</tt> override on the chat or the provider's
    # <tt><slug>_protocol</tt> configuration option takes precedence
    # over this hook.
    #
    #   def protocol_for(model, **)
    #     model.id.match?(/audio|realtime/) ? protocols[:chat_completions] : super
    #   end
    #
    def protocol_for(_model, **)
      default_protocol
    end

    def complete(messages, tools:, temperature:, model:, provider_options: {}, headers: {}, schema: nil, # :nodoc:
                 max_output_tokens: nil, thinking: nil, citations: false, caching: nil, tool_prefs: nil,
                 protocol: nil, before_request: [], usage_recorder: nil, progress_recorder: nil,
                 provider_tools: [], compaction: nil, end_user: nil, &)
      protocol_class = resolve_protocol(protocol, model, tools:, schema:, thinking:, tool_prefs:, citations:,
                                                         provider_tools:, messages:)
      protocol_class.new(self, model).complete(
        messages,
        tools: tools,
        provider_tools: provider_tools,
        tool_prefs: tool_prefs,
        temperature: temperature,
        max_output_tokens: max_output_tokens,
        provider_options: provider_options,
        headers: headers,
        schema: schema,
        thinking: thinking,
        citations: citations,
        caching: caching,
        compaction: compaction,
        end_user: end_user,
        before_request: before_request,
        usage_recorder: usage_recorder,
        progress_recorder: progress_recorder,
        &
      )
    end

    def tool_search?(model, protocol: nil) # :nodoc:
      preprocessing_protocol(protocol, model).tool_search?
    end

    def program_waiting?(messages, model:, protocol: nil) # :nodoc:
      preprocessing_protocol(protocol, model).program_waiting?(messages)
    end

    def background_tool_calls?(model, protocol: nil) # :nodoc:
      preprocessing_protocol(protocol, model).background_tool_calls?
    end

    def server_compaction?(compaction, model:, protocol: nil) # :nodoc:
      preprocessing_protocol(protocol, model).server_compaction?(compaction)
    end

    def manual_compaction?(compaction, model:, protocol: nil) # :nodoc:
      resolve_protocol(protocol, model).new(self, model).manual_compaction?(compaction)
    end

    def skipped_tool_call_error(tool_call, model:, protocol: nil) # :nodoc:
      resolve_protocol(protocol, model).new(self, model).skipped_tool_call_error(tool_call)
    end

    def closes_tool_sequence?(tool_call, response, model:, protocol: nil) # :nodoc:
      resolve_protocol(protocol, model).new(self, model).closes_tool_sequence?(tool_call, response)
    end

    def computer_tool(computer, call, model:, protocol: nil) # :nodoc:
      family = resolve_protocol(protocol, model, tools: { computer: })
      family.computer_tool(computer, call) if family.respond_to?(:computer_tool)
    end

    def tool_approval_response(tool_call, approved:, model:, protocol: nil, note: nil) # :nodoc:
      resolve_protocol(protocol, model).new(self, model).tool_approval_response(tool_call, approved:, note:)
    end

    def compact(messages, model:, protocol: nil, headers: {}, before_request: [], usage_recorder: nil) # :nodoc:
      resolve_protocol(protocol, model).new(self, model).compact(
        messages, headers:, before_request:, usage_recorder:
      )
    end

    def render(messages, tools:, temperature:, model:, provider_options: {}, schema: nil, thinking: nil, # :nodoc:
               max_output_tokens: nil, citations: false, caching: nil, tool_prefs: nil, protocol: nil,
               before_request: [], provider_tools: [], compaction: nil, end_user: nil)
      protocol_class = resolve_protocol(protocol, model, tools:, schema:, thinking:, tool_prefs:, citations:,
                                                         provider_tools:, messages:)
      protocol_class.new(self, model).render(messages, tools:, provider_tools:, tool_prefs:, temperature:,
                                                       max_output_tokens:, provider_options:, schema:, thinking:,
                                                       citations:, caching:, compaction:, end_user:, before_request:)
    end

    def count_tokens(messages, model:, tools: {}, tool_prefs: nil, thinking: nil, schema: nil, # :nodoc:
                     citations: false, caching: nil, protocol: nil)
      protocol_class = resolve_protocol(protocol, model, tools:, schema:, thinking:, tool_prefs:, citations:)
      protocol_class.new(self, model).count_tokens(messages, tools:, tool_prefs:, thinking:, schema:, citations:,
                                                             caching:)
    end

    def fallback_caching(caching, model:, protocol: nil) # :nodoc:
      preprocessing_protocol(protocol, model).fallback_caching(caching)
    end

    def cache_key?(model:, protocol: nil) # :nodoc:
      preprocessing_protocol(protocol, model).cache_key?
    end

    def preprocess_messages(messages, model:, protocol: nil, unsupported_attachment: nil) # :nodoc:
      preprocessor = preprocessing_protocol(protocol, model)
      messages.map { |message| preprocessor.preprocess_message(message, unsupported_attachment:) }
    end

    def discard_missing_uploads(messages, error, model:, protocol: nil) # :nodoc:
      preprocessing_protocol(protocol, model).discard_missing_uploads(messages, error)
    end

    def batches? # :nodoc:
      batch_protocol.public_method_defined?(:create_batch)
    end

    def create_batch(requests) # :nodoc:
      protocol = batch_protocol_for(requests)
      ensure_batches_supported!(protocol)
      protocol.new(self).create_batch(requests).merge(batch_protocol: protocol)
    end

    def find_batch(id) # :nodoc:
      ensure_batches_supported!
      batch_protocol.new(self).find_batch(id)
    end

    def cancel_batch(id) # :nodoc:
      ensure_batches_supported!
      batch_protocol.new(self).cancel_batch(id)
    end

    def batch_results(id, batch_protocol: nil, &) # :nodoc:
      protocol = resolve_batch_protocol(batch_protocol) || self.batch_protocol
      ensure_batches_supported!(protocol)
      protocol.new(self).batch_results(id, &)
    end

    def batch_status(raw_status, completed:, batch_protocol: nil) # :nodoc:
      protocol = resolve_batch_protocol(batch_protocol) || self.batch_protocol
      ensure_batches_supported!(protocol)
      parser = protocol.new(self)
      return parser.send(:parse_batch_status, raw_status, completed:) if parser.respond_to?(:parse_batch_status, true)

      completed ? :succeeded : :pending
    end

    def batch_cost(tokens, model:, category: :text_tokens) # :nodoc:
      standard = Cost.new(tokens:, model:, category:)
      return standard if tokens.reported_cost || model.nil?

      pricing = model.pricing.public_send(category)
      batch_tier = pricing.batch unless long_context_pricing?(pricing, tokens)
      batch = Cost.new(tokens:, model:, category:, tier: :batch) if batch_tier
      amounts = batch_cost_amounts(standard:, batch:, batch_tier:, model:)
      Cost.new(amounts:, missing: batch_cost_missing(amounts, standard), reported: standard.tokens?)
    end

    def batch_cost_missing(amounts, standard) # :nodoc:
      amounts.filter_map do |component, amount|
        component if amount.nil? && (standard.missing?(component) || standard.public_send(component)&.positive?)
      end
    end

    def batch_cost_amounts(standard:, batch:, batch_tier:, model:) # :nodoc:
      BATCH_RATE_BY_COMPONENT.to_h do |component, rate|
        amount = if batch_tier&.public_send(rate)
                   batch.public_send(component)
                 else
                   value = standard.public_send(component)
                   multiplier = batch_cost_multiplier(model:, component:)
                   value * multiplier if value && multiplier
                 end
        [component, amount]
      end
    end

    def batch_cost_multiplier(**) = nil # :nodoc:

    def long_context_pricing?(pricing, tokens) # :nodoc:
      pricing.long_context &&
        pricing.long_context_threshold &&
        tokens.input.to_i + tokens.cache_read.to_i + tokens.cache_write.to_i > pricing.long_context_threshold
    end

    def batch_protocol_name(protocol) # :nodoc:
      protocols.key(protocol)&.to_s
    end

    def files? # :nodoc:
      protocols.key?(:files)
    end

    # Returns a String naming the account that owns the files this provider
    # uploads, or +nil+ to keep each upload within the process that made it.
    # The base implementation returns +nil+. Rails chats reuse an upload in
    # later processes only under the same identity, so build it from what
    # decides where uploaded files live, such as the endpoint and API key,
    # an organization or project, or a storage bucket. Digest anything
    # secret, and leave out credentials that rotate, such as session tokens:
    #
    #   def account_identity
    #     Digest::SHA256.hexdigest([api_base, @config.acme_api_key].join("\0"))
    #   end
    def account_identity
      nil
    end

    def list_models # :nodoc:
      listing_protocol.new(self).list_models
    end

    def tokenize(text, model:) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :tokenize)
      protocol.new(self, model).tokenize(text, model: model_id_for(model))
    end

    def embed(text, model:, dimensions:, task_type: nil, title: nil, with: nil, provider_options: {}) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :embed).new(self, model)
      protocol.reject_options(:embed, task_type:, title:)
      protocol.embed(text, model: model_id_for(model), dimensions:, task_type:, title:, with:, provider_options:)
    end

    def render_embedding(text, model:, dimensions: nil) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :embed)
      protocol.new(self, model).render_embedding(text, model: model_id_for(model), dimensions:)
    end

    def moderate(input, model:, with: [], provider_options: {}) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :moderate)
      protocol.new(self, model).moderate(input, model: model_id_for(model), with:, provider_options:)
    end

    def research_later(prompt, **) # :nodoc:
      fetch_protocol(:research).new(self).create_research_job(prompt, **)
    end

    def find_research_job(id) # :nodoc:
      fetch_protocol(:research).new(self).find_research_job(id)
    end

    def paint(prompt, model:, size:, count: nil, with: nil, mask: nil, provider_options: {}) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :paint).new(self, model)
      protocol.reject_options(:paint, count: (count if count.to_i > 1))
      protocol.paint(prompt, model: model_id_for(model), size:, count:, with:, mask:, provider_options:)
    end

    def animate_later(prompt, model:, with: nil, extend: nil, provider_options: {}) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :animate)
      protocol.new(self, model).animate_later(prompt, model: model_id_for(model), with:, extend:, provider_options:)
    end

    def find_video_job(id, model:) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :animate)
      protocol.new(self, model).find_video_job(id, model: model_id_for(model))
    end

    def speak(input, model:, voice:, format:, voice_sample: nil, provider_options: {}, &) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :speak).new(self, model)
      if voice_sample
        provider_options = Support::Utils.deep_merge(protocol.render_voice_sample(voice_sample), provider_options)
      end
      protocol.speak(input, model: model_id_for(model), voice:, format:, provider_options:, &)
    end

    def compose(prompt, model:, duration: nil, format: nil, with: nil, provider_options: {}, &) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :compose).new(self, model)
      protocol.reject_options(:compose, duration:, with: (with unless Support::Utils.to_safe_array(with).empty?))
      protocol.compose(prompt, model: model_id_for(model), duration:, format:, with:, provider_options:, &)
    end

    def transcribe(audio_file, model:, language:, format: nil, timestamps: nil, speaker_names: nil, # :nodoc:
                   speaker_references: nil, provider_options: {}, prompt: nil, temperature: nil, &)
      protocol = resolve_protocol(nil, model, operation: :transcribe).new(self, model)
      protocol.reject_options(:transcribe, format:, temperature:, prompt:, speaker_names:, speaker_references:,
                                           named_speakers: (speaker_names unless Array(speaker_names).empty?))
      options = protocol.render_transcription_options(timestamps:, format:, streaming: block_given?)
      provider_options = Support::Utils.deep_merge(options, provider_options)
      protocol.transcribe(audio_file, model: model_id_for(model), language:, format:, speaker_names:,
                                      speaker_references:, provider_options:, prompt:, temperature:, &)
    end

    def ocr(file, model:, pages: nil, provider_options: {}) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :ocr)
      protocol.new(self, model).ocr(file, model: model_id_for(model), pages:, provider_options:)
    end

    def rerank(query, documents, model:, top_n: nil, provider_options: {}) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :rerank)
      protocol.new(self, model).rerank(query, documents, model: model_id_for(model), top_n:, provider_options:)
    end

    def search(query, limit: nil, domains: nil, recency: nil, provider_options: {}) # :nodoc:
      protocol = web_protocol('web search')
      protocol.reject_options(:search, limit:, domains:, recency:)
      protocol.search(query, limit:, domains:, recency:, provider_options:)
    end

    def fetch(url, provider_options: {}) # :nodoc:
      web_protocol('web page fetching').fetch(url, provider_options:)
    end

    def judge(input, questions:, model:, with: [], provider_options: {}) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :judge)
      protocol.new(self, model).judge(input, questions:, model: model_id_for(model), with:, provider_options:)
    end

    def upload_file(file, filename: nil, purpose: nil, expires_in: nil, uri: nil, content_type: nil, # :nodoc:
                    provider_options: {})
      protocol = files_protocol
      options = { filename:, purpose:, expires_in:, uri:, content_type:, provider_options: }.compact

      protocol.reject_options(:upload, purpose:, expires_in:, uri:)
      protocol.upload(file, **options)
    end

    def cache_content(content, model:, ttl: nil, instructions: nil, with: nil) # :nodoc:
      protocol = resolve_protocol(nil, model, operation: :cache)
      protocol.new(self, model).cache_content(
        content, model: model_id_for(model), ttl:, instructions:, with:
      )
    end

    def find_cache(name) # :nodoc:
      default_protocol.new(self).find_cache(name)
    end

    def delete_cache(name) # :nodoc:
      default_protocol.new(self).delete_cache(name)
    end

    def extend_cache(name, ttl:) # :nodoc:
      default_protocol.new(self).extend_cache(name, ttl:)
    end

    def find_file(file_id) = files_protocol.find(file_id) # :nodoc:
    def download_file(file_id) = files_protocol.download(file_id) # :nodoc:
    def list_file_uris(uri) = files_protocol.list_uris(uri) # :nodoc:

    def list_files(uri: nil) # :nodoc:
      files_protocol('file listing').tap { |protocol| protocol.reject_options(:list, uri:) }.list(uri:)
    end

    def delete_file(file_id) # :nodoc:
      Protocol::StoredUploads.delete_file(self, files_protocol('file deletion'), file_id)
    end

    def create_vector_store(...) = vector_stores_protocol.create(...) # :nodoc:
    def find_vector_store(...) = vector_stores_protocol.find(...) # :nodoc:
    def list_vector_stores = vector_stores_protocol.list # :nodoc:
    def delete_vector_store(...) = vector_stores_protocol.delete(...) # :nodoc:
    def add_vector_store_document(...) = vector_stores_protocol.add(...) # :nodoc:
    def remove_vector_store_document(...) = vector_stores_protocol.remove(...) # :nodoc:
    def list_vector_store_documents(...) = vector_stores_protocol.documents(...) # :nodoc:

    def create_voice(sample, **) = voices_protocol.create(sample, **) # :nodoc:
    def find_voice(id) = voices_protocol.find(id) # :nodoc:
    def list_voices = voices_protocol.list # :nodoc:
    def delete_voice(id) = voices_protocol.delete(id) # :nodoc:

    def settings # :nodoc:
      self.class.configuration_options.map { |option| config.public_send(option) } << config.request_headers
    end

    def configured? # :nodoc:
      self.class.configured?(@config)
    end

    def local? # :nodoc:
      self.class.local?
    end

    def assume_models_exist? # :nodoc:
      self.class.assume_models_exist?
    end

    def parse_error(response) # :nodoc:
      body = parse_error_body(response)
      return unless body

      case body
      when Hash
        error_part_message(body)
      when Array
        messages = body.filter_map { |part| error_part_message(part) }.reject(&:empty?)
        messages.join('. ') unless messages.empty?
      else
        body
      end
    end

    # Returns the Error subclass for an HTTP +status+ the provider uses in its
    # own way, or +nil+ to use the shared status mapping.
    def error_class_for(_status) # :nodoc:
      nil
    end

    # Returns the status a response sent as a success really means, for a
    # provider that reports failures in a 2xx body, or +nil+.
    def error_status(_response) # :nodoc:
      nil
    end

    # Returns the provider's code for an error +response+, such as
    # <tt>"invalid_request_error"</tt>, from the body's +code+, +status+,
    # or +type+ under +error+, or its +code+ or +type+, or +nil+. Override
    # when the provider names its errors elsewhere.
    def parse_error_code(response) # :nodoc:
      body = parse_error_body(response)
      body = body.find { |part| part.is_a?(Hash) } if body.is_a?(Array)
      return unless body.is_a?(Hash)

      error = body['error']
      candidates = error.is_a?(Hash) ? error.values_at('code', 'status', 'type') : []
      candidates << body['code']
      candidates << body['type'] unless body['type'] == 'error'
      candidates.find { |candidate| candidate.is_a?(String) && candidate.match?(Error::ERROR_CODE) }
    end

    class << self
      attr_reader :default_protocol # :nodoc:
      attr_writer :slug # :nodoc:

      # Returns the provider slug, a short lowercase string that
      # identifies the provider and prefixes its configuration keys.
      # Set by ::register, or derived from the class name.
      def slug
        @slug ||= to_s.split('::').last.downcase
      end

      # Returns the human-readable provider name, derived from the
      # class name. Override for custom branding.
      def display_name
        to_s.split('::').last
      end

      # Returns the provider's narrow model capability augmenter, or +nil+
      # when models.dev and the provider listing are sufficient.
      def capabilities
        nil
      end

      # Returns the thinking options that turn thinking off for +model_id+, or
      # +nil+ when the provider has no off control beyond the model registry.
      def thinking_off_control(_model_id) # :nodoc:
        nil
      end

      # Returns the multiple of the input price that a prompt cache write
      # with lifetime +ttl+ costs on +model_id+, or +nil+ when the
      # registry's cache-write price applies. Providers whose models.dev
      # cache-write price covers only the default lifetime override it.
      def cache_write_input_multiplier(_model_id, _ttl) # :nodoc:
        nil
      end

      def models_dev_alias(_model_id, _models_dev_by_key, _provider_model = nil) # :nodoc:
        nil
      end

      # The id RubyLLM registers for a models.dev entry. Providers whose
      # catalog spells ids differently from models.dev override this.
      def models_dev_model_id(id) # :nodoc:
        id
      end

      # The models.dev provider ids whose catalogs list this provider's
      # models. Empty for a provider models.dev does not list.
      def models_dev_provider_ids # :nodoc:
        []
      end

      # The provider's +gen_ai.provider.name+ in the OpenTelemetry GenAI
      # conventions. Providers the conventions name differently override this.
      def open_telemetry_name # :nodoc:
        slug
      end

      # Returns the configuration keys that must be set before the
      # provider is usable. The base implementation returns an empty
      # array.
      #
      #   def self.configuration_requirements
      #     %i[acme_api_key]
      #   end
      #
      def configuration_requirements
        []
      end

      # Returns every configuration key the provider contributes.
      # ::register defines a Configuration accessor for each one.
      # The base implementation returns an empty array.
      #
      #   def self.configuration_options
      #     %i[acme_api_key acme_api_base]
      #   end
      #
      def configuration_options
        []
      end

      # Returns whether the provider talks to a locally hosted service.
      # The base implementation returns +false+. Local providers such as
      # Ollama return +true+.
      def local?
        false
      end

      def remote? # :nodoc:
        !local?
      end

      # Returns whether the provider accepts model ids missing from the
      # model registry. The base implementation returns +false+.
      def assume_models_exist?
        false
      end

      # Returns whether +operation+ requires an inference model. Web search
      # and fetch run on the provider's own endpoints. Override for other
      # endpoints that operate on an explicitly configured resource.
      def model_required?(operation: nil) # :nodoc:
        !%i[search fetch].include?(operation)
      end

      def configured?(config) # :nodoc:
        configuration_requirements.all? { |req| config.send(req) }
      end

      # Registers +protocol_class+ under +name+. The first registered
      # protocol becomes the provider's default. Pass +batches:+ to compose
      # batch operations into the registered protocol.
      #
      #   protocol :chat_completions, ChatCompletions
      #   protocol :responses, Protocols::Responses, batches: Protocols::Responses::Batches
      #
      def protocol(name, protocol_class, batches: nil)
        @default_protocol = name.to_sym if protocols.empty?
        protocols[name.to_sym] = batches ? Class.new(protocol_class) { include batches } : protocol_class
      end

      def protocols # :nodoc:
        @protocols ||= {}
      end

      # Returns the part of +message+ that holds its answer, as read by the
      # first of the provider's protocols that marks parts of a turn as
      # intermediate, or +nil+ when none does. Such a protocol defines
      # +parse_answer_text(message)+ as a class method.
      def answer_text(message) # :nodoc:
        protocols.each_value.lazy.filter_map do |protocol|
          protocol.parse_answer_text(message) if protocol.respond_to?(:parse_answer_text)
        end.first
      end

      # Returns the pages hosted web searches used for +message+, as read by
      # each of the provider's protocols that reports them. Such a protocol
      # defines +parse_web_sources(message)+ as a class method.
      def web_sources(message) # :nodoc:
        protocols.each_value.flat_map do |protocol|
          protocol.respond_to?(:parse_web_sources) ? protocol.parse_web_sources(message) : []
        end
      end

      # Registers +provider_class+ under the slug +name+, making it
      # available to RubyLLM.chat and the other top-level helpers.
      # Stamps the class's slug, adds it to ::providers, and defines a
      # Configuration accessor for each of its configuration options. A
      # provider gem may pass the path to its bundled model catalog.
      #
      #   RubyLLM::Provider.register :acme, RubyLLM::Providers::Acme
      #   RubyLLM::Provider.register :acme, RubyLLM::Providers::Acme,
      #                              models: File.expand_path('../../../models.json', __dir__)
      #
      def register(name, provider_class, models: nil)
        provider_class.slug = name.to_s
        providers[name.to_sym] = provider_class
        models ? model_registry_files[name.to_sym] = models : model_registry_files.delete(name.to_sym)
        RubyLLM::Configuration.register_provider_options(provider_class.configuration_options + [:"#{name}_protocol"])
      end

      def resolve(name) # :nodoc:
        providers[name.to_sym]
      end

      def resolve!(name) # :nodoc:
        providers[name.to_sym] ||
          raise(Error, "Unknown provider: #{name.inspect}. Available providers: #{providers.keys.join(', ')}")
      end

      # Resolves +model_id+ to the id the registry stores it under for this
      # provider. Defaults to the id unchanged; providers whose catalog ids
      # differ from their request ids (Bedrock's region prefixes) override it.
      def resolve_registry_id(model_id, _models, _config = nil) # :nodoc:
        model_id
      end

      # Returns the id of the model that the deployment named +model_id+
      # runs, or +nil+ when +model_id+ is not a declared deployment.
      # Providers whose requests name deployments override it.
      def deployed_model_id(_model_id, _config = nil) # :nodoc:
        nil
      end

      # Returns the global registry of providers, a hash mapping slug
      # symbols to provider classes.
      def providers
        @providers ||= {}
      end

      def model_registry_files # :nodoc:
        @model_registry_files ||= {}
      end

      def configured_providers(config) # :nodoc:
        providers.select do |_slug, provider_class|
          provider_class.configured?(config)
        end.values
      end

      def configured_remote_providers(config) # :nodoc:
        providers.select do |_slug, provider_class|
          provider_class.remote? && provider_class.configured?(config)
        end.values
      end
    end

    private

    def ensure_batches_supported!(protocol = batch_protocol)
      raise Error, "#{slug} doesn't support batch requests" unless protocol.public_method_defined?(:create_batch)
    end

    def files_protocol(feature = 'file uploads')
      raise Error, "#{slug} doesn't support #{feature}" unless files?

      protocols.fetch(:files).new(self)
    end

    def vector_stores_protocol
      raise Error, "#{slug} doesn't support vector stores" unless protocols.key?(:vector_stores)

      protocols.fetch(:vector_stores).new(self)
    end

    def voices_protocol
      raise Error, "#{slug} doesn't support custom voices" unless protocols.key?(:voices)

      protocols.fetch(:voices).new(self)
    end

    def resolve_protocol(name, model, **request)
      explicit = name || configured_protocol
      explicit ? fetch_protocol(explicit) : protocol_for(model, **request)
    end

    def preprocessing_protocol(protocol, model)
      resolve_protocol(protocol, model, tools: {}, schema: nil, thinking: nil, tool_prefs: nil, citations: false)
        .new(self, model)
    end

    def default_protocol
      fetch_protocol(configured_protocol || self.class.default_protocol)
    end

    def web_protocol(label)
      raise Error, "#{name} doesn't support #{label}" unless protocols.key?(:web)

      protocols[:web].new(self)
    end

    # The model catalog lives at the provider's own listing endpoint, which
    # the chat protocol override has no say over.
    def listing_protocol
      fetch_protocol(self.class.default_protocol)
    end

    def batch_protocol
      fetch_protocol(self.class.default_protocol)
    end

    def batch_protocol_for(_requests)
      batch_protocol
    end

    def batch_protocol_for_name(name)
      protocol = protocols[name.to_sym]
      protocol if protocol&.public_method_defined?(:create_batch)
    end

    def resolve_batch_protocol(protocol)
      return protocol if protocol.is_a?(Module)

      protocol && batch_protocol_for_name(protocol)
    end

    def configured_protocol
      @config.send(:"#{slug}_protocol")
    end

    def fetch_protocol(name)
      if protocols.empty?
        raise Error, "#{self.class.display_name} has no protocols. A provider subclass does not inherit its " \
                     'parent\'s protocols, so declare them with `protocol`.'
      end

      protocols.fetch(name.to_sym) do
        raise Error, "#{name} is not a protocol of #{self.class.display_name}. Available: #{protocols.keys.join(', ')}"
      end
    end

    def model_id_for(model)
      model.respond_to?(:id) ? model.id : model
    end

    # Returns the base URL +setting+ holds, or +default+, as given. Raises
    # when it has no http(s) scheme or ends in one of the provider's
    # +endpoints+, since RubyLLM adds those paths itself.
    def configured_api_base(setting, default = nil, example: default, endpoints: nil)
      value = @config.public_send(setting) || default
      endpoint = value.to_s.sub(/[?#].*/, '').chomp('/')[endpoints] if endpoints
      return value if value.to_s.match?(%r{\Ahttps?://[^/?#]}i) && !endpoint

      raise ConfigurationError, "#{setting} should look like #{example}" \
                                "#{endpoint ? " (without #{endpoint})" : ', starting with http:// or https://'}, " \
                                "got #{value.inspect}"
    end

    def account_digest(*parts)
      headers = @config.request_headers.map { |name, value| [name.downcase, value] }.sort
      Digest::SHA256.hexdigest([*parts, *headers.flatten].join("\0"))
    end

    def try_parse_json(maybe_json)
      return maybe_json unless maybe_json.is_a?(String)

      JSON.parse(maybe_json)
    rescue JSON::ParserError
      maybe_json
    end

    def parse_error_body(response)
      body = response.body
      return if body.nil? || (body.respond_to?(:empty?) && body.empty?)

      try_parse_json(body)
    end

    def error_part_message(part)
      return part.to_s unless part.is_a?(Hash)

      error = part['error']
      return error if error.is_a?(String)

      detail = part['detail']
      messages = [error, part, detail].filter_map { |source| source['message'] if source.is_a?(Hash) }
      [*messages, detail].find { |message| message.is_a?(String) } || validation_detail_message(detail)
    end

    def validation_detail_message(detail)
      return unless detail.is_a?(Array)

      messages = detail.filter_map { |error| format_validation_error(error) }
      messages.join('; ') unless messages.empty?
    end

    def format_validation_error(error)
      return unless error.is_a?(Hash)

      text = [Array(error['loc']).join('.'), error['msg']&.to_s].compact.reject(&:empty?).join(': ')
      text unless text.empty?
    end

    def ensure_configured!
      return if configured?

      missing = configuration_requirements.reject { |req| @config.send(req) }
      config_block = <<~RUBY
        RubyLLM.configure do |config|
          #{missing.map { |key| "config.#{key} = ENV['#{key.to_s.upcase}']" }.join("\n  ")}
        end
      RUBY

      raise ConfigurationError,
            "#{name} provider is not configured. Add this to your initialization:\n\n#{config_block}"
    end

    def inspect_attributes # :nodoc:
      { slug: slug }
    end
  end
end
