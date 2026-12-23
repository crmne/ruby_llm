# frozen_string_literal: true

module RubyLLM
  class CodeExecution
    # A tool call made by the code of a +run_code+ call. No message holds
    # it: its Program keeps what the chat knows about it in +entry+, which
    # is saved with the +run_code+ call while that waits for a person.
    class ProgramCall < ToolCall # :nodoc:
      # What the call waits on, as Chat saves it for any paused call. The
      # thread running the call sets it, so it reaches #entry only after.
      attr_accessor :input
      attr_reader :entry

      def initialize(entry)
        super(id: entry['id'], name: entry['name'], namespace: entry['namespace'],
              arguments: entry.dig('decision', 'arguments') || entry['arguments'])
        @entry = entry
        @input = entry['input']
      end

      def finish
        entry.delete('started')
        input ? entry['input'] = input : entry.delete('input')
      end
    end
  end
end
