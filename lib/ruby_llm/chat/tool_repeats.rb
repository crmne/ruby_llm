# frozen_string_literal: true

module RubyLLM
  class Chat
    # Answers a call the model repeats without progress instead of running
    # it: one whose tool and arguments returned the same result the last
    # +repeats+ times in the turn's earlier rounds. The transcript holds
    # what it needs, so a persisted chat counts the same in every process.
    module ToolRepeats # :nodoc:
      REPEATS_MARKER = 'REPEATS'

      private

      def repeated_tool_call_ids(response)
        return [] unless @tool_repeats && response

        key = [response.object_id, messages.size, messages.last.object_id, @tool_repeats]
        @repeated_tool_calls = [key, stuck_tool_call_ids(response)] unless @repeated_tool_calls&.first == key
        @repeated_tool_calls.last
      end

      def stuck_tool_call_ids(response)
        calls = response.tool_calls.values.reject { |call| call.remote? || call.malformed_arguments? }
        earlier = turn_tool_results(response, calls.map { |call| repeat_key(call) })
        calls.select { |call| stuck?(earlier[repeat_key(call)]) && !started?(call) }.map(&:id)
      end

      def repeated_tool_call?(tool_call)
        response = @tool_repeats && messages.reverse_each.find { |message| message.tool_calls.key?(tool_call.id) }
        repeated_tool_call_ids(response).include?(tool_call.id)
      end

      # A call that waits on a Task or an answer has run, so it carries on
      # whatever the limit is now.
      def started?(call)
        !tool_call_input(call).nil?
      end

      # Answers the calls with +ids+, as decided under +limit+ before the
      # round's other calls ran. The answer is written as it is, never saved
      # to the chat's files, so later rounds recognize it.
      def answer_repeated_tool_calls(response, ids, limit)
        pending_tool_calls(response).to_h.slice(*ids).each_value do |tool_call|
          raise_if_cancelled!
          run_callbacks(:before_message)
          content = Tool.split_result(repeated_tool_call_result(tool_call, limit)).first
          message = add_message(role: :tool, content:, tool_call_id: tool_call.id,
                                provider_call_id: tool_call.provider_call_id)
          run_callbacks(:after_message, message)
        end
      end

      def repeated_tool_call_result(tool_call, count)
        { error: "This call didn't run: #{tool_call.name} returned the same result for these arguments the last " \
                 "#{count} #{count == 1 ? 'time' : 'times'}. Use that result, change the arguments, or answer." }
      end

      # Returns whether +content+ is the answer to a repeated +call+, under
      # any limit, as the limit may have changed since it was written.
      def repeat_answer?(call, content)
        before, after = Tool.split_result(repeated_tool_call_result(call, REPEATS_MARKER)).first
                            .split("#{REPEATS_MARKER} times", 2)
        /\A#{Regexp.escape(before)}\d+ times?#{Regexp.escape(after)}\z/.match?(content.to_s)
      end

      # The result messages of the calls the turn ran before +response+ with
      # one of +keys+, a tool and its arguments, in the order they were
      # written. Only a call that ran counts: a call answered as a repeat,
      # past the cap, denied, skipped, or run by the provider leaves the
      # count as it was.
      def turn_tool_results(response, keys)
        earlier = turn_messages_before(response)
        calls = turn_tool_calls(earlier, keys)
        earlier.each_with_object(keys.to_h { |key| [key, []] }) do |message, by_key|
          call = calls[message.tool_call_id]
          by_key[repeat_key(call)] << message if call && ran?(call, message)
        end
      end

      def turn_tool_calls(messages, keys)
        messages.flat_map { |message| message.tool_calls.values }
                .select { |call| keys.include?(repeat_key(call)) }.to_h { |call| [call.id, call] }
      end

      def ran?(call, result)
        !(call.remote? || call.malformed_arguments? || @tool_call_state.denied?(call) || skipped_result(call) ||
          capped_tool_call?(call) || repeat_answer?(call, result.content))
      end

      # A result with files counts as a new result, and one saved to the
      # chat's files is compared by the file.
      def comparable_result(result)
        return Object.new if result.attachments.any?

        path = result.spilled_path
        return result.content unless path

        @file_references&.store&.read(path) || Object.new
      rescue StandardError
        Object.new
      end

      def turn_messages_before(response)
        start = (messages.rindex { |message| message.role == :user } || -1) + 1
        ids = response.tool_calls.keys
        messages.drop(start).take_while { |message| ids.none? { |id| message.tool_calls.key?(id) } }
      end

      def stuck?(results)
        results.size >= @tool_repeats &&
          results.last(@tool_repeats).map { |result| comparable_result(result) }.uniq.one?
      end

      def repeat_key(call)
        [call.namespace, call.name.to_s, canonical_arguments(call.arguments)]
      end

      def canonical_arguments(value)
        case value
        when Hash then [:object, value.map { |key, item| [key.to_s, canonical_arguments(item)] }.sort_by(&:first)]
        when Array then [:array, value.map { |item| canonical_arguments(item) }]
        else value
        end
      end
    end
  end
end
