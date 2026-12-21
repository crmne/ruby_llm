# frozen_string_literal: true

require 'stringio'

module RubyLLM
  module Protocols
    module Mistral
      # Mistral libraries, which hold the documents the document_library
      # tool searches. A document is uploaded into the library directly;
      # attributes are set on it afterwards.
      class Libraries < Protocols::VectorStores
        PROCESS_STATUSES = {
          'done' => :ready,
          'noop' => :ready,
          'self_managed' => :ready,
          'error' => :failed,
          'missing_content' => :failed
        }.freeze

        PAGE_SIZE = 100

        def add(store_id, file, attributes: {})
          response = store_connection.post(documents_url(store_id), { file: document_part(file) },
                                           idempotent: false) do |request|
            request.headers.delete('Content-Type')
          end
          data = response.body
          return parse_document(data) if attributes.empty?

          parse_document(set_attributes(store_id, data['id'], attributes))
        end

        # Documents page by number: only a numbered page reports whether
        # another follows.
        def documents(store_id)
          items = []
          page = 0
          loop do
            body = store_connection.get(documents_url(store_id)) do |request|
              request.params.update(page_size: PAGE_SIZE, page:)
            end.body
            items.concat(Array(body['data']).map { |data| parse_document(data) })
            return items unless body.dig('pagination', 'has_more')

            page += 1
          end
        end

        private

        def set_attributes(store_id, document_id, attributes)
          store_connection.patch(document_url(store_id, document_id), { attributes: }).body
        rescue StandardError
          discard(document_id) { remove(store_id, document_id) }
          raise
        end

        def stores_url
          'libraries'
        end

        def documents_url(store_id)
          "#{store_url(store_id)}/documents"
        end

        def page_params
          { page_size: PAGE_SIZE }
        end

        def next_page_params(body, params)
          params.merge(page_token: body['next_page_token']) if body['next_page_token'].to_s != ''
        end

        def parse_store(data)
          vector_store(
            data,
            id: data['id'],
            name: data['name'],
            created_at: timestamp(data['created_at']),
            document_count: data['nb_documents'],
            byte_size: data['total_size']
          )
        end

        def parse_document(data)
          document(
            data,
            id: data['id'],
            filename: data['name'],
            byte_size: data['size'],
            status: PROCESS_STATUSES.fetch(data['process_status'], :processing),
            attributes: data['attributes'],
            created_at: timestamp(data['created_at'])
          )
        end
      end
    end
  end
end
