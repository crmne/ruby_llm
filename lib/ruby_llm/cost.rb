# frozen_string_literal: true

module RubyLLM
  # A Cost prices token usage in US dollars using pricing from the model
  # registry. Usage entries own accounting events; Message and Chat aggregate
  # calls, and Model#cost_for prices any token usage against a specific model.
  #
  #   response = chat.ask "Summarize Ruby's object model."
  #   response.cost.total
  #
  #   cost = model.cost_for(response.tokens)
  #   cost.input
  #   cost.output
  #
  # The components are RubyLLM's normalized token buckets: #input, #output,
  # #cache_read, #cache_write, and #thinking, plus #characters,
  # #audio_seconds, and #search_units for operations billed in those units.
  # When the registry lacks pricing for usage that was reported, the
  # affected component and #total return +nil+ instead of a false zero.
  #
  #   speech = RubyLLM.speak "Hello"
  #   speech.cost.characters # => 0.00015, or nil when no price is known
  #
  # When the provider reports the exact cost of a call, #total returns the
  # reported amount instead of a registry-price estimate, even when
  # registry pricing is missing.
  #
  # Costs are computed when the object is built. Readers do not recalculate
  # them when registry prices change.
  #
  # ::aggregate and ::from_h return the same class, so a single call, a
  # whole chat, and a stored breakdown all read the same way.
  class Cost
    include Support::Inspectable

    UNITS = %i[characters audio_seconds search_units].freeze # :nodoc:
    COMPONENTS = (%i[input output cache_read cache_write thinking] + UNITS).freeze # :nodoc:
    PER_MILLION = 1_000_000.0 # :nodoc:

    class << self
      # Combines several costs into one Cost that sums each component.
      # Ignores +nil+ entries. A component returns +nil+ when pricing was
      # missing for one of the calls, or when no call has a cost for that
      # component. Pass <tt>complete: false</tt> when some requests are still
      # running or their costs are unknown; #total then remains +nil+.
      #
      #   cost = RubyLLM::Cost.aggregate(messages.map(&:cost))
      #   cost.total
      #
      def aggregate(costs, complete: true)
        costs = costs.compact.select(&:tokens?)

        missing = COMPONENTS.select do |component|
          costs.any? { |cost| cost.missing?(component) }
        end

        amounts = COMPONENTS.to_h do |component|
          values = costs.filter_map { |cost| cost.public_send(component) }
          [component, missing.include?(component) || values.empty? ? nil : values.sum]
        end

        new(amounts:, missing:, reported: costs.any?, complete:, total: aggregate_total(costs))
      end

      # Rebuilds a cost from a stored breakdown Hash, as produced by #to_h
      # and persisted alongside a usage entry. Keys may be Strings or
      # Symbols, and amounts may be numeric Strings, as JSON encodes
      # decimals. The component readers return the recorded amounts and
      # #total equals the recorded +:total+. A breakdown with a total omits
      # the components that had no usage, so ::aggregate still sums them
      # across costs. Pass +tokens+ to mark used components without a
      # recorded amount as missing pricing.
      #
      #   RubyLLM::Cost.from_h({ input: 0.0001, total: 0.0003 }).total
      #
      def from_h(hash, tokens: nil)
        amounts = COMPONENTS.to_h { |component| [component, recorded_amount(hash, component)] }
        total_recorded = hash.key?(:total) || hash.key?('total')
        total = recorded_amount(hash, :total) if total_recorded
        missing = missing_recorded_components(amounts, tokens, total)

        new(amounts:, missing:, reported: recorded_tokens?(amounts, tokens, total_recorded), total:)
      end

      private

      def recorded_amount(hash, key)
        amount = hash[key] || hash[key.to_s]
        amount.is_a?(String) ? Float(amount) : amount
      end

      def aggregate_total(costs)
        totals = costs.map(&:total)
        totals.sum if totals.any? && totals.none?(&:nil?)
      end

      def missing_recorded_components(amounts, tokens, total)
        if tokens
          (COMPONENTS - [:thinking]).select do |component|
            tokens.public_send(component).to_f.positive? && amounts[component].nil?
          end
        elsif total && amounts.values.any?
          []
        else
          COMPONENTS.reject { |component| amounts[component] }
        end
      end

      def recorded_tokens?(amounts, tokens, total_recorded)
        return true if total_recorded
        return COMPONENTS.any? { |component| !tokens.public_send(component).nil? } if tokens

        amounts.values.any? { |amount| !amount.nil? }
      end
    end

    def initialize(tokens: nil, model: nil, category: :text_tokens, input_details: nil, output_details: nil, # :nodoc:
                   tier: :standard, amounts: nil, missing: nil, reported: nil, complete: true, total: nil)
      if amounts
        @amounts = amounts
        @missing = missing || []
        @reported = reported
      else
        price_tokens(tokens, model, category, { input: input_details, output: output_details }, tier)
        total = reported_total if total.nil?
        @reported ||= !total.nil?
      end
      @complete = complete
      @total = total
    end

    # Returns the cost of input tokens in US dollars, or +nil+ when the
    # token count or its pricing is unavailable.
    def input
      @amounts[:input]
    end

    # Returns the cost of billable output tokens in US dollars, or +nil+
    # when the token count or its pricing is unavailable.
    def output
      @amounts[:output]
    end

    # Returns the cost of cache-read input tokens in US dollars, or +nil+
    # when the token count or its pricing is unavailable.
    def cache_read
      @amounts[:cache_read]
    end

    # Returns the cost of cache-write input tokens in US dollars, or +nil+
    # when the token count or its pricing is unavailable. Writes with a
    # longer lifetime, reported in Tokens#cache_write_by_ttl, are priced at
    # the provider's rate for that lifetime.
    def cache_write
      @amounts[:cache_write]
    end

    # Returns the cost of thinking tokens in US dollars, or +nil+ when
    # the model does not price reasoning output separately from regular
    # output or the token count is unavailable. When not priced
    # separately, thinking tokens are part of #output.
    def thinking
      @amounts[:thinking]
    end

    # Returns the cost of billed characters in US dollars, or +nil+ when
    # the count or its pricing is unavailable.
    def characters
      @amounts[:characters]
    end

    # Returns the cost of billed audio seconds in US dollars, or +nil+ when
    # the duration or its pricing is unavailable.
    def audio_seconds
      @amounts[:audio_seconds]
    end

    # Returns the cost of billed search units in US dollars, or +nil+ when
    # the count or its pricing is unavailable.
    def search_units
      @amounts[:search_units]
    end

    # Returns the sum of all components in US dollars, or the exact amount
    # the provider reported when it reported one. Returns +nil+ when there
    # is no token usage, or when pricing is missing for tokens that were
    # used and the provider reported no cost. A calculated total covers only
    # the counts the provider reported, so partial usage can leave out charges.
    def total
      return nil unless @complete
      return nil unless tokens?
      return @total unless @total.nil?
      return nil if @missing.any?

      amounts = @amounts.values.compact
      return nil if amounts.empty?

      amounts.sum
    end

    # Returns a hash of component costs in US dollars, plus +:total+,
    # omitting +nil+ values.
    def to_h
      COMPONENTS.to_h { |component| [component, public_send(component)] }.merge(total: total).compact
    end

    def tokens? # :nodoc:
      @reported
    end

    def missing?(component) # :nodoc:
      @missing.include?(component)
    end

    def detailed_tokens? # :nodoc:
      detailed_image_input? || detailed_image_output?
    end

    private

    def price_tokens(tokens, model, category, details, tier)
      @tokens = tokens
      @model = normalize_model(model)
      @category = category.to_sym
      @input_details = details[:input]
      @output_details = details[:output]
      @tier = tier.to_sym
      @amounts = COMPONENTS.to_h { |component| [component, amount_for(component)] }
      @missing = COMPONENTS.select { |component| missing_component?(component) }
      @reported = COMPONENTS.any? { |component| !tokens_for(component).nil? }
    end

    def reported_total
      @tokens.reported_cost if @tokens.respond_to?(:reported_cost)
    end

    def missing_component?(component)
      return image_input_missing? if component == :input && detailed_image_input?
      return image_output_missing? if component == :output && detailed_image_output?
      return cache_write_missing? if component == :cache_write && repriced_cache_writes?

      tokens_for(component).to_f.positive? && price_for(component).nil?
    end

    def amount_for(component)
      return image_input_amount if component == :input && detailed_image_input?
      return image_output_amount if component == :output && detailed_image_output?
      return cache_write_amount if component == :cache_write && repriced_cache_writes?

      token_amount(component)
    end

    def token_amount(component)
      token_count = tokens_for(component)
      return nil if token_count.nil?
      return 0.0 if token_count.zero?

      price = price_for(component)
      return nil unless price

      token_count * price / PER_MILLION
    end

    def tokens_for(component)
      return unless @tokens

      case component
      when :input
        @tokens.input
      when :output
        @tokens.output
      when :cache_read
        @tokens.cache_read
      when :cache_write
        @tokens.cache_write
      when :thinking
        @tokens.thinking if thinking_priced_separately?
      when *UNITS
        @tokens.public_send(component) if @tokens.respond_to?(component)
      end
    end

    def price_for(component)
      case component
      when :input then input_price
      when :output then output_price
      when :cache_read then text_price(:cache_read_input_per_million, text_pricing.cache_read_input)
      when :cache_write then text_price(:cache_write_input_per_million, text_pricing.cache_write_input)
      when :thinking then text_price(:reasoning_output_per_million, text_pricing.reasoning_output)
      when *UNITS then unit_price(component)
      end
    end

    def unit_price(unit)
      pricing = @model&.pricing
      return unless pricing

      category = pricing.public_send(unit)
      @tier == :batch ? category.batch&.input_per_million : category.input
    end

    def input_price
      return text_input_price if @category == :text_tokens || image_cost?

      category_pricing.input || text_input_price
    end

    def output_price
      return text_output_price if @category == :text_tokens

      category_pricing.output || text_output_price
    end

    def text_input_price
      text_price(:input_per_million, text_pricing.input)
    end

    def text_output_price
      text_price(:output_per_million, text_pricing.output)
    end

    def text_price(attribute, standard_price)
      return text_pricing.batch&.public_send(attribute) if @tier == :batch

      text_pricing.tier_for(prompt_tokens)&.public_send(attribute) || standard_price
    end

    def prompt_tokens
      tokens_for(:input).to_i + tokens_for(:cache_read).to_i + tokens_for(:cache_write).to_i
    end

    def text_pricing
      @model&.pricing&.text_tokens || RubyLLM::Model::PricingCategory.new
    end

    def image_pricing
      @model&.pricing&.images || RubyLLM::Model::PricingCategory.new
    end

    def category_pricing
      return image_pricing if image_cost?

      pricing = @model&.pricing
      return RubyLLM::Model::PricingCategory.new unless pricing.respond_to?(@category)

      pricing.public_send(@category)
    end

    def repriced_cache_writes?
      cache_write_multipliers.any?
    end

    def cache_write_amount
      cache_write_parts.sum { |count, price| count * price / PER_MILLION } unless cache_write_missing?
    end

    def cache_write_missing?
      cache_write_parts.any? { |_, price| price.nil? }
    end

    # Cache writes as [count, price] pairs: lifetimes the provider prices
    # from the input price, then the rest at the registry's cache-write price.
    def cache_write_parts
      parts = cache_write_multipliers.map do |ttl, multiplier|
        [cache_write_by_ttl[ttl], input_price && (input_price * multiplier)]
      end
      standard = @tokens.cache_write.to_i - parts.sum(&:first)
      parts << [standard, price_for(:cache_write)] if standard.positive?
      parts
    end

    def cache_write_multipliers
      @cache_write_multipliers ||= begin
        provider = @model.provider_class if @model.respond_to?(:provider_class)
        cache_write_by_ttl.filter_map do |ttl, _|
          multiplier = provider&.cache_write_input_multiplier(@model.id, ttl)
          [ttl, multiplier] if multiplier
        end.to_h
      end
    end

    def cache_write_by_ttl
      (@tokens.cache_write_by_ttl if @tokens.respond_to?(:cache_write_by_ttl)) || {}
    end

    def image_cost?
      %i[image images].include?(@category)
    end

    def detailed_image_input?
      detailed_image_tokens?(@input_details) { image_input_parts }
    end

    def detailed_image_output?
      detailed_image_tokens?(@output_details) { image_output_parts }
    end

    def detailed_image_tokens?(details)
      image_cost? && details.is_a?(Hash) && yield.any? { |_, tokens, _| !tokens.nil? }
    end

    def image_input_amount
      image_token_amount(image_input_parts)
    end

    def image_output_amount
      image_token_amount(image_output_parts)
    end

    def image_token_amount(parts)
      return nil if image_tokens_missing?(parts)

      parts.filter_map do |_, token_count, price|
        next if token_count.nil? || token_count.to_i.zero?

        token_count.to_i * price / PER_MILLION
      end.sum
    end

    def image_input_missing?
      image_tokens_missing?(image_input_parts)
    end

    def image_output_missing?
      image_tokens_missing?(image_output_parts)
    end

    def image_tokens_missing?(parts)
      parts.any? do |_, token_count, price|
        token_count.to_i.positive? && price.nil?
      end
    end

    def image_input_parts
      [
        [:text, usage_detail(@input_details, 'text_tokens'), text_input_price],
        [:image, usage_detail(@input_details, 'image_tokens'), image_pricing.input || text_input_price]
      ]
    end

    def image_output_parts
      [
        [:text, usage_detail(@output_details, 'text_tokens'), text_output_price],
        [:image, usage_detail(@output_details, 'image_tokens'), image_pricing.output || text_output_price]
      ]
    end

    def usage_detail(details, key)
      details[key] || details[key.to_sym]
    end

    def thinking_priced_separately?
      reasoning_price = price_for(:thinking)
      return false unless reasoning_price

      output_price = output_price_beside_thinking
      output_price.nil? || reasoning_price != output_price
    end

    # A context tier without a thinking price leaves the standard one, which
    # compares with the output price listed beside it.
    def output_price_beside_thinking
      return text_output_price if @tier == :batch || text_pricing.tier_for(prompt_tokens).reasoning_output_per_million

      text_pricing.output
    end

    def normalize_model(model)
      return RubyLLM.models.find(model.to_s) if model.is_a?(String) || model.is_a?(Symbol)
      return model.to_llm if model.respond_to?(:to_llm)
      return model if model.respond_to?(:pricing)

      nil
    rescue ModelNotFoundError
      nil
    end

    def inspect_attributes # :nodoc:
      to_h
    end
  end
end
