# frozen_string_literal: true

module RubyLLM
  module Providers
    class MiniMax
      # MiniMax's Responses route, used for web search because only this
      # endpoint returns citations. It holds no state: store is always false.
      # https://platform.minimax.io/docs/api-reference/responses-create
      class Responses < Protocols::Responses
        SERVER_TOOL_ALIASES = {
          web_search: { tool: { type: 'web_search' } }
        }.freeze

        # MiniMax reports a search's pages only through its citations.
        def self.parse_web_sources(message)
          message.citations.filter_map do |citation|
            WebSource.new(url: citation.url, title: citation.title) if citation.url
          end
        end

        MESSAGES_SEARCH_BLOCKS = %w[server_tool_use web_search_tool_result].freeze
        private_constant :MESSAGES_SEARCH_BLOCKS

        def supported_attachment?(attachment)
          return super unless attachment.video?

          !attachment.provider_file? || attachment.source.provider == 'minimax'
        end

        def completion_url
          "#{@provider.media_base}/v1/responses"
        end

        def server_tool_aliases
          SERVER_TOOL_ALIASES
        end

        private

        def render_assistant_items(message)
          message = message.without_native_content if messages_search?(message.raw_content)
          super
        end

        def messages_search?(content)
          Array(content).any? do |block|
            block.is_a?(Hash) && MESSAGES_SEARCH_BLOCKS.include?(block['type'])
          end
        end

        def render_attachment(attachment)
          return super unless attachment.video? && supported_attachment?(attachment)

          url = attachment.provider_file? ? "mm_file://#{attachment.provider_file_id}" : attachment.url_or_data_uri
          { type: 'input_video', video_url: url }
        end

        def provider_file_references?
          false
        end

        # MiniMax sends url_citation annotations with both offsets at 0, so
        # they say nothing about the span they support. Its content field is
        # the quoted snippet.
        def parse_annotations(annotations, _content)
          Array(annotations).filter_map do |annotation|
            next unless annotation['type'] == 'url_citation'

            Citation.new(url: annotation['url'], title: annotation['title'], cited_text: annotation['content'])
          end
        end

        def offset_citations(citations, *)
          citations
        end
      end
    end
  end
end
