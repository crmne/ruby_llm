# frozen_string_literal: true

module RubyLLM
  module Protocols
    module OpenRouter
      # OpenRouter Files API.
      class Files < Protocols::Files
        private

        def render_list_params(cursor)
          { limit: 1000, cursor: }.compact
        end

        def parse_file_list(data, _cursor)
          [Array(data['data']).map { |file| parse_file_response(file) }, page_cursor(data['cursor'])]
        end

        def parse_file_response(data)
          uploaded_file(
            data,
            id: data['id'],
            filename: data['filename'],
            byte_size: data['size_bytes'],
            created_at: timestamp(data['created_at']),
            mime_type: data['mime_type'],
            downloadable: data['downloadable']
          )
        end
      end
    end
  end
end
