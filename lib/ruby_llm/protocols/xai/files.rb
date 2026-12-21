# frozen_string_literal: true

module RubyLLM
  module Protocols
    module XAI
      # xAI Files API.
      class Files < Protocols::Files
        LIST_PAGE_SIZE = 100

        def rejected_options(operation)
          operation == :upload ? %i[uri] : super
        end

        private

        def render_list_params(cursor)
          { limit: LIST_PAGE_SIZE, pagination_token: cursor }.compact
        end

        # xAI may return a token with the last page, which ends short.
        def parse_file_list(data, _cursor)
          files = Array(data['data']).map { |file| parse_file_response(file) }
          [files, (page_cursor(data['pagination_token']) if files.size == LIST_PAGE_SIZE)]
        end

        def render_upload_fields(_attachment, purpose: nil, expires_in: nil)
          { expires_after: expires_in, purpose: }
        end

        def parse_upload_response(data, attachment)
          parse_file_response(data, mime_type: file_content_type(attachment))
        end

        def parse_file_response(data, mime_type: nil)
          uploaded_file(
            data,
            id: data['id'],
            filename: data['filename'],
            byte_size: data['bytes'],
            created_at: timestamp(data['created_at']),
            expires_at: timestamp(data['expires_at']),
            purpose: data['purpose'],
            mime_type:
          )
        end
      end
    end
  end
end
