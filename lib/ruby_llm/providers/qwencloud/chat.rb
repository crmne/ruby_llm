# frozen_string_literal: true

module RubyLLM
  module Providers
    class QwenCloud
      # Chat methods of the QwenCloud API integration
      # https://docs.qwencloud.com/api-reference/chat/openai-chat
      module Chat
        PROMPT_CACHE_OPTIONS = %i[ttl mode].freeze

        module_function

        def render_role(role)
          role.to_s
        end

        # max_tokens leaves reasoning uncounted on most models that think, and
        # only those take max_completion_tokens.
        def max_output_tokens_field(model)
          model.supports?(:reasoning) ? :max_completion_tokens : :max_tokens
        end

        def render_payload(messages, tools:, temperature:, model:, stream: false, max_output_tokens: nil,
                           schema: nil, thinking: nil, citations: false, caching: nil, tool_prefs: nil)
          payload = super
          return payload unless thinking&.enabled?

          payload.delete(:reasoning_effort) if thinking.disabled?
          payload[:enable_thinking] = !thinking.disabled?
          payload[:thinking_budget] = thinking.budget if thinking.budget && !thinking.disabled?
          payload
        end

        def render_thinking(msg)
          text = msg.thinking&.text if msg.role == :assistant
          text ? { reasoning_content: text } : {}
        end

        def prompt_cache_options(caching)
          options = caching.to_h.transform_keys(&:to_sym)
          unsupported = options.keys - PROMPT_CACHE_OPTIONS
          return options if unsupported.empty?

          raise ArgumentError,
                "QwenCloud prompt caching accepts :ttl and :mode, got #{format_cache_option_keys(unsupported)}"
        end

        def cache_option_names = PROMPT_CACHE_OPTIONS

        # Without a mode, the API sets no automatic breakpoint.
        def build_prompt_cache_options(options)
          { mode: 'implicit' }.merge(super)
        end

        # Every model with explicit caching reads cache_control; only some
        # read prompt_cache_breakpoint, and a request may not mix the two.
        def cache_breakpoint(msg)
          control = { type: 'ephemeral' }
          control[:ttl] = render_cache_lifetime(msg.cache_ttl) if msg.cache_ttl
          { cache_control: control }
        end

        def parse_completion_usage(data)
          super.merge(cache_write_tokens_by_ttl: cache_write_tokens_by_ttl(data['usage'] || {}))
        end

        def cache_write_tokens(usage)
          usage.dig('prompt_tokens_details', 'cache_creation_input_tokens') || super
        end

        def cache_write_tokens_by_ttl(usage)
          usage.dig('prompt_tokens_details', 'cache_creation')&.transform_keys do |key|
            key[/\Aephemeral_(.+)_input_tokens\z/, 1]
          end
        end
      end
    end
  end
end
