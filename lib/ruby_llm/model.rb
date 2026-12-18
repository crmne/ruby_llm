# frozen_string_literal: true

module RubyLLM
  # A Model describes one entry in the model registry: the model's identity,
  # capabilities, modalities, pricing, and provider metadata. Instances come
  # from the registry through RubyLLM.models and from Chat#model.
  #
  #   model = RubyLLM.models.find('gpt-6.1-sol')
  #   model.name              # => "GPT-5.6"
  #   model.provider          # => "openai"
  #   model.context_window    # => 1050000
  #   model.supports?(:vision) # => true
  #
  class Model
    include Support::Inspectable

    # The provider's identifier for the model, e.g. <tt>"gpt-6.1-sol"</tt>.
    attr_reader :id

    # The human-readable model name, e.g. <tt>"GPT-5.6"</tt>.
    attr_reader :name

    # The provider slug as a String, e.g. <tt>"openai"</tt>.
    attr_reader :provider

    # The model family as a String, e.g. <tt>"gpt"</tt>, or +nil+.
    attr_reader :family

    # The model's release timestamp as a UTC Time, or +nil+.
    attr_reader :created_at

    # The maximum number of input tokens the model accepts, or +nil+.
    attr_reader :context_window

    # The maximum number of tokens the model can generate, or +nil+.
    attr_reader :max_output_tokens

    # The model's training data cutoff as a Date, or +nil+.
    attr_reader :knowledge_cutoff

    # The supported input and output modalities as a Model::Modalities object.
    #
    #   model.modalities.input   # => ["text", "image", "pdf"]
    #   model.modalities.output  # => ["text"]
    #
    attr_reader :modalities

    # The model's capability names as an array of Strings,
    # e.g. <tt>["function_calling", "streaming"]</tt>.
    attr_reader :capabilities

    # The model's pricing as a Model::Pricing object, in USD per million
    # tokens: the registry's prices, with the ones set through
    # Configuration#price in their place.
    def pricing
      config = RubyLLM.config
      revision = config.revision
      prices = config.prices
      return @pricing if prices.empty?

      priced = @priced
      return priced.last if priced && priced[0].equal?(config) && priced[1] == revision

      override = configured_prices(prices)
      pricing = override.empty? ? @pricing : Pricing.new(PriceOverride.apply(@pricing_data, override))
      @priced = [config, revision, pricing].freeze
      pricing
    end

    # The registry's own pricing, which is what a registry store keeps.
    def registry_pricing # :nodoc:
      @pricing
    end

    # Whether the configuration prices this model, so that its costs use
    # those prices whatever model id the provider answers with.
    def configured_prices? # :nodoc:
      !configured_prices(RubyLLM.config.prices).empty?
    end

    # Provider-specific metadata as a Hash.
    attr_reader :metadata

    # The time the configured provider stopped listing the model, as a UTC
    # Time, or +nil+ while the provider still lists it. Only a store that keeps
    # unlisted entries, such as the Rails model table, sets it.
    attr_reader :unlisted_at

    attr_reader :reasoning_options # :nodoc:

    ASSUMED_MODEL_WARNING = 'Assuming model exists, capabilities may not be accurate'
    private_constant :ASSUMED_MODEL_WARNING

    def self.default(model_id, provider) # :nodoc:
      new(
        id: model_id,
        name: model_id.tr('-', ' ').capitalize,
        provider: provider,
        capabilities: %w[function_calling streaming vision structured_output],
        modalities: { input: %w[text image], output: %w[text] },
        metadata: { warning: ASSUMED_MODEL_WARNING }
      )
    end

    def initialize(data) # :nodoc:
      @id = data[:id]
      @name = data[:name]
      @provider = data[:provider]
      @family = data[:family]
      @created_at = Support::Utils.to_time(data[:created_at])&.utc
      @context_window = data[:context_window]
      @max_output_tokens = data[:max_output_tokens]
      @knowledge_cutoff = Support::Utils.to_date(data[:knowledge_cutoff])
      @modalities = Modalities.new(data[:modalities] || {})
      @capabilities = data[:capabilities] || []
      @metadata = data[:metadata]&.dup || {}
      @unlisted_at = Support::Utils.to_time(data[:unlisted_at])&.utc
      @pricing_data = pricing_data_with_long_context(data[:pricing] || {})
      @pricing = Pricing.new(@pricing_data)
      @reasoning_options = normalize_reasoning_options(reasoning_options_from(data))
      store_reasoning_options_metadata
    end

    # Returns whether #capabilities includes +capability+, given as a String
    # or Symbol.
    #
    #   model.supports?(:function_calling) # => true
    #
    def supports?(capability)
      capabilities.include?(capability.to_s)
    end

    def assumed? # :nodoc:
      metadata[:warning] == ASSUMED_MODEL_WARNING
    end

    # Returns whether the configured provider has stopped listing the model.
    # An unlisted model is kept only because application records still
    # reference it, and it may already be failing at the provider.
    #
    #   model.unlisted? # => false
    #
    def unlisted?
      !unlisted_at.nil?
    end

    # Returns the date the provider stops serving the model as a Date, or
    # +nil+ when the provider has announced none or the registry holds a
    # value that is not a date.
    #
    #   RubyLLM.models.find('gpt-5-mini').shutdown_date # => #<Date: 2026-12-11>
    #
    def shutdown_date
      Support::Utils.to_date(metadata[:shutdown_date])
    rescue Date::Error
      nil
    end

    # Returns whether the provider has deprecated the model, either by
    # announcing a #shutdown_date or through its models.dev status. A
    # deprecated model usually keeps working until its shutdown date, but
    # the provider decides when it stops.
    #
    #   model.deprecated? # => true
    #
    def deprecated?
      metadata[:status] == 'deprecated' || !shutdown_date.nil?
    end

    # Returns the provider display name and model name combined,
    # e.g. <tt>"OpenAI - GPT-5.6"</tt>.
    def label
      provider_name = provider_class&.display_name || provider
      "#{provider_name} - #{name}"
    end

    def reasoning_option(type) # :nodoc:
      reasoning_options.find { |option| option[:type] == type.to_s }
    end

    def reasoning_option_values(type) # :nodoc:
      Array(reasoning_option(type)&.fetch(:values, nil))
    end

    # The standard text-token price columns, keyed by the symbol #price
    # accepts.
    PRICES = {
      input: :input,
      output: :output,
      cache_read: :cache_read_input,
      cache_write: :cache_write_input
    }.freeze
    private_constant :PRICES

    # Returns the standard text-token price for +kind+ in USD per million
    # tokens, or +nil+ if the registry has no such price. Valid kinds are
    # +:input+, +:output+, +:cache_read+, and +:cache_write+.
    #
    #   model.price(:input)   # => 2.5
    #   model.price(:output)  # => 10.0
    #
    def price(kind)
      column = PRICES.fetch(kind) do
        raise ArgumentError, "Unknown price kind: #{kind.inspect}. Valid kinds: #{PRICES.keys.join(', ')}"
      end
      pricing.text_tokens.public_send(column)
    end

    # Builds a Cost for +tokens+ (a Tokens object, or anything responding
    # to +tokens+) using this model's pricing. A Chat or Message is priced
    # one provider request at a time, so each request pays the context
    # tier its own prompt reached.
    #
    #   cost = model.cost_for(response.tokens)
    #   puts cost.total
    #
    # Pass <tt>tier: :batch</tt> to use the model's explicit batch rates.
    # Amounts the model has no batch price for are +nil+.
    #
    def cost_for(tokens, tier: :standard)
      requests = usage_entries_of(tokens)
      if requests.any?
        complete = requests.all?(&:usage_available?)
        return Cost.aggregate(requests.map { |entry| cost_for(entry.tokens, tier:) }, complete:)
      end

      tokens = tokens.tokens if tokens.respond_to?(:tokens)
      Cost.new(tokens: tokens&.without_reported_cost, model: self, tier:)
    end

    # Returns the Provider class registered for this model's provider slug,
    # or +nil+ if no such provider is registered.
    def provider_class
      RubyLLM::Provider.resolve provider
    end

    # Returns the model's primary function, inferred from its output
    # modalities: +:chat+, +:embedding+, +:moderation+, +:image+, +:audio+,
    # +:video+, +:rerank+, or +:judgment+.
    def type
      output = modalities.output
      return :embedding if output.include?('embeddings')
      return :moderation if output.include?('moderation')
      return :image if output.include?('image')
      return :audio if output.include?('audio')
      return :video if output.include?('video')
      return :rerank if output.include?('rerank')
      return :judgment if output.include?('judgment')

      :chat
    end

    def to_h # :nodoc:
      data = {
        id: id,
        name: name,
        provider: provider,
        family: family,
        created_at: created_at,
        context_window: context_window,
        max_output_tokens: max_output_tokens,
        knowledge_cutoff: knowledge_cutoff,
        modalities: modalities.to_h,
        capabilities: capabilities,
        pricing: registry_pricing.to_h,
        metadata: metadata
      }
      # A JSON registry drops unlisted models, so the key stays out of it.
      data[:unlisted_at] = unlisted_at if unlisted_at
      data
    end

    private

    # A deployment costs what its model costs, unless it has prices of its
    # own. A deployment a context declared carries its model's id.
    def configured_prices(prices)
      deployed = metadata[:deployed_model_id] || provider_class&.deployed_model_id(id, RubyLLM.config)
      named = [deployed, id].compact.flat_map { |model_id| prices_named(prices, model_id.to_s) }
      named.reduce({}) { |merged, model_prices| Support::Utils.deep_merge(merged, model_prices) }
    end

    # The prices set under another name of +model_id+, then the ones set
    # under the id itself.
    def prices_named(prices, model_id)
      renamed = prices.select do |(slug, name), _|
        slug == provider.to_s && name != model_id && names?(name, model_id)
      end
      [*renamed.values, prices[[provider.to_s, model_id]]].compact
    end

    # Whether lookup resolves +name+ to +model_id+: an alias, or an id the
    # provider's registry stores under another one.
    def names?(name, model_id)
      resolved = Models::Aliases.resolve(name, provider.to_s)
      resolved == model_id ||
        provider_class&.resolve_registry_id(resolved, RubyLLM.models, RubyLLM.config) == model_id
    end

    def usage_entries_of(source)
      return source.usage_entries if source.respond_to?(:usage_entries)
      return source.ruby_llm_usage_entries if source.respond_to?(:ruby_llm_usage_entries)

      []
    end

    def pricing_data_with_long_context(pricing)
      pricing = RubyLLM::Support::Utils.deep_symbolize_keys(RubyLLM::Support::Utils.deep_dup(pricing))
      cost = metadata[:cost] || metadata['cost']
      text = pricing[:text_tokens] || {}
      tiers = PricingCategory.context_tiers_from_cost(cost)
      pricing[:text_tokens] = text.merge(context_tiers: tiers) if tiers.size > 1
      return pricing if text[:long_context]

      rates, threshold = PricingCategory.long_context_from_cost(cost)
      return pricing unless rates

      pricing[:text_tokens] = (pricing[:text_tokens] || {}).merge(long_context: rates)
      pricing[:text_tokens][:long_context_threshold] = threshold if threshold
      pricing
    end

    def reasoning_options_from(data)
      data[:reasoning_options] || metadata[:reasoning_options] || metadata['reasoning_options']
    end

    def store_reasoning_options_metadata
      return unless reasoning_options.any?

      metadata.delete('reasoning_options')
      metadata[:reasoning_options] = reasoning_options
    end

    def normalize_reasoning_options(options)
      Array(options).filter_map do |option|
        next unless option.is_a?(Hash)

        normalized = option.to_h.transform_keys(&:to_sym)
        normalized[:type] = normalized[:type].to_s if normalized[:type]
        normalized[:values] = Array(normalized[:values]).map(&:to_s) if normalized.key?(:values)
        normalized[:default] = normalized[:default].to_s if normalized[:default].is_a?(Symbol)
        normalized
      end
    end

    def inspect_attributes # :nodoc:
      { id: id, provider: provider, name: name }
    end
  end
end
