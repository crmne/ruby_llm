# frozen_string_literal: true

module RubyLLM
  module Providers
    # QwenCloud API integration for Alibaba's Qwen models.
    class QwenCloud < Provider
      CACHE_WRITE_INPUT_MULTIPLIERS = { '1h' => 2 }.freeze
      private_constant :CACHE_WRITE_INPUT_MULTIPLIERS

      # QwenCloud's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include QwenCloud::Chat
        include QwenCloud::Media
      end

      protocol :chat_completions, ChatCompletions

      def api_base
        configured_api_base(:qwencloud_api_base, 'https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1',
                            endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers
        { 'Authorization' => "Bearer #{@config.qwencloud_api_key}" }
      end

      def account_identity
        account_digest(api_base, @config.qwencloud_api_key)
      end

      # QwenCloud answers a passing token rate limit with OpenAI's
      # insufficient_quota code, and an unpaid account with a 400.
      def error_class_for(status) # :nodoc:
        RateLimitError if status == 429
      end

      class << self
        def models_dev_provider_ids # :nodoc:
          %w[alibaba]
        end

        # models.dev prices the five-minute cache write; QwenCloud bills a
        # one-hour write at twice the input price.
        def cache_write_input_multiplier(_model_id, ttl) # :nodoc:
          CACHE_WRITE_INPUT_MULTIPLIERS[ttl.to_s]
        end

        def configuration_options
          %i[qwencloud_api_key qwencloud_api_base]
        end

        def configuration_requirements
          %i[qwencloud_api_key]
        end
      end
    end
  end
end
