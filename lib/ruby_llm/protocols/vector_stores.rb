# frozen_string_literal: true

module RubyLLM
  module Protocols
    # Provider-hosted document indexes that file search tools query: OpenAI
    # vector stores, Gemini file search stores, xAI collections, and Mistral
    # libraries. Subclasses name the endpoints, render the requests, and
    # parse the stores and documents.
    class VectorStores < Protocol
      def create(name, provider_options: {})
        payload = render_store_payload(name).merge(provider_options.transform_keys(&:to_sym))
        parse_store(store_connection.post(stores_url, payload, idempotent: false).body)
      end

      def find(id)
        parse_store(store_connection.get(store_url(id)).body)
      end

      def list
        paginate(stores_url, stores_key).map { |data| parse_store(data) }
      end

      def delete(id)
        store_connection.delete(store_url(id))
      end

      def documents(store_id)
        paginate(documents_url(store_id), documents_key).map { |data| parse_document(data) }
      end

      def remove(store_id, document_id)
        store_connection.delete(document_url(store_id, document_id))
      end

      private

      def store_connection
        @connection
      end

      def store_url(id)
        "#{stores_url}/#{id}"
      end

      def documents_url(store_id)
        "#{store_url(store_id)}/files"
      end

      def document_url(store_id, document_id)
        "#{documents_url(store_id)}/#{document_segment(document_id)}"
      end

      def document_segment(document_id)
        id = document_id.to_s
        return id if id.match?(%r{\A[^/?#]+\z}) && !%w[. ..].include?(id)

        raise ArgumentError, "#{id.inspect} is not a document id"
      end

      def stores_key
        'data'
      end

      def documents_key
        'data'
      end

      def render_store_payload(name)
        { name: }
      end

      def paginate(url, key)
        items = []
        params = page_params
        while params
          current = params
          body = store_connection.get(url) { |request| request.params.update(current) }.body
          items.concat(Array(body[key]))
          params = next_page_params(body, current)
        end
        items
      end

      def delete_document_file(file_id)
        confirm_deleted(file_id, @provider.delete_file(file_id))
      rescue Error => e
        raise unless e.response&.status == 404
      end

      def remove_with_file(store_id, document_id)
        confirmed_delete(document_url(store_id, document_id))
        delete_document_file(document_id)
      end

      def delete_with_files(id)
        file_ids = documents(id).map(&:id)
        confirmed_delete(store_url(id))
        failed = file_ids.filter_map do |file_id|
          delete_document_file(file_id)
          nil
        rescue StandardError => e
          RubyLLM.logger.warn "Could not delete #{file_id}: #{e.message}"
          file_id
        end
        raise Error, "Deleted #{id}, but not its files #{failed.join(', ')}" if failed.any?
      end

      def confirmed_delete(url)
        confirm_deleted(url, store_connection.delete(url))
      end

      def confirm_deleted(name, response)
        raise Error.new("#{name} was not deleted (HTTP #{response.status})", response:) unless response.success?
      end

      def attaching(uploaded)
        yield
      rescue Error => e
        raise unless e.response

        discard(uploaded.id) { delete_document_file(uploaded.id) }
        raise
      end

      def discard(id)
        yield
      rescue StandardError => e
        RubyLLM.logger.warn "Could not clean up #{id}: #{e.message}"
      end

      def document_part(file)
        attachment = file.is_a?(Attachment) ? file : Attachment.new(file, config: @config)
        attachment = attachment.dup.with_default_config(@config) if attachment.url?
        Faraday::Multipart::FilePart.new(document_source(attachment), attachment.mime_type, attachment.filename)
      end

      def document_source(attachment)
        return attachment.source.to_s if attachment.path?
        return attachment.source.tap { |io| io.rewind if io.respond_to?(:rewind) } if attachment.io_like?

        StringIO.new(attachment.content)
      end

      def vector_store(data, **attributes)
        VectorStore.new(**attributes, provider_instance: @provider, metadata: data)
      end

      def document(data, **attributes)
        VectorStore::Document.new(**attributes, metadata: data)
      end

      def timestamp(value)
        return if value.nil?
        return Time.at(value) if value.is_a?(Numeric)

        Time.iso8601(value.to_s)
      end

      def integer(value)
        value&.to_i
      end
    end
  end
end
