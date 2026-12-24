# frozen_string_literal: true

require 'ruby_llm/active_record/payload_helpers'

module RubyLLM
  module ActiveRecord
    # A tool call a message requested, in RubyLLM's +ruby_llm_tool_calls+
    # table. An assistant message reaches its calls through
    # +ruby_llm_tool_calls+, oldest first, and a tool message reaches the
    # call it answers through +ruby_llm_parent_tool_call+.
    #
    #   message.ruby_llm_tool_calls.pluck(:name) # => ["weather", "search"]
    #   RubyLLM::ActiveRecord::ToolCall.where(name: "weather").count
    #
    # Each row belongs to +message+, the assistant message that requested
    # it, and to +result+, the tool message that answers it once there is
    # one. A call to a tool declared with RubyLLM::Tool.background also
    # belongs to +background_result+, its first result, which says it runs.
    # The associations are polymorphic. Its columns:
    #
    # [+tool_call_id+] The call's id, unique across the table.
    # [+name+] The tool's name.
    # [+namespace+] The namespace of a namespaced tool, or +nil+.
    # [+arguments+] The arguments the model passed, as a Hash. Empty when
    #               the model's text was not a JSON object.
    # [+approval+] <tt>"pending"</tt>, <tt>"approved"</tt>, <tt>"remembered"</tt>,
    #              or <tt>"denied"</tt>, or +nil+ when no approval was asked.
    # [+remote+] Whether the provider ran the tool instead of RubyLLM.
    #
    # RubyLLM writes these rows. Read and query them, and add scopes and
    # columns of your own, but do not create or update them.
    class ToolCall < Record
      self.table_name = 'ruby_llm_tool_calls'

      include PayloadHelpers

      belongs_to :message, polymorphic: true
      belongs_to :result, polymorphic: true, optional: true
      belongs_to :background_result, polymorphic: true, optional: true

      # Returns whether the table has the +background_result+ columns, which
      # RubyLLM::Tool.background needs on a persisted chat.
      def self.background_results? # :nodoc:
        column_names.include?('background_result_id')
      end

      validates :tool_call_id, :name, presence: true

      # Returns this row as a RubyLLM::ToolCall.
      def to_llm
        RubyLLM::ToolCall.new(
          id: tool_call_id,
          provider_call_id: self[:provider_call_id],
          name: name,
          namespace: self[:namespace],
          arguments: arguments,
          malformed_arguments: malformed_arguments,
          thought_signature: thought_signature,
          remote: self[:remote]
        )
      end

      # Returns the arguments the model passed, as a Hash, or an empty Hash
      # when the model's text was not a JSON object.
      def arguments
        value = self[:arguments]
        value.is_a?(Hash) ? value : {}
      end

      def malformed_arguments # :nodoc:
        value = self[:arguments]
        value if value.is_a?(String)
      end

      # PostgreSQL jsonb rejects U+0000. A program needs the original
      # arguments and results when it runs again, so keep its JSON as text.
      def mcp_state=(state) # :nodoc:
        self[:mcp_state] = state&.key?('program') && contains_nul?(state) ? state.to_json : state
      end

      def mcp_state # :nodoc:
        state = self[:mcp_state]
        state.is_a?(String) ? JSON.parse(state, max_nesting: false) : state
      end

      # Returns whether a process is running this tool call: it has no
      # result yet and its claim has not expired. The process running it
      # keeps renewing the claim, which expires within a minute of that
      # process dying.
      def running?
        (result_id.nil? && has_attribute?(:claimed_until) && claimed_until&.future?) || false
      end

      # Returns whether the call waits on a task or on questions it asked.
      def paused?
        has_attribute?(:mcp_state) && mcp_state.present?
      end

      def tool_error_message # :nodoc:
        payload_error_message(arguments)
      end

      private

      def contains_nul?(value)
        case value
        when String, Symbol then value.to_s.include?("\0")
        when Array then value.any? { |item| contains_nul?(item) }
        when Hash then value.any? { |key, item| contains_nul?(key) || contains_nul?(item) }
        end
      end
    end
  end
end
