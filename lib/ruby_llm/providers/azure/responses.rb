# frozen_string_literal: true

module RubyLLM
  module Providers
    class Azure < Provider
      # Azure's dialect of the OpenAI Responses API, served from the
      # implicitly versioned openai/v1 base. The model field carries the
      # deployment name, as on Chat Completions. Azure rejects the
      # user_data file upload purpose.
      class Responses < Protocols::Responses
        include Azure::Videos
        include Azure::Images
        include Azure::Audio
        include Azure::Moderation
        include Protocols::Responses::Compaction

        OUTPUT_ONLY_TYPES = %w[remote_function_call remote_function_call_output].freeze
        private_constant :OUTPUT_ONLY_TYPES

        def completion_url
          "#{@provider.azure_openai_v1_base}/responses"
        end

        def document_urls?
          true
        end

        def web_search_sources?
          true
        end

        # Like OpenAI, Azure returns encrypted reasoning from every stateless
        # request without being asked.
        def encrypted_reasoning_on_request?
          false
        end

        def provider_file_upload_options(_attachment)
          { purpose: 'assistants' }
        end

        private

        # Foundry can return remote function steps, but Azure's Responses
        # endpoint rejects both kinds of item as input on the next turn.
        def render_conversation(...)
          super.reject { |item| OUTPUT_ONLY_TYPES.include?(item['type']) }
        end
      end
    end
  end
end
