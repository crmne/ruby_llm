# frozen_string_literal: true

module RubyLLM
  class Chat
    # Tool lookup by namespace and the ordered batches of client toolsets.
    # When the provider runs a namespace's calls in one response in order,
    # each call waits for the ones before it, and once one fails the rest
    # are answered with the provider's skipped-call error instead of
    # running.
    module ToolSequences # :nodoc:
      private

      def tool_for(call)
        registered = tools
        computer_tool_for(call, registered) || function_tool_for(call, registered)
      end

      def computer_tool_for(call, registered)
        computer = Computer.from_tools(registered)
        return unless computer && !call.remote?

        @provider.computer_tool(computer, call, model: @model, protocol: @protocol)
      end

      def function_tool_for(call, registered)
        tool = registered[call.qualified_name.to_sym] || offered_tool_search(call)
        return if tool&.computer?

        tool if tool && tool.namespace == call.namespace && tool.name.to_s == call.name.to_s
      end

      def partition_tool_sequences(pending)
        executable = {}
        denied = {}
        pending.each do |id, call|
          decision = if skipped_result(call)
                       true
                     elsif !input_pending?(call)
                       execution_decision(call)
                     end
          (decision ? executable : denied)[id] = call unless decision.nil?
        end
        [executable, denied]
      end

      def ordered?(call)
        !skipped_tool_call_error(call).nil?
      end

      def skipped_result(call)
        error = skipped_tool_call_error(call)
        { error: } if error && sequence_failed?(call) && !closes_tool_sequence?(call)
      end

      def closes_tool_sequence?(call, response = response_for(call))
        !response.nil? && @provider.closes_tool_sequence?(call, response, model: @model, protocol: @protocol)
      end

      def response_for(call)
        messages.reverse.find { |message| message.tool_calls.key?(call.id) }
      end

      def skipped_tool_call_error(call)
        @provider.skipped_tool_call_error(call, model: @model, protocol: @protocol)
      end

      def sequence_blocked?(call)
        earlier_sequence_calls(call).any? { |candidate| tool_result_for(candidate).nil? }
      end

      # An exclusive call waits for the calls before it, and the calls after
      # it wait for it, also across rounds: a call held back by one that
      # waits on an approval or a Task stays pending. Calls in +running+
      # run in this round, in order, so they hold nothing back.
      def exclusive_blocked?(call, running = {})
        response = messages.reverse.find { |message| message.tool_calls.key?(call.id) }
        return false unless response

        exclusive = exclusive_call?(call)
        response.tool_calls.take_while { |candidate| candidate.id != call.id }.any? do |earlier|
          (exclusive || exclusive_call?(earlier)) && !running.key?(earlier.id) && tool_result_for(earlier).nil?
        end
      end

      def exclusive_call?(call)
        !call.remote? && tool_for(call)&.exclusive? == true
      end

      def sequence_failed?(call)
        earlier_sequence_calls(call).any? { |candidate| tool_result_for(candidate)&.tool_error_message }
      end

      def earlier_sequence_calls(call)
        return [] unless ordered?(call)

        response = messages.reverse.find { |message| message.tool_calls.key?(call.id) }
        response.tool_calls.take_while { |candidate| candidate.id != call.id }
                .select { |candidate| candidate.namespace == call.namespace }
      end

      def tool_result_for(call)
        messages.reverse.find { |message| message.tool_result? && message.tool_call_id == call.id }
      end
    end
  end
end
