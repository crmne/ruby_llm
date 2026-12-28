# frozen_string_literal: true

module RubyLLM
  class FileStore
    module Tools
      # The +edit_file+ tool: replaces exact spans of text files, one or
      # several in a call, all or none.
      class Edit < Base # :nodoc:
        Change = Struct.new(:label, :path, :old_text, :new_text, :replace_all, :whole_lines, :end_of_file) # :nodoc:
        EDIT_KEYS = %w[old_text new_text replace_all whole_lines end_of_file].freeze
        LINE_ENDING = /\r?\n\z/

        def self.tool_name
          'edit_file'
        end

        def description
          'Changes text files you have read by replacing old_text, which must appear exactly once, with ' \
            'new_text. A text file attached to the question counts as read, at its file name. Include ' \
            'surrounding text to make old_text unique, or set replace_all. Pass edits for several changes in ' \
            'one call, to one file or several: they apply in order, all or none.'
        end

        def parameters_schema
          {
            'type' => 'object',
            'properties' => {
              'path' => { 'type' => %w[string null], 'description' => 'The file to change' },
              'old_text' => { 'type' => %w[string null], 'description' => 'The exact text to replace' },
              'new_text' => { 'type' => %w[string null], 'description' => 'The text to put in its place' },
              'replace_all' => { 'type' => %w[boolean null], 'description' => 'Replace every occurrence' },
              'edits' => { 'type' => %w[array null], 'description' => 'Several changes; each may name a path',
                           'items' => edit_schema }
            },
            'additionalProperties' => false
          }
        end

        # +insert_line+ is not in the schema the model sees: it carries the
        # insert command of a provider's native editor, which RubyLLM turns
        # into this call. So do +whole_lines+ and +end_of_file+ in an edit,
        # for a native patch: its old_text matches only complete lines, and
        # with +end_of_file+ only the last ones.
        def execute(path: nil, old_text: nil, new_text: nil, replace_all: false, edits: nil, insert_line: nil)
          return insert(path, insert_line, new_text) if insert_line

          guarded_write do |write|
            raise ToolError, 'Pass old_text and new_text, or edits, not both.' if edits && (old_text || new_text)

            changes = changes_for(path, old_text, new_text, replace_all, edits)
            store.with_lock do
              files = apply(changes)
              write_all(files, write) || report(files)
            end
          end
        end

        private

        def insert(path, line, text)
          guarded_write do |write|
            store.with_lock do
              path = path_for(path)
              content = contents(path)
              lines = content.lines
              unless line.is_a?(Integer) && line.between?(0, lines.size)
                raise ToolError, "insert_line must be between 0 and #{lines.size}, the lines in #{path}."
              end

              raise ToolError, 'Pass new_text, the text to insert.' if text.nil?

              lines[line - 1] += "\n" if line.positive? && !lines[line - 1].end_with?("\n")
              lines.insert(line, text.end_with?("\n") || line == lines.size ? text : "#{text}\n")
              write.call(path, with_endings_of(content, lines.join))
              "Inserted the text after line #{line} of #{path}."
            end
          end
        end

        def edit_schema
          {
            'type' => 'object',
            'properties' => {
              'path' => { 'type' => %w[string null] },
              'old_text' => { 'type' => 'string' },
              'new_text' => { 'type' => 'string' },
              'replace_all' => { 'type' => %w[boolean null] }
            },
            'required' => %w[old_text new_text],
            'additionalProperties' => false
          }
        end

        def changes_for(path, old_text, new_text, replace_all, edits)
          return batch(path, edits) unless edits.nil?
          raise ToolError, 'Pass path.' if path.to_s.strip.empty?

          [Change.new('', path, old_text, new_text, replace_all)]
        end

        def batch(path, edits)
          raise ToolError, 'edits must be an array of objects.' unless edits.is_a?(Array)
          raise ToolError, 'edits is empty.' if edits.empty?

          edits.each_with_index.map do |edit, index|
            unless edit.is_a?(Hash)
              raise ToolError, "Edit #{index + 1} is not an object. Pass each edit as an object with " \
                               'old_text and new_text.'
            end

            edit = edit.transform_keys(&:to_s)
            target = edit['path'] || path
            if target.to_s.strip.empty?
              raise ToolError,
                    "Edit #{index + 1} has no path. Pass path, or a path in each edit."
            end

            Change.new("Edit #{index + 1}: ", target, *edit.values_at(*EDIT_KEYS))
          end
        end

        def apply(changes)
          changes.each_with_object({}) do |change, files|
            path = labelled(change) { path_for(change.path) }
            files[path] ||= labelled(change) { [contents(path), 0] }
            content, count = labelled(change) { replace(files[path].first, path, change) }
            files[path] = [content, files[path].last + count]
          end
        end

        # Returns the error once a write fails after others landed, instead
        # of raising, so a store's transaction keeps what the answer reports.
        def write_all(files, write)
          changed = []
          files.each do |path, (content, _count)|
            write.call(path, content)
            changed << path
          end
          nil
        rescue FileStoreFullError, SystemCallError => e
          raise if changed.empty?

          reason = e.is_a?(SystemCallError) ? SystemCallError.new(e.errno).message : e.message
          { error: "#{reason} These files already changed: #{changed.join(', ')}." }
        end

        def labelled(change)
          yield
        rescue ToolError => e
          raise ToolError, "#{change.label}#{e.message}"
        end

        def contents(path)
          file = store[path] || raise(ToolError, "There is no file at #{path}. #{missing_hint(path)}")
          fresh!(file)
          text_of(file)
        end

        def replace(content, path, change)
          raise ToolError, 'Pass new_text, or an empty string to delete old_text.' if change.new_text.nil?

          old_text, new_text = [change.old_text, change.new_text].map { |text| with_endings_of(content, text.to_s) }
          found = change.whole_lines ? lines_pattern(content, old_text, change.end_of_file) : old_text
          count = old_text.empty? ? 0 : content.scan(found).size
          raise ToolError, "old_text does not appear in #{path}." if count.zero?
          if count > 1 && !change.replace_all
            raise ToolError, "old_text appears #{count} times in #{path}. Add the text around it to make " \
                             'it unique, or set replace_all.'
          end

          [substitute(content, found, new_text, change), count]
        end

        def substitute(content, found, new_text, change)
          content.public_send(change.replace_all ? :gsub : :sub, found) do
            change.whole_lines ? lines_with_ending(new_text, Regexp.last_match(:ending)) : new_text
          end
        end

        # Patches count the empty string after a file's last newline as a
        # blank line. A real one wins, so that end only matches without it,
        # and never for an edit that names the end of the file itself.
        def lines_pattern(content, text, end_of_file)
          lines = Regexp.escape(text.sub(LINE_ENDING, ''))
          if text.match?(/(?:\A|\n)\r?\n\z/)
            blank = /^#{lines}(?<ending>\r?\n#{'\z' if end_of_file})/
            return blank if end_of_file || content.match?(blank)
          end

          /^#{lines}(?<ending>#{end_of_file ? '(?:\r?\n)?\z' : '\r?\n|\z'})/
        end

        def lines_with_ending(text, ending)
          text.empty? ? '' : text.sub(LINE_ENDING, '') + ending
        end

        def with_endings_of(content, text)
          crlf = content.include?("\r\n") && !content.match?(/(?<!\r)\n/)
          crlf ? text.gsub(/\r?\n/, "\r\n") : text
        end

        def report(files)
          count = files.values.sum(&:last)
          replaced = "Replaced #{count} #{count == 1 ? 'occurrence' : 'occurrences'}"
          return "#{replaced} in #{files.keys.first}." if files.one?

          "#{replaced} in #{files.size} files: #{files.keys.join(', ')}."
        end

        def text_of(file)
          content = store.read(file.path).dup.force_encoding(Encoding::UTF_8)
          return content if content.valid_encoding? && !content.include?("\0")

          raise ToolError, "#{file.path} is not a text file, so edit_file cannot change it."
        end
      end
    end
  end
end
