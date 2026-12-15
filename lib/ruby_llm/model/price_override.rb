# frozen_string_literal: true

module RubyLLM
  class Model
    # Checks the prices Configuration#price takes, in the shape of a
    # model's registry pricing, and lays them over that pricing.
    module PriceOverride # :nodoc:
      TOKENS = PricingTier::ATTRIBUTES
      MEDIA = %i[input_per_million output_per_million].freeze
      INPUT = %i[input_per_million].freeze
      UNITS = { standard: INPUT, batch: INPUT }.freeze

      CATEGORIES = {
        text_tokens: { standard: TOKENS, batch: TOKENS, long_context: TOKENS },
        images: { standard: MEDIA },
        audio_tokens: { standard: MEDIA },
        embeddings: { standard: INPUT },
        characters: UNITS,
        audio_seconds: UNITS,
        search_units: UNITS
      }.freeze

      THRESHOLD = :long_context_threshold

      FLAT = {
        input: %i[text_tokens input_per_million],
        output: %i[text_tokens output_per_million],
        cache_read: %i[text_tokens cache_read_input_per_million],
        cache_write: %i[text_tokens cache_write_input_per_million],
        characters: %i[characters input_per_million],
        audio_seconds: %i[audio_seconds input_per_million],
        search_units: %i[search_units input_per_million]
      }.freeze

      module_function

      def parse(prices)
        flat = prices.select { |key, value| FLAT.key?(key) && !value.is_a?(Hash) }
        raise ArgumentError, flat_message(flat) if flat.any?

        check(prices, CATEGORIES.keys, 'price category', 'price categories')
        prices.each { |category, tiers| check_category(category, tiers) }
        Support::Utils.deep_dup(prices)
      end

      def apply(data, prices)
        merged = Support::Utils.deep_merge(Support::Utils.deep_dup(data), prices)
        text = prices[:text_tokens]
        return merged unless text

        follow_thinking(data[:text_tokens] || {}, merged[:text_tokens], text)
        merged[:text_tokens].delete(:context_tiers) if text.key?(THRESHOLD)
        merged
      end

      def check_category(category, tiers)
        keys = CATEGORIES[category].keys
        keys += [THRESHOLD] if category == :text_tokens
        check(tiers, keys, "#{category} key", "#{category} keys", category)
        tiers.except(THRESHOLD).each do |tier, values|
          check_tier("#{category} #{tier}", values, CATEGORIES[category][tier])
        end
        check_threshold(tiers) if category == :text_tokens
      end

      def check_tier(label, values, fields)
        check(values, fields, "#{label} price", "#{label} prices", label)
        values.each do |field, price|
          unless price.is_a?(Numeric) && price.real? && price.finite?
            raise ArgumentError, "The #{label} #{field} must be a number, got #{price.inspect}"
          end
          next unless price.negative?

          raise ArgumentError, "The #{label} #{field} must not be negative, got #{price.inspect}"
        end
      end

      def check(values, keys, name, names, owner = nil)
        unless values.is_a?(Hash)
          raise ArgumentError, "The #{owner} prices must be a Hash of #{keys.join(', ')}, got #{values.inspect}"
        end
        raise ArgumentError, "No price given. Valid #{names}: #{keys.join(', ')}" if values.empty?

        unknown = values.keys - keys
        return if unknown.empty?

        raise ArgumentError, "Unknown #{name}: #{unknown.join(', ')}. Valid #{names}: #{keys.join(', ')}"
      end

      def check_threshold(tiers)
        threshold = tiers[THRESHOLD]
        if tiers.key?(THRESHOLD) && !(threshold.is_a?(Integer) && threshold.positive?)
          raise ArgumentError, 'The text_tokens long_context_threshold must be a positive Integer of tokens, ' \
                               "got #{threshold.inspect}"
        end
        return unless tiers.key?(:long_context) && threshold.nil?

        raise ArgumentError, 'Give text_tokens long_context_threshold with long_context: ' \
                             'the prompt size in tokens above which its prices apply'
      end

      def flat_message(flat)
        nested = flat.group_by { |key, _| FLAT[key].first }.map do |category, prices|
          fields = prices.map { |key, price| "#{FLAT[key].last}: #{price.inspect}" }.join(', ')
          "#{category}: { standard: { #{fields} } }"
        end
        given = flat.map { |key, price| "#{key}: #{price.inspect}" }.join(', ')
        "Prices take the shape of Model#pricing: pass #{nested.join(', ')} in place of #{given}"
      end

      # A thinking price that equals the output price is the same price, so
      # it follows a new output price set without one.
      def follow_thinking(listed, merged, prices)
        prices.each do |tier, values|
          next unless values.is_a?(Hash) && values.key?(:output_per_million)
          next if values.key?(:reasoning_output_per_million)

          listed_tier = listed[tier] || {}
          thinking = listed_tier[:reasoning_output_per_million]
          next unless thinking && thinking == listed_tier[:output_per_million]

          merged[tier][:reasoning_output_per_million] = values[:output_per_million]
        end
      end
    end
  end
end
