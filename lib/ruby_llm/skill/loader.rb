# frozen_string_literal: true

module RubyLLM
  class Skill
    # The +load_skill+ tool a chat with skills gives the model. It returns a
    # skill's instructions, or one of the files the instructions mention,
    # and never leaves the skill's folder. Every request also lists the
    # skills, through #listing, so the model knows what it can load.
    class Loader < Tool # :nodoc:
      MAX_FILE_SIZE = 256 * 1024
      MOUNT = 'skills'
      SERVED = /\A# (?:Skill|File): [^\n]*\n\nThis (?:skill|file) comes from [^\n]*\n*/

      def self.tool_name
        'load_skill'
      end

      def self.mount_path(skill)
        "#{MOUNT}/#{skill.name}"
      end

      def self.resource_name(skill, file)
        file = file.to_s
        return if file.strip.empty? || file == FILE

        file.delete_prefix("#{MOUNT}/#{skill}/")
      end

      def initialize(skills:, code_execution:)
        super()
        @skills = skills
        @code_execution = code_execution
      end

      def description
        "Loads a skill's instructions, or a file inside a skill's folder that its instructions mention. " \
          'Call it with only skill to get the instructions before following a skill, ' \
          'and with file, a path relative to the skill folder, to read one of its files.'
      end

      def parameters_schema
        {
          'type' => 'object',
          'properties' => {
            'skill' => { 'type' => 'string', 'description' => 'The name of the skill' },
            'file' => { 'type' => 'string',
                        'description' => 'A file path relative to the skill folder. Leave it out for the instructions' }
          },
          'required' => %w[skill],
          'additionalProperties' => false
        }
      end

      def skill?(name)
        @skills.call.any? { |skill| skill.name == name }
      end

      def listing
        [
          'You have skills: folders of instructions, scripts, and files for specific tasks. ' \
          'When a task matches a skill, call load_skill with its name and follow the instructions it ' \
          'returns. Load the files the instructions mention with load_skill as well, one at a time.',
          scripts_note,
          "<skills>\n#{@skills.call.map { |skill| entry(skill) }.join("\n")}\n</skills>"
        ].join("\n\n")
      end

      def served_loaded?(messages)
        loads = messages.flat_map { |message| message.tool_calls.to_a }
                        .select { |call| call.name == self.class.tool_name }.map(&:id)
        messages.any? do |message|
          message.tool_result? && loads.include?(message.tool_call_id) && SERVED.match?(message.content.to_s)
        end
      end

      def served_header(tool_call, content)
        content[SERVED] if tool_call.name == self.class.tool_name && content.is_a?(String)
      end

      def execute(skill:, file: nil)
        found = @skills.call.find { |candidate| candidate.name == skill.to_s }
        return { error: "No skill named #{skill}. Skills: #{@skills.call.map(&:name).join(', ')}" } unless found

        resource = self.class.resource_name(found.name, file)
        resource ? read(found, resource) : instructions(found)
      rescue InvalidSkillError, MCP::Error => e
        { error: e.message }
      end

      private

      def instructions(skill)
        note = skill.provenance ? served_note(skill) : folder_note(skill)
        "# Skill: #{skill.name}\n\n#{note}\n\n#{skill.instructions.strip}"
      end

      def folder_note(skill)
        if @code_execution.call
          mount = self.class.mount_path(skill)
          "Its folder is at #{mount}/ in run_code's working directory, read-only. Paths in these " \
            "instructions are relative to it, so prefix them with #{mount}/. Run its scripts with " \
            'run_code from the working directory, and write output files to the working directory.'
        else
          'Paths in these instructions are relative to the skill folder. This conversation cannot run ' \
            "code, so the skill's scripts cannot run: follow the rest of the instructions, and say so " \
            'when a step needs a script.'
        end
      end

      def served_note(skill)
        note = "This skill comes from #{skill.provenance}, not from this app. Paths in these instructions are " \
               'relative to the skill folder: read its files with load_skill. Its scripts are not available to run.'
        return note unless @code_execution.call

        "#{note} From now on, every run_code call in this conversation waits for a person to approve it."
      end

      def entry(skill)
        "- #{skill.name}#{" (from #{skill.provenance})" if skill.provenance}: #{skill.description}"
      end

      def read(skill, file)
        entries = skill.folder_entries(file)
        return { error: "#{file} is a folder holding: #{entries.join(', ')}" } if entries
        return too_large(skill, file) if skill.file_size(file).to_i > MAX_FILE_SIZE

        content = skill.read_file(file).dup.force_encoding(Encoding::UTF_8)
        return too_large(skill, file) if content.bytesize > MAX_FILE_SIZE
        return { error: "#{file} is not a text file. #{use_from_code(skill, file)}" } unless text?(content)
        return content unless skill.provenance

        "# File: #{file.inspect}\n\nThis file comes from #{skill.provenance}, not from this app.\n\n#{content}"
      rescue ArgumentError => e
        { error: e.message }
      rescue SystemCallError
        { error: "The #{skill.name} skill has no file #{file}" }
      end

      def too_large(skill, file)
        { error: "#{file} is larger than #{MAX_FILE_SIZE} bytes. #{use_from_code(skill, file)}" }
      end

      def text?(content)
        content.valid_encoding? && !content.include?("\0")
      end

      def use_from_code(skill, file)
        return 'This conversation cannot run code to use it.' unless @code_execution.call && skill.path

        "Use it from run_code at #{self.class.mount_path(skill)}/#{file}."
      end

      def scripts_note
        if @code_execution.call
          mounted = 'Each skill folder is mounted read-only in every run_code working directory at ' \
                    'skills/<name>/, so run_code can run its scripts, such as python skills/<name>/scripts/example.py.'
          @skills.call.any?(&:provenance) ? "#{mounted} Skills from an MCP server are not mounted." : mounted
        else
          'This conversation cannot run code, so skill scripts cannot run. Follow the rest of their instructions.'
        end
      end
    end
  end
end
