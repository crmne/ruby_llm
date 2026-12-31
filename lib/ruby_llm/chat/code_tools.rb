# frozen_string_literal: true

module RubyLLM
  class Chat
    # The tools the model calls from the code it writes, chosen with
    # <tt>with_code_execution(tools:)</tt>. The protocol gets their names
    # with the request's tool preferences and declares them for the code,
    # or raises when its API runs no such code. The chat runs each call the
    # code makes as it runs any other.
    module CodeTools # :nodoc:
      def program_waiting? # :nodoc:
        @provider.program_waiting?(messages, model: @model, protocol: @protocol)
      end

      # Returns the tools programs in the chat's sandbox call, by the names
      # code uses for them.
      def program_tools # :nodoc:
        return {} if native_code_tools?

        chosen = tools.slice(*code_tool_names.map(&:to_sym))
        chosen.each_with_object({}) do |(name, tool), named|
          identifier = name.to_s.gsub(/\W/, '_')
          raise ArgumentError, "Two tools are named #{identifier} in code" if named.key?(identifier)

          named[identifier] = tool
        end
      end

      # Returns +true+ when +call+ may run, +false+ when it was denied, and
      # +nil+ when it waits for a person. A person may have changed the
      # arguments of an +approved+ call, so its tool can still deny it.
      def program_call_decision(call, tool, approved:) # :nodoc:
        return true unless tool.requires_approval?(call)

        decision = tool.approval_resolver&.call(call)
        return decision unless decision.nil?

        true if approved || (tool.approval_resolver.nil? && remembered_tool?(call))
      end

      # Yields a callable that runs a call a program made as the chat runs
      # any other: beside the others when the chat runs calls concurrently,
      # and otherwise at once, in this thread. +done+ gets each call, its
      # result, and the error it raised.
      def with_program_calls(done) # :nodoc:
        unless concurrency && @tool_call_state.concurrent?
          return yield(->(call) { done.call(call, *program_call_outcome(call)) })
        end

        finished = ->(result) { done.call(result.tool_call, result.value, result.error) }
        ToolConcurrency.open(concurrency, done: finished, config: @config) do |start|
          yield(->(call) { start.call(call) { run_program_call(call) } })
        end
      end

      # Returns how many calls of a program may run at once, or +nil+ for
      # no limit.
      def program_workers = @tool_workers # :nodoc:

      def program_task(call) # :nodoc:
        task_for(call, call.input)
      end

      def cancel_program_call(call) # :nodoc:
        cancel_task(call, call.input)
      end

      def save_program(tool_call, state) # :nodoc:
        record_tool_call_input(tool_call, state)
      end

      private

      def program_call_outcome(call)
        [run_program_call(call), nil]
      rescue StandardError => e
        [nil, e]
      end

      def run_program_call(call)
        raise_if_cancelled!
        run_callbacks(:before_tool_call, call)
        result = run_around_tool_call(call) { execute_tool(call) }
        return result if result.equal?(PAUSED)

        run_callbacks(:after_tool_result, tool_result_finish_reason(result) ? result.content : result)
        result
      end

      def native_code_tools?
        @code_execution && @code_execution[:native] == true
      end

      def request_tool_prefs
        names = code_tool_names
        return tool_prefs_without(names) unless native_code_tools?

        names.empty? ? @tool_prefs : @tool_prefs.merge(code: names)
      end

      def tool_prefs_without(names)
        choice = @tool_prefs[:choice]
        return @tool_prefs if TOOL_CHOICE_MODES.include?(choice) || !names.include?(choice.to_s)

        raise ArgumentError, "Only code can call #{choice}, so it cannot be the tool choice. Choose run_code instead"
      end

      # Tools the code in the chat's sandbox calls are described with
      # +run_code+, so the model cannot also call them itself.
      def without_program_tools(offered)
        return offered if native_code_tools?

        offered.except(*code_tool_names.map(&:to_sym))
      end

      def code_tool_selection
        return unless @code_execution && @code_execution[:tools]

        @code_execution[:tools] if native_code_tools? || @code_execution_tool.calls_tools?
      end

      def code_tool_names
        selection = code_tool_selection
        return [] unless selection

        offered = native_code_tools? ? request_tools : tools
        names = selection == true ? approval_free_tool_names(offered) : selected_tool_names(selection)
        unknown = names - offered.keys
        raise ArgumentError, "The chat has no tools named #{unknown.join(', ')}" if unknown.any?

        names.map(&:to_s)
      end

      def approval_free_tool_names(offered)
        registered = tools
        built_in = [@code_execution_tool, @skill_loader, *@file_tools, tool_search_tool, wait_tool].compact
        names = offered.keys - built_in.map { |tool| tool.qualified_name.to_sym }
        names -= deferred_tool_names unless native_code_tools?
        names.select do |name|
          tool = registered[name]
          !tool.computer? && !tool.background? && approval_free?(tool)
        end
      end

      # The approval question of a program's call that +decision+, a
      # Question, its call, or its id, is about.
      def program_approval(decision)
        return (decision if decision.nested_approval?) if decision.is_a?(Question)

        id = (decision.respond_to?(:id) ? decision.id : decision).to_s
        pending_questions.find { |question| question.nested_approval? && question.id == id } if id.include?('/')
      end

      def approve_program_call(decision, question, remember:, arguments:)
        response = question.approval_response(remember:, arguments:)
        recorded = record_answer(question, response)
        decision.respond(response) if recorded && decision.is_a?(Question)
        self
      end

      # A Tool.requires_approval block may decide without the question.
      def decided_in_program?(request)
        return false unless request['call'] && request.dig('params', 'mode') == Question::APPROVAL

        call = Question.from_h(request).tool_call
        resolver = tool_for(call)&.approval_resolver
        !resolver.nil? && !resolver.call(call).nil?
      end

      # A tool that overrides requires_approval? may decide from a call's
      # arguments, so only a call can say it runs without approval.
      def approval_free?(tool)
        [Tool, MCP::Tool].include?(tool.method(:requires_approval?).owner) && !tool.requires_approval?
      end

      def selected_tool_names(selection)
        selection.map do |tool|
          if tool.respond_to?(:to_tool) then tool.to_tool.qualified_name.to_sym
          elsif tool.is_a?(Class) then tool_name_for_choice_class(tool)
          elsif tool.is_a?(Tool) then tool.qualified_name.to_sym
          else tool.to_s.to_sym
          end
        end
      end
    end
  end
end
