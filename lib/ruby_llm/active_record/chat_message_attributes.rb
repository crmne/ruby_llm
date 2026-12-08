# frozen_string_literal: true

module RubyLLM
  module ActiveRecord
    # Builds the attributes a message record stores for a message, keeping
    # to the columns the application's messages table has.
    module ChatMessageAttributes # :nodoc:
      private

      def message_attributes(message)
        attrs = { role: message.role, content: message_content(message) }
        assign_supported_attribute(attrs, :thinking_text, message.thinking&.text)
        assign_supported_attribute(attrs, :thinking_signature, message.thinking&.signature)
        assign_supported_attribute(attrs, :citations, message.citations.map(&:to_h).presence)
        assign_supported_attribute(attrs, :server_tool_calls, message.server_tool_calls.map(&:to_h).presence)
        assign_supported_attribute(attrs, :raw_content, message.raw_content)
        assign_supported_attribute(attrs, :raw_reasoning, message.raw_reasoning)
        assign_supported_attribute(attrs, :phase, message.phase)
        assign_supported_attribute(attrs, :continuation, message.continuation)
        assign_supported_attribute(attrs, :finish_reason, message.finish_reason)
        assign_supported_attribute(attrs, :cache_until_here, message.cache_until_here?)
        assign_supported_attribute(attrs, :cache_ttl, message.cache_ttl)
        assign_fallback_attributes(attrs, message) if message.stood_in?
        without_nul(attrs)
      end

      # Action Text reads a String as HTML, which a rich text editor sends
      # and a model does not.
      def message_content(message)
        content = message.content
        rich_text = messages_association.klass.reflect_on_association(:rich_text_content)
        return content if message.role == :user || !content.is_a?(String) || !rich_text

        ActionText::Content.new(ERB::Util.html_escape(without_nul(content)).gsub(/\r\n?|\n/, '<br>'))
      end

      def assign_fallback_attributes(attributes, message)
        assign_supported_attribute(attributes, :model_id, message.model_id)
        assign_supported_attribute(attributes, :provider, message.provider)
      end

      def assign_supported_attribute(attributes, name, value)
        attributes[name] = value if messages_association.klass.column_names.include?(name.to_s)
      end
    end
  end
end
