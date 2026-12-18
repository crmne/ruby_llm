# frozen_string_literal: true

module RubyLLM
  module Protocols
    module OpenAI
      # OpenAI vector stores. A document is a file from the Files API
      # attached to the store, so it shares the file's id.
      class VectorStores < Protocols::VectorStores
        STATUSES = {
          'in_progress' => :processing,
          'completed' => :ready,
          'failed' => :failed,
          'cancelled' => :failed
        }.freeze

        PAGE_SIZE = 100

        def add(store_id, file, attributes: {})
          uploaded = @provider.upload_file(file, purpose: 'assistants')
          payload = render_document_payload(uploaded.id, attributes)
          data = store_connection.post(documents_url(store_id), payload, idempotent: false).body
          parse_document(data, filename: uploaded.filename)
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

        def stores_url
          'vector_stores'
        end

        def page_params
          { limit: PAGE_SIZE }
        end

        def next_page_params(body, params)
          params.merge(after: body['last_id']) if body['has_more'] && body['last_id']
        end

        def render_document_payload(file_id, attributes)
          payload = { file_id: }
          payload[:attributes] = attributes unless attributes.empty?
          payload
        end

        def parse_store(data)
          vector_store(
            data,
            id: data['id'],
            name: data['name'],
            created_at: timestamp(data['created_at']),
            document_count: data.dig('file_counts', 'total'),
            byte_size: data['usage_bytes']
          )
        end

        def parse_document(data, filename: nil)
          document(
            data,
            id: data['id'],
            filename:,
            byte_size: data['usage_bytes'],
            status: STATUSES.fetch(data['status'], :processing),
            attributes: data['attributes'],
            error: data.dig('last_error', 'message'),
            created_at: timestamp(data['created_at'])
          )
        end
      end
    end
  end
end
