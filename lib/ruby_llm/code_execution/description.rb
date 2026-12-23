# frozen_string_literal: true

module RubyLLM
  class CodeExecution
    # Describes a +run_code+ tool to the model: its languages, files,
    # packages, and sandboxes.
    module Description # :nodoc:
      private

      def language_list
        labels = languages.map { |name| Language[name].label }
        labels.size > 1 ? "#{labels[0..-2].join(', ')} or #{labels.last}" : labels.first
      end

      def files_note
        store = @file_store.call
        if store&.local_root
          ["Code runs in the folder that holds this chat's files, the ones list_files shows, and reads them " \
           'there by their paths, files attached to the conversation included.',
           'What it writes, changes, or deletes there changes the chat\'s files at once, for read_file and later runs.']
        elsif store
          ['Each call gets a new run directory. Files attached to the conversation are in ./attachments (read-only), ' \
           'at the paths list_files shows.',
           'To change one of this chat\'s files, or use one that is not in ./attachments, name it in files and it is ' \
           'copied in at the same path; a folder copies everything in it.',
           'Files the code writes or changes in the run directory are saved to the chat\'s files when it ends, where ' \
           'read_file and later runs find them. Deleting a file there does not delete it from the chat\'s files.']
        else
          ['Each call gets a new empty run directory, and nothing carries over between calls.',
           "Files attached to the conversation, and files earlier calls returned, are in ./#{Workspace::ATTACHMENTS} " \
           '(read-only). Write files to the run directory to return them to the user.']
        end
      end

      def mounts_note
        names = mounts.keys
        "These folders are available read-only: #{names.map { |name| "./#{name}" }.join(', ')}." if names.any?
      end

      def packages_note
        notes = []
        gems = @packages.gem_names
        python = @packages.python_names
        npm = @packages.npm_names
        notes << "Ruby #{RUBY_VERSION} has these gems: #{gems.join(', ')}." if gems.any?
        notes << "Python has these packages: #{python.join(', ')}." if python.any?
        notes << "JavaScript has these npm packages: #{npm.join(', ')}." if npm.any?
        notes.join(' ') unless notes.empty?
      end

      def directory_note(runner)
        directory = setting(runner, :directory)
        return unless directory

        "Code starts in #{File.expand_path(directory)}, not in the run directory: read the conversation's files " \
          "and write files to return under $#{RUN_DIR}."
      end

      def escalations_note
        return if escalations.empty?

        sandboxes = escalation_sandboxes.map do |name, sandbox|
          runner = resolve(sandbox)
          "#{name}: #{[directory_note(runner), describe_sandbox(runner, directory: false)].compact.join(' ')}"
        end
        'When the code needs more than this sandbox allows, set sandbox to one of these and explain why in reason. ' \
          'The user approves each such call, and the next call runs in the default sandbox again. ' \
          "#{sandboxes.join(' ')}"
      end

      def describe_sandbox(sandbox, directory: true)
        runner = sandbox.respond_to?(:run) ? sandbox : resolve(sandbox)
        [(directory_sentence(runner) if directory), paths_sentence('Can read', setting(runner, :readable)),
         paths_sentence('Can change', setting(runner, :writable)), network_sentence(setting(runner, :network)),
         limits_sentence(setting(runner, :limits)), "Stops after #{timeout_for(runner)} seconds."].compact.join(' ')
      end

      def directory_sentence(runner)
        directory = setting(runner, :directory)
        "Starts in #{File.expand_path(directory)}." if directory
      end

      def paths_sentence(label, paths)
        paths = Array(paths).map { |path| File.expand_path(path) }
        "#{label} #{paths.join(', ')}." if paths.any?
      end

      def limits_sentence(limits)
        limits = limits.to_h
        seconds = limits[:cpu_time].to_f.ceil if limits[:cpu_time]
        parts = [("#{seconds} #{seconds == 1 ? 'second' : 'seconds'} of CPU time" if seconds),
                 ("#{(limits[:memory].to_i / (1024.0**2)).ceil} MB of memory" if limits[:memory]),
                 ("#{limits[:processes]} processes at once" if limits[:processes])].compact
        "Each process may use #{parts.join(' and ')}." if parts.any?
      end

      def network_sentence(network)
        case network
        when true then 'Can reach the network.'
        when Hash then "Can reach only #{Array(network[:allow]).join(', ')}."
        else 'No network access.'
        end
      end
    end
  end
end
