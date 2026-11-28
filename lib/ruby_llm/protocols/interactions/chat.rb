# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Interactions
      module Chat # :nodoc:
        FINISH_REASONS = { 'completed' => :stop, 'requires_action' => :tool_calls, 'incomplete' => :max_tokens }.freeze
        SERVER_TOOL_USAGE_NAMES = { 'google_search' => 'web_search' }.freeze

        module_function

        def finish_reasons = FINISH_REASONS

        def completion_url
          'interactions'
        end

        def render_payload(messages, tools:, temperature:, model:, stream: false, max_output_tokens: nil,
                           schema: nil, thinking: nil, caching: nil, tool_prefs: nil, **)
          ensure_interaction_carries(messages, caching)
          config = { temperature: temperature, max_output_tokens: max_output_tokens }.compact
          config.merge!(render_interaction_thinking(thinking)) if thinking
          choice = tool_prefs&.dig(:choice)
          config[:tool_choice] = render_interaction_choice(choice) if choice
          payload = {
            model: model.id, input: render_interaction_input(messages), stream: stream, store: false,
            system_instruction: messages.select { |message| message.role == :system }.map(&:content).join("\n\n"),
            generation_config: config, tools: render_interaction_tools(tools)
          }
          payload[:response_format] = { type: 'text', mime_type: 'application/json', schema: schema[:schema] } if schema
          payload
        end

        def ensure_interaction_carries(messages, caching)
          if caching.is_a?(Hash) && caching[:id]
            raise ArgumentError, 'Gemini Interactions does not accept a cached content id'
          end

          attachment = messages.select { |message| message.role == :system }.flat_map(&:attachments).first
          raise UnsupportedAttachmentError, attachment.mime_type if attachment
        end

        def render_interaction_thinking(thinking)
          if thinking.disabled? || thinking.budget&.zero?
            raise ArgumentError, 'Gemini Interactions does not expose a thinking-off control'
          end
          raise ArgumentError, 'Gemini Interactions accepts thinking effort, not a token budget' if thinking.budget

          { thinking_level: thinking.effort&.to_s,
            thinking_summaries: render_interaction_summaries(thinking.display) }.compact
        end

        def render_interaction_summaries(display)
          unless [nil, :summarized, :omitted].include?(display)
            raise ArgumentError, 'Gemini Interactions thinking display must be summarized or omitted'
          end

          display == :omitted ? 'none' : 'auto'
        end

        # Gemini requires a signature on the first call of each step in the
        # current turn, which starts at the last user message, and refuses an
        # earlier turn's thought signature once it has gone stale.
        def render_interaction_input(messages)
          calls = messages.flat_map { |message| message.tool_calls.to_a }.to_h { |call| [call.id, call] }
          turn_start = messages.rindex { |message| message.role == :user }
          messages.each_with_index.flat_map do |message, index|
            next [] if message.role == :system

            render_interaction_turn(message, calls, current: turn_start.nil? || index > turn_start)
          end
        end

        def render_interaction_turn(message, calls, current:)
          if interaction_state?(message.raw_content)
            steps = message.raw_content.dig('response', 'steps') || []
            steps = Protocol::ReplayedArguments.blank(steps, message, id: 'id', arguments: 'arguments', empty: {})
            render_interaction_history(steps, current:)
          elsif message.tool_result?
            [render_interaction_result(message, calls)]
          else
            render_interaction_message(message, current:)
          end
        end

        def render_interaction_result(message, calls)
          { type: 'function_result', call_id: message.provider_call_id, name: calls[message.tool_call_id]&.name,
            result: render_interaction_content(message.content, message.attachments) }.compact
        end

        def render_interaction_history(steps, current:)
          answered = interaction_answered_calls(steps)
          steps.filter_map do |step|
            if step['type'] == 'model_output'
              render_interaction_output(step)
            elsif replayed_unsigned?(step, answered, current:)
              step.except('signature')
            else
              step
            end
          end
        end

        def replayed_unsigned?(step, answered, current:)
          step['type'].to_s.start_with?('mcp_server_') || answered.include?(step['id'] || step['call_id']) ||
            (step['type'] == 'thought' && !current)
        end

        def render_interaction_output(step)
          content = Array(step['content']).reject { |part| part['type'] == 'text' && part['text'].to_s.empty? }
          step.merge('content' => content) if content.any?
        end

        def render_interaction_message(message, current:)
          steps = []
          content = render_interaction_content(message.content, message.attachments)
          steps << { type: message.role == :assistant ? 'model_output' : 'user_input', content: } if content.any?
          message.tool_calls.each_with_index do |call, position|
            signature = call.thought_signature || (Gemini::Tools::PLACEHOLDER_SIGNATURE if current && position.zero?)
            steps << { type: 'function_call', id: call.provider_call_id, name: call.name, arguments: call.arguments,
                       signature: }.compact
          end
          steps
        end

        def interaction_state?(content)
          content.is_a?(Hash) && content.dig('response', 'object') == 'interaction'
        end

        def raise_failed_interaction(data, raw)
          message = Array(data['errors']).filter_map { |error| error['message'] }.join('; ')
          raise Error.new("Gemini interaction ended with status #{data['status']}", response: raw) if message.empty?

          raise Error.new(provider_message: message, response: raw, redact: @config&.redact_error_messages)
        end

        def parse_completion_body(data, raw:, model: data['model'] || @model&.id, cost: nil)
          raise_failed_interaction(data, raw) unless %w[completed requires_action incomplete].include?(data['status'])

          steps = data.fetch('steps', [])
          content = parse_interaction_content(steps)
          calls = parse_interaction_calls(steps, response: raw, finish_reason: finish_reasons[data['status']])
          status = interaction_status(data, calls, steps)
          if status == 'requires_action' && calls.empty?
            raise Error.new('Gemini interaction requires an unsupported action', response: raw)
          end

          Message.new(role: :assistant, content: content[:text], attachments: content[:attachments],
                      citations: content[:citations], thinking: parse_interaction_thinking(steps),
                      tool_calls: calls, server_tool_calls: parse_interaction_server_calls(steps),
                      raw_content: kept_interaction(data, steps),
                      model: model, raw: raw, cost: cost,
                      finish_reason: interaction_finish_reason(status, calls),
                      server_tool_use: parse_interaction_server_tool_use(data['usage'] || {}),
                      **parse_interaction_usage(data['usage'] || {}))
        end

        def interaction_status(data, calls, steps)
          return data['status'] unless data['status'] == 'requires_action' && calls.empty?
          return data['status'] if interaction_answered_calls(steps).empty?

          steps.any? { |step| step['type'] == 'model_output' } ? 'completed' : data['status']
        end

        def parse_interaction_server_tool_use(usage)
          Array(usage['grounding_tool_count']).to_h do |grounding|
            tool = grounding['type']
            ["#{SERVER_TOOL_USAGE_NAMES.fetch(tool, tool)}_requests", grounding['count']]
          end
        end

        def kept_interaction(data, steps)
          { 'response' => data.merge('steps' => steps.map { |step| without_search_suggestions(step) }) }
        end

        def interaction_finish_reason(status, calls)
          return :tool_calls unless calls.empty?

          finish_reasons.fetch(status)
        end

        def parse_interaction_thinking(steps)
          thoughts = steps.select { |step| step['type'] == 'thought' }
          text = thoughts.flat_map { |step| Array(step['summary']) }.filter_map { |part| part['text'] }.join
          Thinking.build(text: text.empty? ? nil : text, signature: thoughts.last&.dig('signature'))
        end

        def parse_interaction_usage(usage)
          prompt = usage['total_input_tokens']
          cached = usage['total_cached_tokens'].to_i
          thoughts = usage['total_thought_tokens'].to_i
          {
            input_tokens: prompt && [prompt + usage['total_tool_use_tokens'].to_i - cached, 0].max,
            output_tokens: usage['total_output_tokens'] && (usage['total_output_tokens'] + thoughts),
            cache_read_tokens: usage['total_cached_tokens'], thinking_tokens: usage['total_thought_tokens']
          }
        end
      end
    end
  end
end
