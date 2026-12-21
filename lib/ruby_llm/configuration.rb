# frozen_string_literal: true

require 'logger'

module RubyLLM
  # A Configuration holds every RubyLLM setting: provider credentials,
  # default models, timeouts, retries, logging, and the model registry.
  # The global instance is yielded by RubyLLM.configure and available as
  # RubyLLM.config.
  #
  #   RubyLLM.configure do |config|
  #     config.openai_api_key = ENV['OPENAI_API_KEY']
  #     config.anthropic_api_key = ENV['ANTHROPIC_API_KEY']
  #   end
  #
  # RubyLLM.context yields an isolated copy for per-request or per-tenant
  # overrides.
  #
  # Provider credentials such as +openai_api_key+ are declared by each
  # provider. See https://rubyllm.com/configuration-providers/ for
  # provider credentials and endpoint settings.
  #
  # Assigning an empty or whitespace-only string to any option stores
  # +nil+, so unset environment variables behave as if the option was
  # never set.
  class Configuration
    SECRET_OPTION = /_(key|secret|token|credentials)\z/ # :nodoc:
    SECRET_HEADER = /(?:\A|[-_])(?:key|secret|token|authorization)\z/i # :nodoc:

    class << self
      def option(key, default = nil, &normalize) # :nodoc:
        key = key.to_sym
        return if options.include?(key)

        attr_reader key

        define_method("#{key}=") do |value|
          value = nil if value.is_a?(String) && value.strip.empty?
          value = normalize.call(value) if normalize
          instance_variable_set(:"@#{key}", value)
          @revision = @revision.to_i + 1
        end

        option_keys << key
        defaults[key] = default
      end

      def register_provider_options(options) # :nodoc:
        Array(options).each { |key| option(key, nil) }
      end

      # Returns the names of all declared options as an array of symbols,
      # including options registered by providers.
      def options
        option_keys.dup
      end

      private

      def option_keys = @option_keys ||= []
      def defaults = @defaults ||= {}
      private :option
    end

    # System-level options are declared here.
    # Provider-specific options are declared in each provider class via
    # `self.configuration_options` and registered through Provider.register.

    ##
    # :attr_accessor: default_model
    #
    # The model id used by RubyLLM.chat when no model is given.
    # Default: <tt>'gpt-6.1-sol'</tt>.
    option :default_model, 'gpt-6.1-sol'

    ##
    # :attr_accessor: default_embedding_model
    #
    # The model id used by RubyLLM.embed when no model is given.
    # Default: <tt>'text-embedding-3-small'</tt>.
    option :default_embedding_model, 'text-embedding-3-small'

    ##
    # :attr_accessor: default_moderation_model
    #
    # The model id used by RubyLLM.moderate when no model is given.
    # Default: <tt>'omni-moderation-latest'</tt>.
    option :default_moderation_model, 'omni-moderation-latest'

    ##
    # :attr_accessor: default_judgment_model
    #
    # The model id used by RubyLLM.judge and Judge when no model is given.
    # Default: <tt>'jev-latest'</tt>.
    option :default_judgment_model, 'jev-latest'

    ##
    # :attr_accessor: default_image_model
    #
    # The model id used by RubyLLM.paint when no model is given.
    # Default: <tt>'gpt-image-2'</tt>.
    option :default_image_model, 'gpt-image-2'

    ##
    # :attr_accessor: default_speech_model
    #
    # The model id used by RubyLLM.speak when no model is given.
    # Default: <tt>'gpt-4o-mini-tts-2025-12-15'</tt>.
    option :default_speech_model, 'gpt-4o-mini-tts-2025-12-15'

    ##
    # :attr_accessor: default_composition_model
    #
    # The model id used by RubyLLM.compose when no model is given.
    # Default: <tt>'lyria-3.5'</tt>.
    option :default_composition_model, 'lyria-3.5'

    ##
    # :attr_accessor: default_transcription_model
    #
    # The model id used by RubyLLM.transcribe when no model is given.
    # Default: <tt>'gpt-transcribe'</tt>.
    option :default_transcription_model, 'gpt-transcribe'

    ##
    # :attr_accessor: default_ocr_model
    #
    # The model id used by RubyLLM.ocr when no model is given.
    # Default: <tt>'mistral-ocr-latest'</tt>.
    option :default_ocr_model, 'mistral-ocr-latest'

    ##
    # :attr_accessor: default_video_model
    #
    # The model id used by RubyLLM.animate when no model is given.
    # Default: <tt>'grok-imagine-video-1.5'</tt>.
    option :default_video_model, 'grok-imagine-video-1.5'

    ##
    # :attr_accessor: default_search_provider
    #
    # The provider used by RubyLLM.search when no provider is given, as a
    # Symbol. Default: +nil+, so RubyLLM.search needs a +provider:+ until
    # you set one.
    option(:default_search_provider) { |provider| provider&.to_sym }

    ##
    # :attr_accessor: default_fetch_provider
    #
    # The provider used by RubyLLM.fetch when no provider is given, as a
    # Symbol. Default: +nil+, so RubyLLM.fetch needs a +provider:+ until
    # you set one.
    option(:default_fetch_provider) { |provider| provider&.to_sym }

    ##
    # :attr_accessor: video_generation_timeout
    #
    # Seconds RubyLLM.animate waits for a video job to finish before
    # raising an error. Default: 600.
    option :video_generation_timeout, 600

    ##
    # :attr_accessor: video_generation_poll_interval
    #
    # Seconds between status polls while RubyLLM.animate waits for a
    # video job. Default: 5.
    option :video_generation_poll_interval, 5

    ##
    # :attr_accessor: model_registry_file
    #
    # Path of the writable JSON cache holding the model registry. Defaults
    # to the operating system's user cache directory. The copy bundled with
    # the gem is used until this file exists.
    option :model_registry_file, -> { Models::Registry.cache_path }

    ##
    # :attr_accessor: model_registry_store
    #
    # Store object the model registry reads from and persists to. Rails
    # apps using the acts_as helpers set this to the database store
    # automatically. A store must respond to +read+, returning an array of
    # Model entries, and may respond to +write(registry)+ to let
    # Models#refresh persist. Default: +nil+ (use +model_registry_file+).
    option :model_registry_store, nil

    # Optional persistence adapter installed by the Rails integration.
    option :batch_store, nil # :nodoc:

    ##
    # :attr_accessor: broadcast_messages
    #
    # Whether +acts_as_message+ records broadcast a chat's messages and
    # streamed chunks with Turbo. Needs turbo-rails and Action Cable. An
    # +acts_as_message+ model's +broadcasts:+ option overrides it. The
    # chat UI generator turns it on. Default: +false+.
    option :broadcast_messages, false

    ##
    # :attr_accessor: mcp_credential_store
    #
    # Store for the OAuth credentials of MCP servers. Rails apps keep them
    # in the +ruby_llm_mcp_credentials+ table automatically. A store
    # responds to +read(key)+, +write(key, data, owner:)+, and
    # +delete(key)+. A store that several processes share also responds
    # to +synchronize(key)+, running the block while no other process
    # holds +key+, so only one of them refreshes a token at a time.
    # Default: +nil+ (keep them in memory).
    option :mcp_credential_store, nil

    ##
    # :attr_accessor: mcp_client_name
    #
    # The client name RubyLLM gives when it registers with an MCP server's
    # authorization server. Default: <tt>"RubyLLM"</tt>.
    option :mcp_client_name, 'RubyLLM'

    ##
    # :attr_accessor: mcp_client_id
    #
    # The HTTPS URL of your OAuth client metadata document. Authorization
    # servers that support client ID metadata documents use it instead of
    # registering RubyLLM. Default: +nil+.
    option :mcp_client_id, nil

    ##
    # :attr_accessor: sandbox
    #
    # Where code from a model runs by default, such as the code
    # Chat#with_code_execution executes: an MXC::Sandbox class from the mxc
    # gem, its name as a String, or any sandbox Sandbox describes. Default:
    # +nil+ (nothing runs locally).
    option :sandbox, nil

    ##
    # :attr_accessor: sandbox_backend
    #
    # What isolates an MXC::Sandbox on Linux: +:bubblewrap+, which gives
    # each run its own namespaces, or +:landlock+, which only restricts
    # the files it can open and runs without network access. Other
    # platforms ignore it, and so does a sandbox class that names its own
    # backend. Default: +:bubblewrap+.
    option :sandbox_backend, :bubblewrap

    ##
    # :attr_accessor: package_cache_dir
    #
    # Directory holding the gems and Python packages declared with
    # Chat#with_code_execution, installed once and reused by every run.
    # Defaults to a +packages+ directory in the operating system's user
    # cache directory.
    option :package_cache_dir, -> { (directory = Support::Utils.cache_directory) && File.join(directory, 'packages') }

    ##
    # :attr_accessor: code_execution_max_file_size
    #
    # Bytes a file that Chat#with_code_execution's code writes may have and
    # still come back with the result. Larger files stay out, and the
    # model is told which ones. Default: 10 MB.
    #
    #   config.code_execution_max_file_size = 100 * 1024 * 1024
    #
    option :code_execution_max_file_size, 10 * 1024 * 1024

    ##
    # :attr_accessor: file_converters
    #
    # Converters that turn a chat's files into text for the model, as a
    # Hash of MIME types to converters, tried before the ones RubyLLM
    # ships. A type may end in <tt>/*</tt>, like <tt>"image/*"</tt>, and a
    # converter is anything that answers +call+ with an Attachment and
    # returns its text, or +nil+ to pass it on. See FileStore::Converters.
    # Default: <tt>{}</tt>.
    #
    #   config.file_converters["image/*"] = RubyLLM::FileStore::Converters::OCR.new
    #
    option :file_converters, -> { {} }

    # Keeps custom 1.x initializers bootable long enough to run the 2.0
    # upgrade generator. The registry is always RubyLLM-owned in 2.0.
    def model_registry_class=(_value) # :nodoc:
      RubyLLM.deprecator.warn(
        'config.model_registry_class is ignored in RubyLLM 2.0; remove it from your initializer'
      )
    end

    def use_new_acts_as=(_value) # :nodoc:
      RubyLLM.deprecator.warn(
        'config.use_new_acts_as is ignored in RubyLLM 2.0; remove it from your initializer'
      )
    end

    ##
    # :attr_accessor: request_timeout
    #
    # Seconds to wait for a response before timing out. Default: 300.
    option :request_timeout, 300

    ##
    # :attr_accessor: connect_timeout
    #
    # Seconds to wait for a connection to open before timing out, or +nil+
    # to wait as long as request_timeout. Default: +nil+.
    option :connect_timeout, nil

    ##
    # :attr_accessor: stream_idle_timeout
    #
    # Seconds a streaming request may go without receiving a byte, from
    # sending the request or since the last chunk, before it fails with a
    # ConnectionError whose +timeout?+ is +true+, as a request_timeout
    # does, so fallbacks take over. +request_timeout+ still bounds sending
    # the request, and opening the connection unless connect_timeout is
    # set. Requests that don't stream ignore it. Default: +nil+, which leaves streams to +request_timeout+.
    #
    #   config.request_timeout = 1800
    #   config.stream_idle_timeout = 60
    option :stream_idle_timeout

    ##
    # :attr_accessor: max_retries
    #
    # Number of times to retry failed requests. Default: 3.
    option :max_retries, 3

    ##
    # :attr_accessor: retry_interval
    #
    # Initial delay in seconds before the first retry. Default: 0.1.
    option :retry_interval, 0.1

    ##
    # :attr_accessor: retry_backoff_factor
    #
    # Multiplier applied to the retry delay after each attempt.
    # Default: 2.
    option :retry_backoff_factor, 2

    ##
    # :attr_accessor: retry_interval_randomness
    #
    # Random jitter factor applied to retry delays. Default: 0.5.
    option :retry_interval_randomness, 0.5

    ##
    # :attr_accessor: retry_max_interval
    #
    # Longest delay in seconds to wait between retries, including delays
    # requested by the provider through rate-limit headers. When a
    # provider asks for a longer wait, the request fails immediately
    # instead of sleeping. Default: 30.
    option :retry_max_interval, 30

    ##
    # :attr_accessor: http_proxy
    #
    # Proxy URL for all requests, such as
    # <tt>'http://proxy.example.com:8080'</tt>. HTTP, authenticated, and
    # SOCKS5 proxies are supported. Default: +nil+.
    option :http_proxy, nil

    ##
    # :attr_accessor: request_headers
    #
    # Headers sent with every request to a provider's endpoints, such as an
    # AI gateway's credentials, as a Hash of names to values. The
    # provider's own headers and Chat#with_headers win over a header of
    # the same name set here. A header with a blank value is left out.
    # Fetching URL attachments and hosted media, MCP servers, and OAuth
    # token endpoints don't get them. Default: <tt>{}</tt>.
    #
    #   RubyLLM.context do |config|
    #     config.openai_api_base = 'https://gateway.example.com/v1/openai'
    #     config.request_headers = { 'X-Gateway-Key' => ENV['GATEWAY_KEY'] }
    #   end
    #
    option(:request_headers, {}) do |headers|
      headers.to_h.filter_map do |name, value|
        [name.to_s.dup.freeze, value.to_s.dup.freeze] unless value.to_s.strip.empty?
      end.to_h.freeze
    end

    ##
    # :attr_accessor: ssl
    #
    # TLS options for all requests, as a Hash of Faraday's SSL option
    # keys, such as <tt>{ ca_file: '/certs/internal-ca.pem' }</tt> or
    # <tt>{ verify: false }</tt>. A context copies its strings, but shares
    # objects such as a +cert_store+, so give each context its own and
    # leave it unchanged once used. WebSocket connections raise
    # ArgumentError when it is set. Default: +nil+.
    option :ssl, nil

    ##
    # :attr_accessor: tool_concurrency
    #
    # How chats run multiple tool calls from one response: +false+ for
    # sequential execution, +true+ or +:threads+ for threads, +:fibers+
    # for fibers via the async gem. Default: +false+.
    option :tool_concurrency, false

    ##
    # :attr_accessor: context_budget
    #
    # The shares of the context window every chat and agent keeps tool
    # results within, as Chat#with_context_budget takes them. A chat's or
    # agent's own budget wins, and +nil+ there turns it off. Default:
    # +nil+ (no budget).
    #
    #   config.context_budget = { per_result: 0.25, per_request: 0.7 }
    #
    option(:context_budget, nil) { |budget| Chat::ContextBudget.normalize(budget) }

    ##
    # :attr_accessor: max_run_time
    #
    # Seconds a persisted chat's run may go without progress, or a tool
    # call it runs may take, before another process treats it as crashed
    # and resumes it. A run makes progress as it streams and between
    # steps. A process that dies frees its claims within a minute.
    # Default: 600.
    option :max_run_time, 600

    ##
    # :attr_accessor: auto_upload_large_files
    #
    # Whether oversized local attachments are uploaded to provider file
    # storage automatically. Default: +true+.
    option :auto_upload_large_files, true

    ##
    # :attr_accessor: logger
    #
    # Logger receiving RubyLLM output. When set, it overrides #log_file
    # and #log_level. Default: +nil+.
    option :logger, nil

    ##
    # :attr_accessor: instrumenter
    #
    # Object receiving instrumentation events. It must respond to
    # <tt>instrument(name, payload)</tt> and accept an optional block,
    # like ActiveSupport::Notifications, which Rails apps use
    # automatically. Default: +nil+.
    option :instrumenter, nil

    ##
    # :attr_accessor: deprecation_behavior
    #
    # How deprecation warnings are handled: +:warn+, +:silence+, or
    # +:raise+. Default: +:warn+.
    option :deprecation_behavior, :warn

    ##
    # :attr_accessor: model_deprecation_behavior
    #
    # How resolving a model the provider has deprecated is handled:
    # +:warn+ logs once per model, +:silence+ ignores it, and +:raise+
    # raises DeprecationError, for example in CI. Default: +:warn+.
    option :model_deprecation_behavior, :warn

    ##
    # :attr_accessor: redact_error_messages
    #
    # Whether Error#message leaves out what the provider wrote. When
    # +true+, a provider's error reads as its HTTP status, provider, and
    # error code only, such as <tt>openai returned HTTP 400
    # (invalid_request_error)</tt>, because providers often quote the
    # request back. The text stays on Error#provider_message and the raw
    # body on Error#response_body. Default: +false+.
    option :redact_error_messages, false

    ##
    # :attr_accessor: split_think_tags
    #
    # Whether Chat Completions responses that open with a
    # <tt><think>...</think></tt> block move that block into the
    # message's thinking. Turn it on for servers that leave reasoning
    # inline, such as llama.cpp with <tt>--reasoning-format none</tt>.
    # A +reasoning_content+ field still wins. Default: +false+.
    option :split_think_tags, false

    ##
    # :attr_accessor: faraday_adapter
    #
    # Faraday adapter used for HTTP requests. Default: +:net_http+.
    option :faraday_adapter, :net_http

    ##
    # :attr_accessor: log_file
    #
    # Destination for the built-in logger, a path or an IO.
    # Defaults to the +RUBYLLM_LOG_FILE+ environment variable when set,
    # <tt>$stdout</tt> otherwise.
    option :log_file, -> { ENV.fetch('RUBYLLM_LOG_FILE', nil) || $stdout }

    ##
    # :attr_accessor: log_level
    #
    # Severity of the built-in logger. Defaults to <tt>Logger::DEBUG</tt>
    # when the +RUBYLLM_DEBUG+ environment variable says yes
    # (<tt>true</tt>, <tt>1</tt>, <tt>yes</tt>, or <tt>on</tt>),
    # <tt>Logger::INFO</tt> otherwise.
    option :log_level, -> { env_says_yes?('RUBYLLM_DEBUG') ? Logger::DEBUG : Logger::INFO }

    ##
    # :attr_accessor: log_stream_debug
    #
    # Whether raw streaming chunks are logged. Defaults to +true+ when the
    # +RUBYLLM_STREAM_DEBUG+ environment variable says yes, +false+
    # otherwise.
    option :log_stream_debug, -> { env_says_yes?('RUBYLLM_STREAM_DEBUG') }

    ##
    # :attr_accessor: log_bodies
    #
    # Whether request and response bodies are logged, including the bodies
    # of failed requests. Defaults to +nil+, which logs them when the logger
    # is at debug level. Set it to +false+ to keep bodies out of a debug log.
    option :log_bodies, nil

    ##
    # :attr_accessor: log_regexp_timeout
    #
    # Timeout in seconds for the regular expressions that scrub logged
    # payloads. Defaults to the global <tt>Regexp.timeout</tt>, or 1.0
    # when none is set.
    option :log_regexp_timeout, -> { Regexp.timeout || 1.0 }

    attr_reader :prices # :nodoc:

    # Counts the assignments to this configuration, so that what was
    # derived from it can tell when to derive it again.
    attr_reader :revision # :nodoc:

    def initialize # :nodoc:
      @prices = {}.freeze
      self.class.send(:defaults).each do |key, default|
        value = default.respond_to?(:call) ? instance_exec(&default) : default
        public_send("#{key}=", value)
      end
    end

    # Sets what +model+ costs on +provider+, in USD per million, in place
    # of the registry's prices. Use it when you pay another price than the
    # list price, or when the registry has none:
    #
    #   RubyLLM.configure do |config|
    #     config.price 'gpt-5.6-luna', provider: :azure,
    #                  text_tokens: { standard: { input_per_million: 0.24, output_per_million: 1.44 } }
    #     config.price 'Cohere-rerank-v4.0-fast', provider: :azure,
    #                  search_units: { standard: { input_per_million: 2000 } }
    #   end
    #
    # +prices+ has the shape Model#pricing returns from +to_h+: a category,
    # then a tier, then the price.
    #
    # +text_tokens+ takes the tiers +standard+, +batch+, and +long_context+,
    # each with +input_per_million+, +output_per_million+,
    # +cache_read_input_per_million+, +cache_write_input_per_million+, and
    # +reasoning_output_per_million+. Long-context rates come with
    # +long_context_threshold+, the prompt size in tokens above which they
    # apply, and the threshold replaces every context tier the registry
    # lists:
    #
    #   config.price 'gemini-3.1-pro-preview', provider: :gemini,
    #                text_tokens: {
    #                  standard: { input_per_million: 2, output_per_million: 12 },
    #                  long_context: { input_per_million: 4, output_per_million: 18 },
    #                  long_context_threshold: 200_000
    #                }
    #
    # +images+ and +audio_tokens+ take +standard+ with +input_per_million+
    # and +output_per_million+. +embeddings+ takes +standard+ with
    # +input_per_million+. +characters+, +audio_seconds+, and
    # +search_units+ take +standard+ and +batch+ with +input_per_million+.
    #
    # Each price replaces its own entry only. Prices you leave out stay as
    # the registry has them. A reasoning price the registry lists at the
    # output price follows a new output price. A model takes its prices
    # under the id you call it by, including an id the registry does not
    # list. An unknown key or a price that is not a number raises
    # ArgumentError.
    #
    # Model#pricing, Model#price, and every Cost use the prices from then
    # on, and a registry refresh keeps them. They belong to the global
    # configuration: a context raises ConfigurationError.
    def price(model, provider:, **prices)
      raise ConfigurationError, 'Set prices in RubyLLM.configure: a context cannot price a model differently' if @copy

      key = [provider.to_s, model.to_s]
      @prices = @prices.merge(key => Support::Utils.deep_merge(@prices.fetch(key, {}), Model::PriceOverride.parse(prices)).freeze).freeze
      @revision += 1
    end

    # Copies file_converters too, so registering one on a context's copy,
    # <tt>config.file_converters["image/*"] = ...</tt>, leaves the
    # original alone.
    def initialize_copy(source) # :nodoc:
      super
      @copy = true
      @file_converters = @file_converters.dup
      @ssl = @ssl.to_h.transform_values { |value| value.is_a?(String) ? value.dup : value } if @ssl
    end

    # The values of the credential options and credential request headers
    # set on this configuration, which logging replaces before writing a
    # line.
    def secret_values # :nodoc:
      credential_option_values + credential_header_values
    end

    def instance_variables # :nodoc:
      super.reject do |ivar|
        ivar.to_s.match?(/(_id|_key|_secret|_token|_credential(?:s|_provider)|_proxy|\A@ssl|\A@request_headers)$/)
      end
    end

    # Object#inspect reads the instance variable table directly, so
    # credentials only stay out of console and log output when #inspect is
    # built from the redacted #instance_variables.
    def inspect # :nodoc:
      attributes = instance_variables.map { |ivar| "#{ivar}=#{instance_variable_get(ivar).inspect}" }
      "#<#{self.class.name} #{attributes.join(', ')}>"
    end

    private

    def credential_option_values
      self.class.options.grep(SECRET_OPTION).filter_map do |key|
        value = public_send(key)
        value if value.is_a?(String)
      end
    end

    def credential_header_values
      request_headers.filter_map { |name, value| value if name.match?(SECRET_HEADER) }
    end

    # Whether the +name+ environment variable is set to something that means
    # yes, so that <tt>RUBYLLM_DEBUG=false</tt> reads as off rather than as
    # merely set.
    def env_says_yes?(name)
      %w[true 1 yes on].include?(ENV[name].to_s.strip.downcase)
    end
  end
end
