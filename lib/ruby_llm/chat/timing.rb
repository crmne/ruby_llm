# frozen_string_literal: true

module RubyLLM
  class Chat
    # Measures one model call for the chat.ruby_llm event. A chunk counts
    # only when it carries output: text, thinking, tool calls, or files.
    class Timing # :nodoc:
      def initialize
        @started = now
      end

      def chunk(chunk)
        @first_output ||= now if output?(chunk)
      end

      def finish
        @finish ||= now
      end

      def record(event, tokens)
        elapsed = finish - @started
        event[:time_to_first_chunk] = @first_output - @started if @first_output
        output = tokens&.output
        event[:output_tokens_per_second] = output / elapsed if output&.positive? && elapsed.positive?
      end

      private

      def output?(chunk)
        !chunk.content.to_s.empty? || !chunk.thinking&.text.to_s.empty? ||
          chunk.tool_call? || chunk.attachments.any?
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
