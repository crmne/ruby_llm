# frozen_string_literal: true

module RubyLLM
  module Protocols
    # The OpenAI Responses API. Overrides the chat surface of Chat Completions;
    # embeddings, images, moderation, and transcription are inherited. Runs
    # stateless (store: false) and replays encrypted reasoning so multi-turn
    # tool calls work without server-side state.
    class Responses < ChatCompletions
      include Responses::Approvals
      include Responses::Chat
      include Responses::Computer
      include Responses::Media
      include Responses::RequestShapes
      include Responses::Streaming
      include Responses::Tools
      include Protocol::PausedTurns

      PROGRAMMATIC_TOOL = { type: 'programmatic_tool_calling' }.freeze

      SERVER_TOOL_ALIASES = {
        web_search: { tool: { type: 'web_search' } },
        file_search: { tool: { type: 'file_search' } },
        code_execution: { tool: { type: 'code_interpreter', container: { type: 'auto' } } },
        code_interpreter: { tool: { type: 'code_interpreter', container: { type: 'auto' } } },
        image_generation: { tool: { type: 'image_generation' } },
        mcp: lambda do |options|
          options = Support::Utils.deep_symbolize_keys(options)
          options[:server_url] = options.delete(:url) if options.key?(:url)
          options[:server_label] = options.delete(:name) if options.key?(:name)
          { tool: { type: 'mcp' }.merge(options) }
        end
      }.freeze

      # Returns the text of +message+ that holds its answer when its turn
      # marks other items as intermediate, or +nil+ when all of its content
      # is the answer. Reads only what the message keeps, so a restored
      # message answers the same.
      def self.parse_answer_text(message)
        Chat.parse_answer_text(message)
      end

      # Returns the pages the message's web searches returned, as WebSource objects.
      def self.parse_web_sources(message)
        Chat.parse_web_sources(message)
      end

      def server_tool_aliases
        SERVER_TOOL_ALIASES
      end

      def tool_search?
        true
      end

      # OpenAI writes the summary itself, so a chat with instructions or a
      # model of its own for the summary is summarized on RubyLLM's side.
      def server_compaction?(compaction)
        COMPACTION_PROVIDERS.include?(@provider.slug) && (compaction.keys - %i[at]).empty?
      end

      def skipped_tool_call_error(tool_call)
        Computer::SKIPPED_ACTION if computer_action?(tool_call)
      end

      # The screenshot that closes a computer_call's actions runs after a
      # failed action too: the call is answered only with a screenshot.
      # Another provider's screenshot call closes nothing here.
      def closes_tool_sequence?(tool_call, response)
        computer_screenshot_call?(tool_call) &&
          native_computer_call_ids(response).include?(tool_call.provider_call_id)
      end

      def web_search_sources? # :nodoc:
        false
      end

      def program_waiting?(messages)
        turn = messages.reverse.find { |message| message.role == :assistant }
        items = turn&.raw_content
        items.is_a?(Array) && items.any? { |item| program_call?(item) }
      end

      # Services on this wire format return encrypted reasoning from a
      # stateless request only when it asks for it.
      def encrypted_reasoning_on_request? # :nodoc:
        true
      end

      private

      def segment_raw_content(segment)
        render_assistant_items(segment)
      end

      def render_code_tools(payload, names)
        tools = Array(payload[:tools]).map { |tool| code_callable(tool, names) }
        tools << PROGRAMMATIC_TOOL.dup unless tools.any? { |tool| wire_value(tool, :type) == PROGRAMMATIC_TOOL[:type] }
        payload.merge(tools:)
      end

      def code_callable(tool, names, namespace = nil)
        nested = wire_value(tool, :tools)
        if nested.is_a?(Array)
          return tool.merge(tools: nested.map { |member| code_callable(member, names, wire_value(tool, :name)) })
        end

        name = [namespace, wire_value(tool, :name)].compact.join('_')
        return tool unless wire_value(tool, :type) == 'function' && names.include?(name)
        return tool if wire_value(tool, :allowed_callers)

        tool.merge(allowed_callers: ['programmatic'])
      end
    end
  end
end
