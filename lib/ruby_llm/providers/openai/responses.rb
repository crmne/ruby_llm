# frozen_string_literal: true

module RubyLLM
  module Providers
    class OpenAI
      # OpenAI's Responses API, including input-token counting.
      class Responses < Protocols::Responses
        include Protocols::Responses::TokenCounting
        include Protocols::Responses::Compaction
        include OpenAI::Speech

        def document_urls?
          true
        end

        def web_search_sources?
          true
        end

        def background_tool_calls?
          true
        end

        # OpenAI returns encrypted reasoning from every stateless request and
        # rejects the include value that asks for it on some models that do
        # not reason, such as gpt-4o-mini.
        def encrypted_reasoning_on_request?
          false
        end
      end
    end
  end
end
