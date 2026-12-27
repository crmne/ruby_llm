# frozen_string_literal: true

module RubyLLM
  module Protocols
    # The Gemini Interactions API for conversations and hosted tools.
    class Interactions < Protocol
      include Interactions::Chat
      include Interactions::Content
      include Interactions::RequestShapes
      include Interactions::Tools
      include Interactions::Streaming
      include Interactions::Transcription
      include Interactions::Videos
      include Interactions::Compositions

      public :render

      SERVER_TOOL_ALIASES = {
        mcp: { tool: { type: 'mcp_server' } },
        web_search: { tool: { type: 'google_search' } },
        web_fetch: { tool: { type: 'url_context' } },
        code_execution: { tool: { type: 'code_execution' } },
        file_search: lambda do |options|
          store_options = RubyLLM::Tools::ProviderTools.store_ids(options, :file_search_store_names)
          { tool: { type: 'file_search' }.merge(store_options) }
        end,
        google_maps: { tool: { type: 'google_maps' } }
      }.freeze

      def server_tool_aliases
        SERVER_TOOL_ALIASES
      end

      # If this is a computer call, return a computer prepared for this call,
      # using ComputerUse as its handler.
      def self.computer_tool(computer, call) # :nodoc:
        return unless ComputerUse.call?(call)

        computer.for_call(call, handler: ComputerUse)
      end

      # Gemini refuses the signature of an earlier turn's thought once it
      # has gone stale. A request it refuses for that, before streaming
      # anything, runs once more without those signatures.
      def complete(messages, **, &block)
        streamed = false
        on_chunk = block && lambda do |chunk|
          streamed = true
          block.call(chunk)
        end
        super(messages, **, &on_chunk)
      rescue BadRequestError => e
        raise if streamed || @unsigned_thoughts || !e.provider_message.to_s.include?('Invalid thought signature')

        @unsigned_thoughts = true
        super
      end
    end
  end
end
