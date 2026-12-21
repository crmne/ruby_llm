# frozen_string_literal: true

module RubyLLM
  module Providers
    # xAI API integration
    class XAI < Provider
      protocol :responses, XAI::Responses
      protocol :chat_completions, ChatCompletions, batches: XAI::ChatCompletions::Batches
      protocol :files, Protocols::XAI::Files
      protocol :vector_stores, Protocols::XAI::Collections
      protocol :voices, Protocols::XAI::Voices

      MANAGEMENT_API_BASE = 'https://management-api.x.ai/v1'

      def api_base
        configured_api_base(:xai_api_base, 'https://api.x.ai/v1', endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers
        {
          'Authorization' => "Bearer #{@config.xai_api_key}"
        }
      end

      def account_identity
        account_digest(api_base, @config.xai_api_key)
      end

      # Collections are managed through the Management API, which takes a
      # management key in place of the API key.
      def management_connection # :nodoc:
        raise ConfigurationError, 'xAI collections require config.xai_management_api_key' if management_key.to_s.empty?

        @management_connection ||= Transport::Connection.new(
          self, @config, api_base: MANAGEMENT_API_BASE,
                         signer: ->(_env) { { 'Authorization' => "Bearer #{management_key}" } }
        )
      end

      class << self
        def open_telemetry_name # :nodoc:
          'x_ai'
        end

        def models_dev_provider_ids # :nodoc:
          %w[xai]
        end

        def capabilities
          XAI::Capabilities
        end

        def configuration_options
          %i[xai_api_key xai_api_base xai_management_api_key]
        end

        def configuration_requirements
          %i[xai_api_key]
        end
      end

      private

      def management_key
        @config.xai_management_api_key
      end

      def batch_protocol
        batch_protocol_for_name(:chat_completions)
      end
    end
  end
end
