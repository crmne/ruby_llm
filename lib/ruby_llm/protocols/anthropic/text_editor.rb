# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Anthropic
      # The text editor tool. When the chat has files and no tool of its own
      # by the editor's name, each command becomes a call of the file tool
      # that does the same: view reads a file or lists a folder, create
      # writes a file, and str_replace and insert edit one.
      module TextEditor
        module_function

        EDITOR = 'str_replace_based_edit_tool'
        FOLDERS = ['', '.', '/'].freeze

        def editor_tool_call(call, tools)
          return unless call.name == EDITOR && call.namespace.nil?
          return if call.malformed_arguments? || tools.key?(EDITOR.to_sym) || !tools.key?(:read_file)

          name, arguments = editor_change(call.arguments, tools[:read_file])
          ToolCall.new(id: call.id, provider_call_id: call.provider_call_id, name:, arguments:)
        end

        def editor_change(input, reader)
          path = input['path']
          case input['command']
          when 'create' then ['write_file', { 'path' => path, 'content' => input['file_text'] }]
          when 'str_replace'
            ['edit_file', { 'path' => path, 'old_text' => input['old_str'], 'new_text' => input['new_str'].to_s }]
          when 'insert'
            ['edit_file', { 'path' => path, 'insert_line' => input['insert_line'], 'new_text' => input['insert_text'] }]
          else editor_view(path, input['view_range'], reader)
          end
        end

        def editor_view(path, range, reader)
          return ['list_files', { 'path' => path }] if range.nil? && folder?(path, reader)

          first, last = Array(range).map { |line| Integer(line, exception: false) }
          limit = last - first + 1 if first && last&.positive?
          ['read_file', { 'path' => path, 'offset' => first, 'limit' => limit }.compact]
        end

        def folder?(path, reader)
          FOLDERS.include?(path.to_s) || path.to_s.end_with?('/') ||
            (reader.respond_to?(:folder?) && reader.folder?(path))
        end
      end
    end
  end
end
