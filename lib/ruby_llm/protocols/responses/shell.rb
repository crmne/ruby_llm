# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Responses
      # The shell tool in local mode. A shell_call the response does not
      # answer itself asks the application to run its commands, so each
      # command becomes a shell run of the chat's code execution tool, and
      # their results answer the call as one shell_call_output. Each run
      # carries the shell_call's call_id with its position.
      module Shell
        module_function

        SEPARATOR = '/'
        SHELL_OUTPUT_FIELDS = %w[exit_code stdout stderr error].freeze
        CUT_EXIT_CODE = /\A\{\s*"exit_code":\s*(-?\d+)/

        def parse_shell_calls(output)
          answered = answered_shell_calls(output)
          output.select { |item| local_shell_call?(item, answered) }.flat_map do |item|
            Array(item.dig('action', 'commands')).each_with_index.map do |command, index|
              ToolCall.new(provider_call_id: [item['call_id'], index].join(SEPARATOR),
                           name: RubyLLM::CodeExecution.tool_name,
                           arguments: { 'language' => 'shell', 'code' => command })
            end
          end
        end

        def local_shell_call?(item, answered)
          item['type'] == 'shell_call' && !answered.include?(item['call_id'])
        end

        def answered_shell_calls(output)
          output.filter_map { |item| item['call_id'] if item['type'] == 'shell_call_output' }
        end

        def local_shell_output?(output)
          answered = answered_shell_calls(output)
          output.any? { |item| local_shell_call?(item, answered) }
        end

        def shell_calls(messages)
          messages.select { |message| message.raw_content.is_a?(Array) }
                  .flat_map(&:raw_content).select { |item| item['type'] == 'shell_call' }
                  .to_h { |item| [item['call_id'], item] }
        end

        def shell_call_id(message, calls)
          call_id = message.provider_call_id.to_s.rpartition(SEPARATOR).first
          call_id if calls.key?(call_id)
        end

        # A shell_call is answered once every one of its commands has a
        # result, at the position of the last of them.
        def render_shell_result(message, messages, call)
          prefix = "#{call['call_id']}#{SEPARATOR}"
          results = messages.select { |result| result.provider_call_id.to_s.start_with?(prefix) }
          return [] unless results.last.equal?(message) && results.size == Array(call.dig('action', 'commands')).size

          limit = call.dig('action', 'max_output_length')
          results = results.sort_by { |result| result.provider_call_id.to_s.delete_prefix(prefix).to_i }
          [{ type: 'shell_call_output', call_id: call['call_id'], max_output_length: limit,
             output: results.map { |result| render_shell_run(result, limit) } }.compact,
           *render_shell_files(call['call_id'], results)]
        end

        # shell_call_output carries only text, so the files the commands
        # left, and the report's notes about them, follow it.
        def render_shell_files(call_id, results)
          notes = results.flat_map { |result| shell_notes(shell_report(result)) }
          attachments = results.flat_map(&:attachments)
          return [] if notes.empty? && attachments.empty?

          parts = [{ type: 'input_text', text: ["Files from shell call #{call_id}:", *notes].join("\n") }]
          parts.concat(render_content(nil, attachments)) if attachments.any?
          [{ role: 'user', content: parts }]
        end

        def shell_notes(report)
          report.except(*SHELL_OUTPUT_FIELDS).map { |key, value| "#{key}: #{Array(value).join(', ')}" }
        end

        def render_shell_run(result, limit)
          report = shell_report(result)
          stderr = [report['stderr'], report['error']].compact.reject(&:empty?).join("\n")
          { stdout: limited(report['stdout'], limit), stderr: limited(stderr, limit), outcome: shell_outcome(report) }
        end

        # A cut report keeps its error with a note after it.
        def shell_outcome(report)
          return { type: 'timeout' } if report['error'].to_s.start_with?(RubyLLM::CodeExecution::TIMEOUT_ERROR)

          code = report['exit_code']
          return { type: 'exit', exit_code: code } if code.is_a?(Integer)

          { type: 'exit', exit_code: 1 }
        end

        def shell_report(result)
          report = JSON.parse(result.content.to_s)
          report.is_a?(Hash) ? report : { 'stdout' => result.content.to_s }
        rescue JSON::ParserError
          cut_shell_report(result.content.to_s)
        end

        # A report too long to keep whole is stored as its start, which is
        # no longer JSON but still opens with the exit code.
        def cut_shell_report(text)
          { 'exit_code' => text[CUT_EXIT_CODE, 1]&.to_i, 'stdout' => text }.compact
        end

        def limited(text, limit)
          text = text.to_s
          limit ? text[0, limit] : text
        end
      end
    end
  end
end
