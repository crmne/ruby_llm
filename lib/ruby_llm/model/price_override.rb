# frozen_string_literal: true

module RubyLLM
  class Model
    # Checks the prices Configuration#price takes, by category as
    # Model#pricing reads them, and lays them over a model's registry
    # pricing.
    module PriceOverride # :nodoc:
      FIELDS = {
        input: :input_per_million,
        output: :output_per_million,
        cache_read: :cache_read_input_per_million,
        cache_write: :cache_write_input_per_million,
        thinking: :reasoning_output_per_million
      }.freeze

      CATEGORIES = {
        text_tokens: %i[input output cache_read cache_write thinking],
        images: %i[input output],
        audio_tokens: %i[input output],
        embeddings: %i[input],
        characters: %i[input],
        audio_seconds: %i[input],
        search_units: %i[input]
      }.freeze

      TIERS = %i[long_context batch].freeze
      TEXT_KEYS = (CATEGORIES[:text_tokens] + TIERS + %i[long_context_threshold]).freeze
      TOKEN_KEYS = %i[input output cache_read cache_write].freeze
      UNITS = %i[characters audio_seconds search_units].freeze

      module_function

      def parse(prices)
        raise ArgumentError, "No price given. #{valid('price categories', CATEGORIES.keys)}" if prices.empty?

        flat = prices.select { |key, value| TOKEN_KEYS.include?(key) || (UNITS.include?(key) && !value.is_a?(Hash)) }
        raise ArgumentError, flat_message(flat) if flat.any?

        unknown = prices.keys - CATEGORIES.keys
        if unknown.any?
          raise ArgumentError, "Unknown price category: #{unknown.join(', ')}. " \
                               "#{valid('price categories', CATEGORIES.keys)}"
        end

        prices.to_h { |category, values| [category, parse_category(category, values)] }
      end

      def apply(data, prices)
        merged = Support::Utils.deep_merge(Support::Utils.deep_dup(data), prices)
        text = prices[:text_tokens]
        return merged unless text

        follow_thinking(data[:text_tokens] || {}, merged[:text_tokens], text)
        merged[:text_tokens].delete(:context_tiers) if text.key?(:long_context_threshold)
        merged
      end

      def parse_category(category, values)
        text = category == :text_tokens
        check(category, values, text ? TEXT_KEYS : CATEGORIES[category])
        standard = values.slice(*CATEGORIES[category])
        parsed = {}
        parsed[:standard] = tier(category, standard) if standard.any?
        text ? parsed.merge(text_tiers(values)) : parsed
      end

      def text_tiers(values)
        tiers = values.slice(*TIERS).to_h do |name, tier_values|
          label = "text_tokens #{name}"
          check(label, tier_values, CATEGORIES[:text_tokens])
          [name, tier(label, tier_values)]
        end
        threshold = values[:long_context_threshold]
        tiers[:long_context_threshold] = check_threshold(threshold) if values.key?(:long_context_threshold)
        if tiers[:long_context] && threshold.nil?
          raise ArgumentError, 'Give text_tokens long_context_threshold with long_context: ' \
                               'the prompt size in tokens above which its prices apply'
        end
        tiers
      end

      def tier(label, values)
        values.to_h do |field, price|
          unless price.is_a?(Numeric)
            raise ArgumentError, "The #{label} #{field} price must be a number, got #{price.inspect}"
          end

          [FIELDS.fetch(field), price]
        end
      end

      def check(label, values, keys)
        unless values.is_a?(Hash)
          raise ArgumentError, "The #{label} prices must be a Hash of #{keys.join(', ')}, got #{values.inspect}"
        end
        raise ArgumentError, "No #{label} price given. #{valid("#{label} prices", keys)}" if values.empty?

        unknown = values.keys - keys
        return if unknown.empty?

        raise ArgumentError, "Unknown #{label} price: #{unknown.join(', ')}. #{valid("#{label} prices", keys)}"
      end

      def check_threshold(threshold)
        return threshold if threshold.is_a?(Integer) && threshold.positive?

        raise ArgumentError, 'The text_tokens long_context_threshold must be a positive Integer of tokens, ' \
                             "got #{threshold.inspect}"
      end

      def valid(label, keys)
        "Valid #{label}: #{keys.join(', ')}"
      end

      def flat_message(flat)
        nested = []
        tokens = flat.slice(*TOKEN_KEYS)
        nested << "text_tokens: { #{pairs(tokens)} }" if tokens.any?
        flat.except(*TOKEN_KEYS).each { |unit, price| nested << "#{unit}: { input: #{price.inspect} }" }
        "Prices go under their category: pass #{nested.join(', ')} in place of #{pairs(flat)}"
      end

      def pairs(prices)
        prices.map { |key, price| "#{key}: #{price.inspect}" }.join(', ')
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
