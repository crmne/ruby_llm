# frozen_string_literal: true

require 'active_support/concern'

module RubyLLM
  module ActiveRecord
    # Shows a chat's messages live with Turbo when
    # Configuration#broadcast_messages, or the model's +broadcasts:+
    # option, is on. An empty assistant reply is
    # appended when it is created, so its chunks have a place to land, and
    # each chunk is appended as a numbered span that the chat UI's Stimulus
    # controller puts back in order. A saved message replaces itself, a
    # destroyed one is removed, and every change refreshes the chat page.
    # A compaction message (Message#compaction?) is never appended or
    # replaced, since people don't see it.
    # A refresh carries no request id, so it reaches the page whose request
    # made the change too, and Turbo never skips a burst of refreshes as
    # that page's own. Broadcasts go to the chat record's stream:
    #
    #   <%= turbo_stream_from @chat %>
    #
    module MessageBroadcasting
      extend ActiveSupport::Concern

      # Returns whether Turbo broadcasting can run: turbo-rails and Action
      # Cable are loaded.
      def self.available?
        defined?(::Turbo::Broadcastable) && defined?(::ActionCable) ? true : false
      end

      included do
        after_create_commit -> { broadcast_append_to chat_association }, if: :streaming_placeholder?
        after_update_commit -> { broadcast_replace_to chat_association }, if: :shown?
        after_destroy_commit -> { broadcast_remove_to chat_association }, if: :shown?
        after_commit -> { ::Turbo.with_request_id(nil) { broadcast_refresh_to chat_association } }, if: :broadcasting?
      end

      class_methods do
        # Returns whether this model's messages broadcast: its
        # +broadcasts:+ option when given, Configuration#broadcast_messages
        # otherwise.
        def broadcasting?
          ruby_llm_broadcasts.nil? ? RubyLLM.config.broadcast_messages == true : ruby_llm_broadcasts
        end
      end

      # Returns whether this message broadcasts. See ::broadcasting?.
      def broadcasting?
        self.class.broadcasting?
      end

      # Appends the content of +chunk+, a RubyLLM::Chunk streamed into this
      # message, to the message's <tt><dom_id>_stream</tt> element as
      # <tt><span data-seq="index"></tt>, escaped. Each span names the
      # index of the span before it in <tt>data-after</tt>, so the page can
      # order them. A chunk can reach the page before the message does, and
      # Turbo drops an append with no target, so a page of your own must hold
      # it, as the chat UI's Stimulus controller does. Returns +nil+ for a
      # chunk without content. Raises
      # RubyLLM::ConfigurationError when the message does not broadcast.
      #
      #   chat.ask("Tell me a story") { |chunk| chunk.message.broadcast_chunk(chunk) }
      #
      def broadcast_chunk(chunk)
        raise RubyLLM::ConfigurationError, ChunkMethods::BROADCASTING_OFF unless broadcasting?
        return if chunk.content.to_s.empty?

        after = @last_broadcast_chunk_index
        @last_broadcast_chunk_index = chunk.index
        broadcast_append_to chat_association,
                            target: "#{ActionView::RecordIdentifier.dom_id(self)}_stream",
                            content: chunk_span(chunk, after)
      end

      private

      def streaming_placeholder?
        shown? && role.to_s == 'assistant' && content.blank?
      end

      def shown?
        broadcasting? && !compaction?
      end

      def chunk_span(chunk, after)
        after_attribute = %( data-after="#{after}") if after
        %(<span data-seq="#{chunk.index}"#{after_attribute}>#{ERB::Util.html_escape(chunk.content)}</span>)
      end
    end
  end
end
