# frozen_string_literal: true

module RubyLLM
  module ActiveRecord
    # Keeps approval decisions on tool call records, read outside the query
    # cache, so every process decides tool calls the same way. A call
    # approved with <tt>remember: true</tt> is recorded as +remembered+,
    # and later calls to the same tool in the chat run without asking.
    # A call saved while it requires approval is recorded as +pending+, so
    # pending approvals are read from the rows without building the chat's
    # tools.
    module ChatApprovals # :nodoc:
      def persisted_tool_call_approval(tool_call) # :nodoc:
        record = RubyLLM::ActiveRecord::ToolCall.uncached { find_tool_call(tool_call.id) }
        return unless record&.has_attribute?(:approval)

        case record.approval
        when 'approved', 'remembered' then true
        when 'denied' then false
        end
      end

      def persisted_denied_tool_call_ids(tool_call_ids) # :nodoc:
        return [] unless row_supports_approval?

        RubyLLM::ActiveRecord::ToolCall.uncached do
          chat_tool_calls.where(tool_call_id: tool_call_ids, approval: 'denied').pluck(:tool_call_id)
        end
      end

      def persisted_remembered_tool?(call) # :nodoc:
        return false unless persisted? && row_supports_approval?

        RubyLLM::ActiveRecord::ToolCall.uncached do
          identity = tool_identity.to_h { |column| [column, call.public_send(column)] }
          chat_tool_calls.where(**identity, approval: 'remembered').exists?
        end
      end

      private

      def remembered_tool_identities
        RubyLLM::ActiveRecord::ToolCall.uncached do
          chat_tool_calls.where(approval: 'remembered').distinct.pluck(*tool_identity).to_set { |id| Array(id) }
        end
      end

      def persisted_pending_approval?(record, remembered)
        return false unless record.approval == 'pending'
        return true if persisted_computer_approval?(record)

        !remembered.include?(tool_identity.map { |column| record[column] })
      end

      def tool_identity
        RubyLLM::ActiveRecord::ToolCall.column_names.include?('namespace') ? %i[namespace name] : %i[name]
      end

      def chat_tool_calls
        RubyLLM::ActiveRecord::ToolCall.where(
          message_type: messages_association.klass.polymorphic_name,
          message_id: messages_association.select(:id)
        )
      end

      def record_tool_call_decision(tool_call, decision, **changes)
        record = tool_call_record(tool_call)
        if decision == 'remembered' && record.result_id.nil?
          call = record.to_llm
          RubyLLM::Chat::ToolCallState.remembered_identity(call, computer: computer_approval?(record, call))
        end
        decide_persisted_tool_call(record, decision, **changes)
      end

      def computer_approval?(record, call)
        persisted_computer_approval?(record) || @chat&.computer_call?(call)
      end

      def persisted_computer_approval?(record)
        record[:mcp_result]&.[]('computer') || record.computer_arguments?
      end

      def tool_call_record(tool_call)
        id = tool_call.respond_to?(:tool_call_id) ? tool_call.tool_call_id : tool_call
        id = id.id if id.respond_to?(:id) && !id.is_a?(String)
        record = RubyLLM::ActiveRecord::ToolCall.uncached { find_tool_call(id) }
        raise ArgumentError, "Unknown tool call: #{id.inspect}" unless record

        record
      end
    end
  end
end
