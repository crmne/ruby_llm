# frozen_string_literal: true

module RubyLLM
  class Chat
    # Measures one model call for the chat.ruby_llm event, from when its
    # request goes out. A chunk counts only when it carries output: text,
    # thinking, tool calls, provider-run tool calls, or files.
    class Timing # :nodoc:
      def initialize
        start
      end

      def start
        @started = now
        @paused = 0.0
      end

      # Runs the block outside the measured time.
      def pause
        paused_at = now
        yield
      ensure
        @paused += now - paused_at
      end

      def chunk(chunk)
        @first_output ||= now - @paused if output?(chunk)
      end

      def finish
        @finish ||= now - @paused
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
          chunk.tool_call? || chunk.server_tool_calls.any? || chunk.attachments.any?
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
