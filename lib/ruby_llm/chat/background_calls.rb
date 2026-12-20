# frozen_string_literal: true

module RubyLLM
  class Chat
    # Tool calls that run while the model goes on, from a Tool declared with
    # Tool.background that returned a Task. The call's first result says
    # it is running, and the result it ends with follows in a later round,
    # once a response from the model came in between. The transcript holds
    # both results, and the Task persists on the call, so any process can
    # deliver the result. A provider that can't take a result later reads
    # each call with its final result in place of the first.
    module BackgroundCalls # :nodoc:
      RUNNING_RESULT = 'The call is still running. Its result follows in a later message.'

      # A person's message ends the wait the model called, so the model
      # answers it while the calls run.
      def end_waits_for_person # :nodoc:
        response = pending_tool_response
        return unless response

        calls = pending_tool_calls(response).values
        return unless calls.all? { |call| tool_for(call).is_a?(Tools::Wait) && paused?(call) }

        calls.each do |call|
          record_tool_call_input(call, nil)
          run_callbacks(:before_message)
          add_tool_result_message(call, Tools::Wait::NO_NEWS)
        end
      end

      private

      def running_result?(message)
        message.finish_reason == :running
      end

      def background_call?(tool)
        tool.background? && @tool_call_state.running_results? && background_tool_calls?
      end

      def background_tool_calls?
        @provider.background_tool_calls?(@model, protocol: @protocol)
      end

      def run_in_background(tool_call, task)
        record_tool_call_input(tool_call, task.to_h)
        Tool::Running.new(task.status_message || RUNNING_RESULT)
      end

      def wait_tool
        return unless @tools.each_value.any?(&:background?) || messages.any? { |message| running_result?(message) }
        return unless background_tool_calls?

        @wait_tool ||= Tools::Wait.new(running: -> { background_calls.any? },
                                       waitable: -> { background_calls.any? { |call| response_since_result?(call) } },
                                       arrived: ->(tool_call) { result_arrived_after?(tool_call) })
      end

      # Returns the calls whose first result says they run, that have no
      # final result yet, and whose Task is still on record.
      def background_calls
        running = {}
        messages.each do |message|
          next unless message.tool_result?

          running_result?(message) ? running[message.tool_call_id] = true : running.delete(message.tool_call_id)
        end
        running.keys.filter_map { |id| find_tool_call(id) }.select { |call| tool_call_input(call)&.key?('task') }
      end

      def background_task_states
        background_calls.map { |tool_call| [tool_call, tool_call_input(tool_call)] }
      end

      def background_waiting?
        answered? && background_calls.any?
      end

      def in_call_order(tool_calls)
        ids = messages.flat_map { |message| message.tool_calls.keys }
        tool_calls.sort_by { |tool_call| ids.rindex(tool_call.id) }
      end

      # The background calls whose Task a compaction must keep in the
      # request, with the call each result answers.
      def open_background_messages
        ids = background_calls.map(&:id)
        messages.select { |message| message.tool_calls.keys.intersect?(ids) }
      end

      # Resumes each call the model has heard from since its last result
      # and that waits on no answer, and adds the result of each that
      # finished.
      def deliver_background_results
        due = background_calls.select { |tool_call| response_since_result?(tool_call) && !input_pending?(tool_call) }
        return if due.empty?

        ids = due.map(&:id)
        claimed = @tool_call_state.claim(ids, executing: ids) { due.to_h { |call| [call, max_run_time_for(call)] } }
        resume_background_calls(due.select { |tool_call| claimed.include?(tool_call.id) }, claimed)
      end

      # A finished call keeps its Task until its result is saved, so a
      # later round delivers the result again if saving fails.
      def resume_background_calls(tool_calls, claimed)
        @delivering = true
        tool_calls.each do |tool_call|
          result = execute_tool_with_callbacks(tool_call)
          next if result.equal?(PAUSED)

          run_callbacks(:before_message)
          add_tool_result_message(tool_call, result)
          record_tool_call_input(tool_call, nil)
        end
        finished = true
      rescue SignalException, SystemExit, StandardError => e
        stopped_by = e
        raise
      ensure
        @delivering = false
        @tool_call_state.release(claimed, stopped_by, finished:)
      end

      def response_since_result?(tool_call)
        last = messages.rindex { |message| message.tool_result? && message.tool_call_id == tool_call.id }
        messages.drop(last + 1).any? { |message| message.role == :assistant && !blank_response?(message) }
      end

      def result_arrived_after?(wait_call)
        start = messages.index { |message| message.tool_calls.key?(wait_call.id) }
        messages.drop(start + 1).any? do |message|
          message.tool_result? && message.tool_call_id != wait_call.id && !running_result?(message)
        end
      end

      # Gives each background call its final result in place of the first,
      # for a provider that takes one result per call. A call still running
      # keeps the result that says so.
      def with_results_in_place(list)
        running = list.select { |message| running_result?(message) }.map(&:tool_call_id)
        return list if running.empty? || background_tool_calls?

        finals = final_results(list, running)
        list.filter_map { |message| in_place(message, finals) }
      end

      def in_place(message, finals)
        return finals.fetch(message.tool_call_id, message) if running_result?(message)

        message unless finals.each_value.any? { |final| final.equal?(message) }
      end

      def final_results(list, running)
        list.each_with_object({}) do |message, finals|
          next unless message.tool_result? && !running_result?(message) && running.include?(message.tool_call_id)

          finals[message.tool_call_id] = message
        end
      end
    end
  end
end
