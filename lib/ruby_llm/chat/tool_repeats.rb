# frozen_string_literal: true

module RubyLLM
  class Chat
    # Answers a call the model repeats without progress instead of running
    # it: one whose tool and arguments returned the same result the last
    # +repeats+ times in the turn. The transcript holds what it needs, so a
    # persisted chat counts the same in every process.
    module ToolRepeats # :nodoc:
      private

      def repeated_tool_call_ids(response)
        return [] unless @tool_repeats && response

        earlier = turn_tool_results(response)
        response.tool_calls.reject(&:remote?).select { |call| stuck?(earlier[repeat_key(call)]) }.map(&:id)
      end

      def repeated_tool_call?(tool_call)
        return false unless @tool_repeats

        response = messages.reverse_each.find { |message| message.tool_calls.key?(tool_call.id) }
        repeated_tool_call_ids(response).include?(tool_call.id)
      end

      def answer_repeated_tool_calls(response)
        pending_tool_calls(response).to_h.slice(*repeated_tool_call_ids(response)).each_value do |tool_call|
          raise_if_cancelled!
          run_callbacks(:before_message)
          add_tool_result_message(tool_call, repeated_tool_call_result(tool_call))
        end
      end

      def repeated_tool_call_result(tool_call)
        { error: "This call didn't run: #{tool_call.name} returned the same result for these arguments the last " \
                 "#{@tool_repeats} #{@tool_repeats == 1 ? 'time' : 'times'}. Use that result, change the " \
                 'arguments, or answer.' }
      end

      # The results of the turn's calls before +response+, oldest first, by
      # tool and arguments. Calls answered as repeats ran nothing, so they
      # leave the count as it was.
      def turn_tool_results(response)
        earlier = turn_messages_before(response)
        results = earlier.select(&:tool_result?).to_h { |message| [message.tool_call_id, message.content] }
        answered = earlier.flat_map { |message| message.tool_calls.values }.select { |call| results.key?(call.id) }
        answered.each_with_object({}) do |call, by_key|
          next if results[call.id] == Tool.split_result(repeated_tool_call_result(call)).first

          (by_key[repeat_key(call)] ||= []) << results[call.id]
        end
      end

      def turn_messages_before(response)
        start = (messages.rindex { |message| message.role == :user } || -1) + 1
        ids = response.tool_calls.keys
        messages.drop(start).take_while { |message| ids.none? { |id| message.tool_calls.key?(id) } }
      end

      def stuck?(results)
        results && results.size >= @tool_repeats && results.last(@tool_repeats).uniq.one?
      end

      def repeat_key(call)
        [call.qualified_name, canonical_arguments(call.arguments)]
      end

      def canonical_arguments(value)
        case value
        when Hash then value.map { |key, item| [key.to_s, canonical_arguments(item)] }.sort_by(&:first)
        when Array then value.map { |item| canonical_arguments(item) }
        else value
        end
      end
    end
  end
end
