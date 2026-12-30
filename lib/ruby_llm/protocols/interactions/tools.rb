# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Interactions
      module Tools # :nodoc:
        module_function

        def render_interaction_tools(tools)
          if Computer.from_tools(tools)
            conflicts = tools.keys.map(&:to_s) & ComputerUse::ACTIONS
            raise ArgumentError, "Computer actions conflict with tools: #{conflicts.join(', ')}" if conflicts.any?
          end

          tools.values.map do |tool|
            if tool.computer?
              next RubyLLM::Support::Utils.deep_merge({ type: 'computer_use', environment: 'browser' },
                                                      tool.provider_options)
            end

            parameters = tool.parameters_schema ||
                         Tool::SchemaDefinition.from_parameters(tool.declared_parameters)&.json_schema
            Support::Utils.deep_merge({ type: 'function', name: tool.name, description: tool.description,
                                        parameters: parameters }.compact, tool.provider_options)
          end
        end

        def render_interaction_choice(choice)
          return 'any' if choice == :required
          return choice.to_s if %i[auto none].include?(choice)

          { allowed_tools: { mode: 'any', tools: [choice.to_s] } }
        end

        def parse_interaction_calls(steps, response: nil, finish_reason: nil)
          answered = interaction_answered_calls(steps)
          pending = steps.select { |step| step['type'] == 'function_call' && !answered.include?(step['id']) }
          cut_off = finish_reason == :max_tokens && pending.any? && [nil, '', {}].include?(pending.last['arguments'])
          raise ToolCallTruncatedError.new(response:) if cut_off

          calls = pending.map do |step|
            ToolCall.new(provider_call_id: step.fetch('id'), name: step.fetch('name'),
                         **ToolCall.parse_arguments(step['arguments'], response:, finish_reason:),
                         thought_signature: step['signature'])
          end
          ToolCall.index(calls, by: :provider_call_id)
        end

        def interaction_answered_calls(steps)
          calls = steps.filter_map { |step| step['id'] if step['type'] == 'function_call' }
          results = steps.filter_map { |step| step['call_id'] if step['type'] == 'function_result' }
          calls & results
        end

        def parse_interaction_server_calls(steps)
          answered = interaction_answered_calls(steps)
          steps.filter_map do |step|
            type = step['type'].to_s
            next unless type.end_with?('_call', '_result')
            next if type.start_with?('function_') && !answered.include?(step['id'] || step['call_id'])

            kept = without_search_suggestions(step)
            ServerToolCall.new(type: type, id: kept['id'] || kept['call_id'], name: kept['name'],
                               input: kept['arguments'], result: kept['result'], raw: kept,
                               search_suggestions: search_suggestions(step))
          end
        end

        # Google's terms forbid storing search suggestions, and a replayed
        # google_search_result keeps the shape it needs without them.
        def without_search_suggestions(step)
          return step unless step['type'] == 'google_search_result'

          step.merge('result' => Array(step['result']).map { |item| item.except('search_suggestions') })
        end

        def search_suggestions(step)
          suggestions = Array(step['result']).filter_map { |item| item['search_suggestions'] if item.is_a?(Hash) }
          suggestions.join unless suggestions.empty?
        end
      end
    end
  end
end
