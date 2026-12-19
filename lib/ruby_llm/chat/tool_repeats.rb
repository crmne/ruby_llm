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
        return @repeated_tool_calls.last if @repeated_tool_calls&.first == key

        earlier = turn_tool_results(response)
        ids = response.tool_calls.values.reject(&:remote?).select { |call| stuck?(earlier[repeat_key(call)]) }.map(&:id)
        (@repeated_tool_calls = [key, ids]).last
      end

      def repeated_tool_call?(tool_call)
        response = @tool_repeats && messages.reverse_each.find { |message| message.tool_calls.key?(tool_call.id) }
        repeated_tool_call_ids(response).include?(tool_call.id)
      end

      def answer_repeated_tool_calls(response)
        pending_tool_calls(response).to_h.slice(*repeated_tool_call_ids(response)).each_value do |tool_call|
          raise_if_cancelled!
          run_callbacks(:before_message)
          add_tool_result_message(tool_call, repeated_tool_call_result(tool_call))
        end
      end

      def repeated_tool_call_result(tool_call, count = @tool_repeats)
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

      # The results of the calls the turn ran before +response+, oldest
      # first, by tool and arguments. Only a call that ran counts: a call
      # answered as a repeat, denied, skipped, or run by the provider leaves
      # the count as it was. A result with files counts as a new result, and
      # one saved to the chat's files is compared by the file.
      def turn_tool_results(response)
        earlier = turn_messages_before(response)
        results = earlier.select(&:tool_result?).to_h { |message| [message.tool_call_id, message] }
        earlier.flat_map { |message| message.tool_calls.values }.each_with_object({}) do |call, by_key|
          result = results[call.id]
          next unless result && ran?(call, result)

          (by_key[repeat_key(call)] ||= []) << comparable_result(result)
        end
      end

      def ran?(call, result)
        !(call.remote? || call.malformed_arguments? || @tool_call_state.denied?(call) || skipped_result(call) ||
          repeat_answer?(call, result.content))
      end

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
        results && results.size >= @tool_repeats && results.last(@tool_repeats).uniq.one?
      end

      def repeat_key(call)
        [call.qualified_name, canonical_arguments(call.arguments)]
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
