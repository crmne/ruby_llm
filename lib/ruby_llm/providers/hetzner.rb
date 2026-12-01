# frozen_string_literal: true

module RubyLLM
  module Providers
    # Hetzner Inference API integration.
    class Hetzner < Provider
      # Hetzner's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Hetzner::Chat
      end

      protocol :chat_completions, ChatCompletions

      # Hetzner counts tokens only on its Anthropic-compatible route,
      # whichever protocol the chat itself runs on. Its cache takes no
      # request option, so the count renders no cache markers.
      def count_tokens(messages, model:, tools: {}, **options)
        Anthropic.new(self, model).count_tokens(messages, tools:, **options.except(:protocol), caching: false)
      end

      def api_base
        configured_api_base(:hetzner_api_base, 'https://inference.hetzner.com/v1', endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers
        { 'Authorization' => "Bearer #{@config.hetzner_api_key}" }
      end

      class << self
        def models_dev_provider_ids # :nodoc:
          %w[hetzner]
        end

        def configuration_options
          %i[hetzner_api_key hetzner_api_base]
        end

        def configuration_requirements
          %i[hetzner_api_key]
        end

        # Returns +true+: model ids are accepted as given, so models Hetzner
        # adds work before the registry lists them. Call
        # RubyLLM.models.refresh to pull the live catalog.
        def assume_models_exist?
          true
        end
      end
    end
  end
end
