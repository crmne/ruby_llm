# frozen_string_literal: true

module RubyLLM
  module Providers
    class Bedrock
      module Mantle
        # The Anthropic Messages API on the bedrock-mantle endpoint, which
        # serves Claude generations from Opus 4.7 onward.
        class Anthropic < Protocols::Anthropic
          include Mantle

          ANTHROPIC_VERSION = '2023-06-01'

          def completion_url
            'anthropic/v1/messages'
          end

          def count_tokens_url
            'anthropic/v1/messages/count_tokens'
          end

          def thinking_block_binding?
            false
          end

          def provider_file_references?
            false
          end

          private

          def sync_response(payload, additional_headers = {})
            with_advisor_usage { super(payload, beta_headers(additional_headers, payload)) }
          end

          def post_count_tokens(payload)
            signed_post(count_tokens_url, payload, beta_headers({}, payload))
          end

          def mantle_headers
            super.merge('anthropic-version' => ANTHROPIC_VERSION)
          end
        end
      end
    end
  end
end
