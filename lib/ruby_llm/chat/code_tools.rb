# frozen_string_literal: true

module RubyLLM
  class Chat
    # The tools the model calls from the code it writes, chosen with
    # <tt>with_code_execution(tools:)</tt>. The protocol gets their names
    # with the request's tool preferences and declares them for the code,
    # or raises when its API runs no such code. The chat runs each call the
    # code makes as it runs any other.
    module CodeTools # :nodoc:
      def program_waiting? # :nodoc:
        @provider.program_waiting?(messages, model: @model, protocol: @protocol)
      end

      private

      def request_tool_prefs
        names = code_tool_names
        names.empty? ? @tool_prefs : @tool_prefs.merge(code: names)
      end

      def code_tool_names
        selection = @code_execution && @code_execution[:tools]
        return [] unless selection

        offered = request_tools
        names = selection == true ? approval_free_tool_names(offered) : selected_tool_names(selection)
        unknown = names - offered.keys
        raise ArgumentError, "The chat has no tools named #{unknown.join(', ')}" if unknown.any?

        names.map(&:to_s)
      end

      def approval_free_tool_names(offered)
        registered = tools
        built_in = [@code_execution_tool, @skill_loader, *@file_tools, tool_search_tool, wait_tool].compact
        offered.except(*built_in.map { |tool| tool.qualified_name.to_sym })
               .filter_map { |name, _| name if approval_free?(registered[name]) && !registered[name].background? }
      end

      # A tool that overrides requires_approval? may decide from a call's
      # arguments, so only a call can say it runs without approval.
      def approval_free?(tool)
        [Tool, MCP::Tool].include?(tool.method(:requires_approval?).owner) && !tool.requires_approval?
      end

      def selected_tool_names(selection)
        selection.map do |tool|
          if tool.respond_to?(:to_tool) then tool.to_tool.qualified_name.to_sym
          elsif tool.is_a?(Class) then tool_name_for_choice_class(tool)
          elsif tool.is_a?(Tool) then tool.qualified_name.to_sym
          else tool.to_s.to_sym
          end
        end
      end
    end
  end
end
