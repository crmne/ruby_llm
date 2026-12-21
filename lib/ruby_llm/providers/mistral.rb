# frozen_string_literal: true

module RubyLLM
  module Providers
    # Mistral API integration.
    class Mistral < Provider
      protocol :chat_completions, ChatCompletions, batches: Mistral::ChatCompletions::Batches
      protocol :conversations, Conversations
      protocol :files, Protocols::Mistral::Files
      protocol :vector_stores, Protocols::Mistral::Libraries
      protocol :voices, Protocols::Mistral::Voices

      def protocol_for(model, operation: nil, **)
        return Conversations if operation == :paint

        super
      end

      def transcription_done_event_required? # :nodoc:
        true
      end

      def count_tokens(messages, model:, tools: {}, protocol: nil, **) # rubocop:disable Lint/UnusedMethodArgument
        InputTokens.new(self, model).count_tokens(messages, tools:, **)
      end

      def api_base
        configured_api_base(:mistral_api_base, 'https://api.mistral.ai/v1', endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers
        {
          'Authorization' => "Bearer #{@config.mistral_api_key}"
        }
      end

      def batch_cost_multiplier(**) = 0.5

      class << self
        def open_telemetry_name # :nodoc:
          'mistral_ai'
        end

        def models_dev_provider_ids # :nodoc:
          %w[mistral]
        end

        def capabilities
          Mistral::Capabilities
        end

        def models_dev_alias(...)
          Mistral::Models.models_dev_alias(...)
        end

        def configuration_options
          %i[mistral_api_key mistral_api_base]
        end

        def configuration_requirements
          %i[mistral_api_key]
        end
      end
    end
  end
end
