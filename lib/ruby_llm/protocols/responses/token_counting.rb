# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Responses
      # The Responses input-token counting endpoint.
      module TokenCounting
        COUNT_TOKENS_KEYS = %i[model input instructions tools tool_choice parallel_tool_calls reasoning text].freeze

        module_function

        def count_tokens_url
          "#{completion_url}/input_tokens"
        end

        def render_count_tokens_payload(messages, model:, tool_prefs: nil, **)
          payload = render_payload(messages, model: model, temperature: nil, tool_prefs:, **)
          payload = apply_code_tools(payload, tool_prefs[:code]) if tool_prefs&.dig(:code)
          apply_tool_search(payload).slice(*COUNT_TOKENS_KEYS)
        end

        def parse_count_tokens_response(response)
          response.body.fetch('input_tokens')
        end
      end
    end
  end
end
