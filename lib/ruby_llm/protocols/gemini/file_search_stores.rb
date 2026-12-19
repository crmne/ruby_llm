# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Gemini
      # Gemini file search stores. Files go up through the Files API and are
      # imported into the store by a long-running operation, which ends once
      # the document is indexed.
      class FileSearchStores < Protocols::VectorStores
        STATES = {
          'STATE_PENDING' => :processing,
          'STATE_ACTIVE' => :ready,
          'STATE_FAILED' => :failed
        }.freeze

        PAGE_SIZE = 20
        OPERATION_POLL_INTERVAL = 2
        OPERATION_TIMEOUT = 600

        def add(store_id, file, attributes: {})
          metadata = render_custom_metadata(attributes) unless attributes.empty?
          uploaded = @provider.upload_file(file)
          payload = { fileName: uploaded.id, customMetadata: metadata }.compact
          operation = attaching(uploaded) do
            store_connection.post("#{store_url(store_id)}:importFile", payload, idempotent: false).body
          end
          document_name = settle(uploaded, operation).dig('response', 'documentName')
          parse_document(store_connection.get(document_url(store_id, document_name)).body)
        end

        def delete(id)
          store_connection.delete(store_url(id)) { |request| request.params['force'] = true }
        end

        def remove(store_id, document_id)
          store_connection.delete(document_url(store_id, document_id)) { |request| request.params['force'] = true }
        end

        private

        def stores_url
          'fileSearchStores'
        end

        def store_url(id)
          id.to_s.start_with?("#{stores_url}/") ? id.to_s : "#{stores_url}/#{id}"
        end

        def documents_url(store_id)
          "#{store_url(store_id)}/documents"
        end

        def document_url(store_id, document_id)
          id = document_id.to_s
          return "#{documents_url(store_id)}/#{id}" unless id.include?('/')
          return id if id.start_with?("#{documents_url(store_id)}/") && id.count('/') == 3

          raise ArgumentError, "#{id} is not a document in #{store_url(store_id)}"
        end

        def stores_key
          'fileSearchStores'
        end

        def documents_key
          'documents'
        end

        def render_store_payload(name)
          { displayName: name }
        end

        def page_params
          { pageSize: PAGE_SIZE }
        end

        def next_page_params(body, params)
          params.merge(pageToken: body['nextPageToken']) if body['nextPageToken'].to_s != ''
        end

        def render_custom_metadata(attributes)
          attributes.map { |key, value| { key: key.to_s }.merge(render_custom_metadata_value(key, value)) }
        end

        def render_custom_metadata_value(key, value)
          case value
          when Numeric then { numericValue: value }
          when String, Symbol then { stringValue: value.to_s }
          when Array
            raise ArgumentError, "Gemini attribute #{key} must be a list of strings" unless string_list?(value)

            { stringListValue: { values: value.map(&:to_s) } }
          else
            raise ArgumentError, "Gemini attribute #{key} must be a string, a number, or a list of strings"
          end
        end

        def string_list?(value)
          value.all? { |item| item.is_a?(String) || item.is_a?(Symbol) }
        end

        def parse_custom_metadata(entries)
          Array(entries).to_h do |entry|
            value = entry['numericValue'] || entry['stringValue'] || entry.dig('stringListValue', 'values')
            [entry['key'], value]
          end
        end

        def settle(uploaded, operation)
          operation = await_operation(operation)
          discard(uploaded.id) { delete_document_file(uploaded.id) }
          raise Error, operation.dig('error', 'message') || 'gemini failed to import the file' if operation['error']

          operation
        end

        def await_operation(operation)
          deadline = Time.now + OPERATION_TIMEOUT
          until operation['done']
            raise Error, "gemini is still importing into the store (#{operation['name']})" if Time.now >= deadline

            sleep OPERATION_POLL_INTERVAL
            operation = store_connection.get(operation['name']).body
          end
          operation
        end

        def parse_store(data)
          counts = %w[activeDocumentsCount pendingDocumentsCount failedDocumentsCount].map { |key| data[key].to_i }
          vector_store(
            data,
            id: data['name'],
            name: data['displayName'],
            created_at: timestamp(data['createTime']),
            document_count: counts.sum,
            byte_size: integer(data['sizeBytes'])
          )
        end

        def parse_document(data)
          document(
            data,
            id: data['name'],
            filename: data['displayName'],
            byte_size: integer(data['sizeBytes']),
            status: STATES.fetch(data['state'], :processing),
            attributes: parse_custom_metadata(data['customMetadata']),
            created_at: timestamp(data['createTime'])
          )
        end
      end
    end
  end
end
