# frozen_string_literal: true

module RubyLLM
  module Providers
    # Native Gemini API implementation
    class Gemini < Provider
      include Protocols::Gemini::RetryInfo

      protocol :gemini, Protocols::Gemini, batches: Protocols::Gemini::Batches
      protocol :interactions, Protocols::Interactions
      protocol :decisions, Protocols::Gemini::Decisions
      protocol :live_transcription, Protocols::Gemini::LiveTranscription
      protocol :files, Protocols::Gemini::Files
      protocol :vector_stores, Protocols::Gemini::FileSearchStores
      protocol :research, Protocols::Interactions::Research
      protocol :voices, Protocols::Gemini::Voices

      def protocol_for(model, operation: nil, tools: {}, **)
        return protocols[:interactions] if Computer.from_tools(tools)
        return protocols[:decisions] if operation == :judge
        return protocols[:interactions] if operation == :animate
        return protocols[:interactions] if operation == :transcribe && model.id == 'gemini-3.5-transcribe'
        return protocols[:live_transcription] if operation == :transcribe && model.id == 'gemini-3.5-transcribe-live'

        super
      end

      def api_base
        configured_api_base(:gemini_api_base, 'https://generativelanguage.googleapis.com/v1beta',
                            endpoints: %r{/models/[^/]+:\w+\z})
      end

      def headers
        {
          'x-goog-api-key' => @config.gemini_api_key
        }
      end

      def account_identity
        account_digest(api_base, @config.gemini_api_key)
      end

      def batch_cost_multiplier(component:, **)
        %i[cache_read cache_write].include?(component) ? 1 : 0.5
      end

      class << self
        def open_telemetry_name # :nodoc:
          'gcp.gemini'
        end

        def models_dev_provider_ids # :nodoc:
          %w[google]
        end

        def capabilities
          Gemini::Capabilities
        end

        def configuration_options
          %i[gemini_api_key gemini_api_base]
        end

        def configuration_requirements
          %i[gemini_api_key]
        end
      end
    end
  end
end
