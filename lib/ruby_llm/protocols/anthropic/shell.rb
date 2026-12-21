# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Anthropic
      # The bash tool. When the chat runs code and has no tool of its own
      # named bash, each bash call becomes a shell run of the chat's code
      # execution tool.
      module Shell
        module_function

        BASH = 'bash'

        # A restart has no command: every run starts a new shell.
        def bash_tool_call(call, tools)
          return unless call.name == BASH && call.namespace.nil?
          return if tools.key?(BASH.to_sym) || !tools.key?(RubyLLM::CodeExecution.tool_name.to_sym)

          code = call.arguments['restart'] ? 'true' : call.arguments['command']
          ToolCall.new(id: call.id, provider_call_id: call.provider_call_id, name: RubyLLM::CodeExecution.tool_name,
                       arguments: { 'language' => 'shell', 'code' => code })
        end
      end
    end
  end
end
