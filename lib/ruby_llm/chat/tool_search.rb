# frozen_string_literal: true

module RubyLLM
  class Chat
    # Deferred tool registration and the tool set rendered for the request.
    # A provider with tool search of its own gets every tool, the deferred
    # ones marked. Any other gets the tools that are not deferred, a
    # +tool_search+ tool, and the deferred tools the conversation has loaded
    # with it or called, in the order it first did, so every request repeats
    # the one before it and adds to its end.
    module ToolSearch # :nodoc:
      private

      def tool_deferred?(tool, defer)
        deferred = defer.nil? ? tool.deferred? : defer

        # Unlike function tools, computer tools do not consistently support
        # deferred loading across providers.
        raise ArgumentError, 'The computer tool cannot be deferred' if deferred && tool.computer?

        deferred
      end

      def deferred_tool_names
        names = @tool_deferrals.filter_map { |name, deferred| name if deferred }
        mcp.each do |server|
          explicit = @mcp_deferrals[server.name.to_sym]
          MCP::Outages.tools(server).each do |tool|
            names << tool.name.to_sym if explicit.nil? ? server.defers?(tool) : explicit
          end
        end
        names
      end

      def request_tools
        deferred = deferred_tool_names
        return without_program_tools(searched_request_tools(deferred)) if searching_tools_here?(deferred)

        without_program_tools(tools).to_h do |name, tool|
          [name, deferred.include?(name) ? Tool::Deferred.new(tool) : tool]
        end
      end

      def searched_request_tools(deferred)
        all = tools
        loaded = loaded_tool_names(deferred).select { |name| all.key?(name) }
        all.except(*deferred).merge(all.slice(*loaded))
      end

      def tool_search_tool
        local_tool_search if searching_tools_here?(deferred_tool_names)
      end

      # A fallback's calls run once the chat is back on its own provider,
      # which may search natively.
      def offered_tool_search(call)
        local_tool_search if call.qualified_name == Tools::Search.tool_name && deferred_tool_names.any?
      end

      def local_tool_search
        @local_tool_search ||= Tools::Search.new(-> { deferred_tools })
      end

      def searching_tools_here?(deferred)
        deferred.any? && !@provider.tool_search?(@model, protocol: @protocol)
      end

      def loaded_tool_names(deferred)
        results = messages.select(&:tool_result?).to_h { |message| [message.tool_call_id, message.content] }
        calls = messages.select(&:tool_call?).flat_map { |message| message.tool_calls.to_a }
        calls.flat_map { |tool_call| names_loaded_by(tool_call, results) }.uniq & deferred
      end

      def names_loaded_by(tool_call, results)
        return [tool_call.qualified_name.to_sym] unless tool_call.qualified_name == Tools::Search.tool_name

        Tools::Search.loaded_names(results[tool_call.id]).map(&:to_sym)
      end
    end
  end
end
