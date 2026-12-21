# frozen_string_literal: true

require 'active_support/concern'
require 'ruby_llm/active_record/attachment_helpers'
require 'ruby_llm/active_record/payload_helpers'

module RubyLLM
  module ActiveRecord
    # Maps an application-owned message record onto RubyLLM's public Message
    # API while keeping accounting and tool-call rows private to the gem.
    module MessageMethods
      extend ActiveSupport::Concern
      include PayloadHelpers
      include AttachmentHelpers

      def chat_association # :nodoc:
        send(chat_association_name)
      end

      # Returns an assistant RubyLLM::Chunk with +content+ at position
      # +index+ that streams into this message, as the chunks a persisted
      # chat yields do, so it answers +message+ and +broadcast+. Use it to
      # stand in for a streamed reply in tests:
      #
      #   chunk = message.chunk("Hello", index: 0)
      #   chunk.broadcast
      #
      def chunk(content, index:)
        ChunkMethods.attach(RubyLLM::Chunk.new(role: :assistant, content:, index:), self)
      end

      # Converts this record to a RubyLLM::Message. The message carries the
      # recorded cost, so RubyLLM::Message#to_h exports it.
      def to_llm
        entries = ruby_llm_usage_entries
        succeeded = entries.reverse.find(&:succeeded?)
        RubyLLM::Message.new(
          role: role.to_sym,
          content: extract_content,
          attachments: extract_attachments,
          thinking: thinking,
          citations: citations,
          server_tool_calls: server_tool_calls,
          raw_content: optional_column(:raw_content),
          raw_reasoning: optional_column(:raw_reasoning),
          phase: optional_column(:phase),
          continuation: optional_column(:continuation),
          usage_entries: entries,
          cost: (cost if entries.any?),
          tool_calls: tool_calls,
          tool_call_id: answered_call&.tool_call_id,
          provider_call_id: answered_call&.provider_call_id,
          mcp_result: mcp_result,
          finish_reason: optional_column(:finish_reason),
          model: succeeded&.model || stand_in_column(:model_id),
          provider: (stand_in_column(:provider) unless succeeded),
          cache_until_here: cache_until_here?,
          cache_ttl: cache_ttl
        )
      end

      # The fallback a reply with no successful attempt, such as a cancelled
      # one, came from. On other roles these columns are the application's.
      def stand_in_column(name)
        optional_column(name) if role.to_s == 'assistant'
      end
      private :stand_in_column

      def ruby_llm_usage_entries # :nodoc:
        ruby_llm_usage_records.map(&:to_entry)
      end

      def ruby_llm_usage_records # :nodoc:
        preloaded_records(:ruby_llm_usages) || ruby_llm_usages.to_a
      end

      # Returns the model ID from the last successful attempt, or +nil+.
      def model
        to_llm.model
      end

      # Returns the model ID from the last successful attempt, as #model
      # does, or a +model_id+ column the application keeps, or +nil+.
      def model_id
        to_llm.model_id || optional_column(:model_id)
      end

      # Returns the slug of the provider that produced the message, from its
      # last successful attempt, or a +provider+ column the application keeps,
      # or +nil+. RubyLLM writes +model_id+ and +provider+ columns, when the
      # table has them, on replies a fallback model wrote.
      def provider
        to_llm.provider || optional_column(:provider)
      end

      # Returns the model from the registry, or +nil+ if it is unknown.
      def model_info
        to_llm.model_info
      end

      # Marks the message as a prompt cache boundary and returns it. Pass
      # +ttl:+ to give the boundary its own cache lifetime, as
      # RubyLLM::Message#cache_until_here describes. The chat that returned
      # the message sends the boundary with its next request.
      def cache_until_here(ttl: nil)
        attributes = { cache_until_here: true }
        attributes[:cache_ttl] = ttl if ttl || has_attribute?(:cache_ttl)
        update!(attributes)
        association(chat_association_name).target&.refresh_messages
        self
      end

      # Returns +true+ if the message is a prompt cache boundary.
      def cache_until_here?
        optional_column(:cache_until_here) || false
      end

      # Serialization reads each column through its method, and
      # #cache_until_here marks a boundary instead of reading one.
      def read_attribute_for_serialization(name) # :nodoc:
        name.to_s == 'cache_until_here' ? cache_until_here? : super
      end

      # Returns the cache lifetime given to the message's boundary, or +nil+
      # when the chat's caching policy applies.
      def cache_ttl
        optional_column(:cache_ttl) if cache_until_here?
      end

      # Returns the reasoning the model returned as a RubyLLM::Thinking, or +nil+.
      def thinking
        RubyLLM::Thinking.build(
          text: optional_column(:thinking_text),
          signature: optional_column(:thinking_signature)
        )
      end

      # Returns the citations as an array of RubyLLM::Citation.
      def citations
        Array(optional_column(:citations)).map { |citation| RubyLLM::Citation.from_h(citation) }
      end

      # Returns the provider-executed tool steps as an array of RubyLLM::ServerToolCall.
      def server_tool_calls
        Array(optional_column(:server_tool_calls)).map { |call| RubyLLM::ServerToolCall.from_h(call) }
      end

      # Returns the pages a hosted web search returned, as an array of
      # RubyLLM::WebSource. See RubyLLM::Message#web_sources.
      def web_sources
        to_llm.web_sources
      end

      # Returns the token usage across every attempt that produced the message.
      def tokens
        RubyLLM::Tokens.aggregate(ruby_llm_usages.map(&:tokens))
      end

      # Returns the cost across every attempt that produced the message, as a RubyLLM::Cost.
      def cost
        records = ruby_llm_usage_records
        RubyLLM::Cost.aggregate(records.map(&:cost), complete: records.all?(&:cost_available?))
      end

      # Returns the tool calls, as RubyLLM::Message#tool_calls does: an
      # Enumerable of RubyLLM::ToolCall objects, also readable by call ID.
      def tool_calls
        records = preloaded_records(:ruby_llm_tool_calls) || ruby_llm_tool_calls
        RubyLLM::ToolCall::Collection.new(records.to_h { |record| [record.tool_call_id, record.to_llm] })
      end

      # Returns the tool call this message answers, or +nil+.
      def parent_tool_call
        answered_call&.to_llm
      end

      # Returns the RubyLLM::MCP::Result kept for an MCP tool with a UI, as
      # RubyLLM::Message#mcp_result does, or +nil+. It persists on the tool
      # call, so the UI renders again after a reload.
      def mcp_result
        record = ruby_llm_parent_tool_call
        data = record[:mcp_result] if record&.has_attribute?(:mcp_result)
        RubyLLM::MCP::Result.load(data) if data
      end

      # Returns the message records that answer this message's tool calls.
      def tool_results
        ruby_llm_tool_calls.filter_map(&:result)
      end

      # Returns +true+ if the message carries tool calls.
      def tool_call?
        ruby_llm_tool_calls.any?
      end

      # Returns +true+ if the message answers a tool call.
      def tool_result?
        answered_call.present?
      end

      # Returns the partial path for the message by role, such as +messages/assistant+
      # or +messages/tool_calls+.
      def to_partial_path
        partial_prefix = self.class.name.underscore.pluralize
        role_partial = if tool_call?
                         'tool_calls'
                       elsif role.to_s == 'tool'
                         'tool'
                       else
                         role.to_s.presence || 'assistant'
                       end
        "#{partial_prefix}/#{role_partial}"
      end

      # Returns the error text of a failed tool result, or +nil+.
      def tool_error_message
        payload_error_message(extract_content)
      end

      # Returns whether a tool ended the turn with this result. See
      # RubyLLM::Message#halted?.
      def halted?
        to_llm.halted?
      end

      # Returns whether this is the first result of a background tool call.
      # See RubyLLM::Message#background?.
      def background?
        finish_reason == :background
      end

      # Returns whether this message holds a compacted conversation, which
      # people usually don't see. See RubyLLM::Message#compaction?.
      def compaction?
        RubyLLM::Message.compaction?(optional_column(:raw_content))
      end

      # Returns the path of the file holding the whole of a tool result too
      # long to send whole, or +nil+. See RubyLLM::Message#spilled_path.
      def spilled_path
        to_llm.spilled_path
      end

      # Returns whether this is the part of a streamed reply the chat kept
      # when it was cancelled. See RubyLLM::Message#cancelled?.
      def cancelled?
        to_llm.cancelled?
      end

      # Returns why the model stopped, as the Symbol RubyLLM::Message#finish_reason reports.
      def finish_reason
        optional_column(:finish_reason)&.to_sym
      end

      # Returns +true+ if the model finished normally without requesting tools.
      def stopped?
        to_llm.stopped?
      end

      # Returns +true+ if a token limit stopped the response.
      def max_tokens?
        to_llm.max_tokens?
      end
      alias truncated? max_tokens?

      # Returns +true+ if the model stopped to request tool calls.
      def tool_call_stop?
        to_llm.tool_call_stop?
      end

      # Returns +true+ if a provider safety filter stopped the response.
      def content_filtered?
        to_llm.content_filtered?
      end

      # Returns the content parsed as JSON, or +nil+ when the message has no
      # text. Reads only the final answer, as RubyLLM::Message#parsed does.
      def parsed
        to_llm.parsed
      end

      # Whether this record may convert to a placeholder, judged from the
      # columns #to_llm reads, without loading what the record carries. A
      # class with its own #to_llm may convert them otherwise, so its
      # records always may.
      def possible_placeholder? # :nodoc:
        return true unless method(:to_llm).owner == MessageMethods

        RubyLLM::Chat.placeholder_shape?(role.to_sym, optional_column(:finish_reason)&.to_sym)
      end

      private

      def optional_column(name)
        self[name] if has_attribute?(name)
      end

      def release_background_tool_call
        return unless RubyLLM::ActiveRecord::ToolCall.background_results?

        RubyLLM::ActiveRecord::ToolCall.where(background_result: self)
                                       .update_all(background_result_type: nil, background_result_id: nil)
      end

      def answered_call
        return ruby_llm_parent_tool_call if ruby_llm_parent_tool_call

        ruby_llm_background_tool_call if RubyLLM::ActiveRecord::ToolCall.background_results?
      end

      def extract_content
        plain_text_content(content)
      end

      def extract_attachments
        action_text_attachments = action_text_attachment_sources(content)
        return [] unless content_attachments?(action_text_attachments)

        collect_attachments(action_text_attachments)
      end
    end
  end
end
