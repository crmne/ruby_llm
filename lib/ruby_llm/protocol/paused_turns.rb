# frozen_string_literal: true

module RubyLLM
  class Protocol
    # A provider can end a response before the model's turn is over, with
    # finish reason +:pause_turn+, and expects the conversation back with
    # that response appended to continue it. The responses are merged into
    # the single Message the caller sees.
    module PausedTurns # :nodoc:
      # How many times a paused turn is automatically continued before
      # RubyLLM returns what it has.
      MAX_CONTINUATIONS = 8

      def complete(messages, ...)
        segments = []
        current_messages = messages

        MAX_CONTINUATIONS.times do
          @continuing_turn = segments.any?
          message = super(current_messages, ...)
          segments << message
          break unless message.finish_reason == :pause_turn

          current_messages = current_messages + [message] # rubocop:disable Style/SelfAssignment
        end

        merge_turn_segments(segments)
      end

      private

      def merge_turn_segments(segments)
        return segments.first if segments.one?

        final = segments.last
        Message.new(
          role: :assistant,
          content: segments.filter_map(&:content).join,
          citations: merge_citations(segments),
          server_tool_calls: segments.flat_map(&:server_tool_calls),
          content_filters: segments.flat_map(&:content_filters),
          raw_content: merge_raw_content(segments),
          thinking: merge_thinking(segments),
          tool_calls: merge_tool_calls(segments),
          tokens: Tokens.aggregate(segments.map(&:tokens)),
          finish_reason: final.finish_reason,
          model: final.model,
          raw: final.raw
        )
      end

      # A signature covers one segment's thinking, so joined text carries
      # none; replay sends each segment's own blocks from raw_content.
      def merge_thinking(segments)
        thoughts = segments.filter_map(&:thinking)
        return thoughts.first if thoughts.size <= 1

        texts = thoughts.filter_map(&:text)
        Thinking.build(text: (texts.join unless texts.empty?))
      end

      def merge_citations(segments)
        offset = 0
        segments.flat_map do |segment|
          citations = segment.citations.map { |citation| offset_citation(citation, offset) }
          offset += segment.content.to_s.length
          citations
        end
      end

      def offset_citation(citation, offset)
        return citation unless citation.start_index && citation.end_index

        Citation.new(citation.to_h.merge(start_index: citation.start_index + offset,
                                         end_index: citation.end_index + offset))
      end

      def merge_raw_content(segments)
        return unless segments.any?(&:raw_content)

        segments.flat_map { |segment| segment.raw_content || segment_raw_content(segment) }
      end

      def merge_tool_calls(segments)
        merged = segments.filter_map(&:tool_calls).reduce({}, :merge)
        merged.empty? ? nil : merged
      end
    end
  end
end
