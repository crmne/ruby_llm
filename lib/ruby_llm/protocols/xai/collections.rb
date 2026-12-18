# frozen_string_literal: true

module RubyLLM
  module Protocols
    module XAI
      # xAI collections, managed through the Management API with a
      # management key. A document is a file from the Files API added to the
      # collection, so it shares the file's id.
      class Collections < Protocols::VectorStores
        STATUSES = {
          'DOCUMENT_STATUS_PROCESSING' => :processing,
          'DOCUMENT_STATUS_PROCESSED' => :ready,
          'DOCUMENT_STATUS_FAILED' => :failed
        }.freeze

        PAGE_SIZE = 100

        def add(store_id, file, attributes: {})
          uploaded = @provider.upload_file(file, purpose: 'assistants')
          url = document_url(store_id, uploaded.id)
          store_connection.post(url, render_document_payload(attributes), idempotent: false)
          parse_document(store_connection.get(url).body)
        rescue StandardError
          @provider.delete_file(uploaded.id) if uploaded
          raise
        end

        def remove(store_id, document_id)
          super
          delete_document_file(document_id)
        end

        def delete(id)
          documents(id).each { |document| delete_document_file(document.id) }
          super
        end

        private

        def store_connection
          @provider.management_connection
        end

        def stores_url
          'collections'
        end

        def documents_url(store_id)
          "#{store_url(store_id)}/documents"
        end

        def stores_key
          'collections'
        end

        def documents_key
          'documents'
        end

        def render_store_payload(name)
          { collection_name: name }
        end

        def render_document_payload(attributes)
          attributes.empty? ? {} : { fields: attributes }
        end

        def page_params
          { limit: PAGE_SIZE }
        end

        def next_page_params(body, params)
          params.merge(pagination_token: body['pagination_token']) if body['pagination_token'].to_s != ''
        end

        def parse_store(data)
          vector_store(
            data,
            id: data['collection_id'],
            name: data['collection_name'],
            created_at: timestamp(data['created_at']),
            document_count: integer(data['documents_count'])
          )
        end

        def parse_document(data)
          file = data['file_metadata'] || {}
          document(
            data,
            id: file['file_id'],
            filename: file['name'],
            byte_size: integer(file['size_bytes']),
            status: STATUSES.fetch(data['status'], :processing),
            attributes: data['fields'],
            error: data['error_message'].to_s.empty? ? nil : data['error_message'],
            created_at: timestamp(file['created_at'])
          )
        end
      end
    end
  end
end
