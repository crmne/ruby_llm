# frozen_string_literal: true

module RubyLLM
  class Chat
    # The tools the model calls from the code it writes, chosen with
    # <tt>with_code_execution(tools:)</tt>. The protocol gets their names
    # with the request's tool preferences and declares them for the code,
    # or raises when its API runs no such code. The chat runs each call the
    # code makes as it runs any other.
    module CodeTools # :nodoc:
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
        built_in = [@code_execution_tool, @skill_loader, *@file_tools, tool_search_tool].compact
        offered.except(*built_in.map { |tool| tool.qualified_name.to_sym })
               .filter_map { |name, tool| name unless tool.requires_approval? }
      end

      def selected_tool_names(selection)
        selection.map do |tool|
          next tool.to_s.to_sym unless tool.is_a?(Class) || tool.is_a?(Tool) || tool.respond_to?(:to_tool)

          tool = tool.to_tool if tool.respond_to?(:to_tool)
          tool = tool.new if tool.is_a?(Class)
          tool.qualified_name.to_sym
        end
      end
    end
  end
end
