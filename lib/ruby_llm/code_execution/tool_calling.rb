# frozen_string_literal: true

require 'json'

module RubyLLM
  class CodeExecution
    # Lets the code of a +run_code+ call use the chat's tools: describes
    # them to the model and runs the code as a Program.
    module ToolCalling # :nodoc:
      TOOLS_NOTE = "A call returns the tool's result, as data when it is a JSON object or list, " \
                   'and raises ToolError when it fails. Make calls in parallel with threads or Promise.all. ' \
                   'Results reach only the code, so print what you need. The program may run again from the ' \
                   'top after the user answers a question, with the results it already had, so its calls must ' \
                   'not depend on the time or on randomness it does not seed.'

      # Every call runs on its own when the code may call a tool declared
      # with Tool.exclusive.
      def exclusive? # :nodoc:
        @code_tools.call.each_value.any?(&:exclusive?)
      end

      # Returns whether a language the sandbox runs can call tools.
      def calls_tools? # :nodoc:
        languages.intersect?(Client.languages)
      end

      private

      def with_program(language, tool_call, paused)
        tools = @code_tools.call
        return yield if tools.empty? || tool_call.nil? || !Client.languages.include?(language.name)

        program = Program.new(chat: @chat, tool_call:, tools:, state: paused, progress: progress_listener)
        result = yield(program)
        program.halted? ? Tool::Halt.new(result) : result
      end

      def run_code(runner, language, script, workspace, program:, **)
        if program.nil?
          return run_in_sandbox(runner, language.command(script), workspace, output: progress_listener, **)
        end

        command = Client.command(language, script, workspace.source)
        program.run(workspace) do |bridge, output|
          run_in_sandbox(runner, command, workspace, output:, writable: [workspace.requests],
                                                     env: Client.env(bridge, program.seed), **)
        end
      end

      def program_notes(program, result)
        program ? program.report(result.timed_out? || result.exit_code != 0) : {}
      end

      def tools_note
        tools = @code_tools.call
        callers = Client::EXAMPLES.slice(*languages).values
        return if tools.empty? || callers.empty?

        lines = tools.map { |name, tool| tool_line(name, tool) }
        ['Code can call the tools below, always through the tools object, which every program has: ' \
         "#{callers.join('; ')}. Only code can call them.", TOOLS_NOTE, *lines].join(' ')
      end

      def tool_line(name, tool)
        schema = (tool.parameters_schema || {}).except('strict', 'additionalProperties')
        "<tool call=\"tools.#{name}\" arguments=#{JSON.generate(schema)}>#{tool.description}</tool>"
      end
    end
  end
end
