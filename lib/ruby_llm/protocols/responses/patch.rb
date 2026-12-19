# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Responses
      # The apply_patch tool. Each apply_patch_call becomes a call of the
      # chat's file tool that makes the same change: write_file for a new
      # file, edit_file for the hunks of an update, and delete_file. Its
      # result answers the call as apply_patch_call_output.
      module Patch
        module_function

        END_OF_FILE = '*** End of File'

        def parse_patch_calls(output)
          output.select { |item| item['type'] == 'apply_patch_call' }.map do |item|
            name, arguments = patch_change(item['operation'] || {})
            ToolCall.new(provider_call_id: item['call_id'], name:, arguments:)
          end
        end

        def patch_change(operation)
          path = operation['path']
          case operation['type']
          when 'create_file' then ['write_file', { 'path' => path, 'content' => created_content(operation['diff']) }]
          when 'delete_file' then ['delete_file', { 'path' => path }]
          else ['edit_file', { 'path' => path, 'edits' => patch_edits(operation['diff']) }]
          end
        end

        def created_content(diff)
          diff_lines(diff).map { |line| "#{line.delete_prefix('+')}\n" }.join
        end

        # Each hunk replaces its context and removed lines with its context
        # and added lines. The edit tool finds that text in the file.
        def patch_edits(diff)
          hunks = diff_lines(diff).slice_before { |line| line.start_with?('@@') }
          hunks.filter_map do |hunk|
            lines = hunk.reject { |line| line.start_with?('@@') || line == END_OF_FILE }
            ending = hunk.include?(END_OF_FILE) ? '' : "\n"
            next if lines.empty?

            { 'old_text' => hunk_text(lines, '+', ending), 'new_text' => hunk_text(lines, '-', ending) }
          end
        end

        # Each line keeps its newline, so removing lines removes them whole.
        # A hunk at the end of the file leaves the last newline alone, since
        # the file may not end with one.
        def hunk_text(lines, other_side, ending)
          kept = lines.reject { |line| line.start_with?(other_side) }.map { |line| line[1..].to_s }
          kept.empty? ? '' : kept.join("\n") + ending
        end

        def diff_lines(diff)
          diff.to_s.split(/\r?\n/)
        end

        def patch_calls(messages)
          messages.select { |message| message.raw_content.is_a?(Array) }
                  .flat_map(&:raw_content).select { |item| item['type'] == 'apply_patch_call' }
                  .to_h { |item| [item['call_id'], item] }
        end

        def render_patch_result(message)
          error = message.tool_error_message
          { type: 'apply_patch_call_output', call_id: message.provider_call_id,
            status: error ? 'failed' : 'completed', output: error || message.content.to_s }
        end
      end
    end
  end
end
