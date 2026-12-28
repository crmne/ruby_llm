# frozen_string_literal: true

require 'stringio'

module RubyLLM
  module Protocols
    # Provider-managed file storage APIs.
    class Files < Protocol
      def rejected_options(operation)
        case operation
        when :upload then %i[purpose expires_in uri]
        when :list then %i[uri]
        else super
        end
      end

      # rubocop:disable-next Lint/UnusedMethodArgument
      def upload(file, filename: nil, purpose: nil, expires_in: nil, uri: nil, content_type: nil, provider_options: {})
        @content_type = content_type
        attachment = file_attachment(file, filename:)
        payload = render_upload_payload(attachment, purpose:, expires_in:, provider_options:)
        response = @connection.post(files_url, payload, idempotent: false) do |request|
          request.headers.delete('Content-Type')
          upload_headers(request)
        end
        parse_upload_response(response.body, attachment)
      end

      def find(file_id)
        response = @connection.get(file_info_url(file_id)) { |request| file_headers(request) }
        parse_file_response(response.body)
      end

      def download(file_id)
        response = @connection.get(download_file_url(file_id), raw: true) do |request|
          request.headers['Accept'] = 'application/octet-stream'
          file_headers(request)
        end
        response.body
      end

      def list(**)
        Enumerator.new do |files|
          cursor = nil
          followed = Set[]
          loop do
            page, cursor = list_page(cursor)
            page.each { |file| files << file }
            break if cursor.nil? || !followed.add?(cursor)
          end
        end
      end

      def delete(file_id)
        @connection.delete(file_info_url(file_id)) { |request| file_headers(request) }
      end

      def parse_file_id(file_id)
        file_id
      end

      def missing_file?(error)
        error.response&.status == 404
      end

      def list_uris(_uri)
        raise Error, "#{@provider.slug} doesn't support file listing"
      end

      private

      def list_page(cursor)
        response = @connection.get(files_url) do |request|
          request.params.update(render_list_params(cursor))
          file_headers(request)
        end
        parse_file_list(response.body, cursor)
      end

      def render_list_params(cursor)
        cursor ? { after: cursor } : {}
      end

      def parse_file_list(data, _cursor)
        files = Array(data['data']).map { |file| parse_file_response(file) }
        [files, (files.last&.id if data['has_more'])]
      end

      def page_cursor(value)
        value unless value.to_s.empty?
      end

      def files_url
        'files'
      end

      def file_info_url(file_id)
        "#{files_url}/#{file_id}"
      end

      def download_file_url(file_id)
        "#{file_info_url(file_id)}/content"
      end

      # The file part goes last: OpenAI can misread a field sent after a large
      # file part, rejecting a valid purpose as "user_data\r", and xAI requires
      # its fields to arrive before the file.
      def render_upload_payload(attachment, purpose: nil, expires_in: nil, provider_options: {})
        fields = render_upload_fields(attachment, purpose:, expires_in:)
        fields.merge(provider_options.transform_keys(&:to_sym)).except(upload_file_field).compact
              .merge(upload_file_field => file_part(attachment))
      end

      def render_upload_fields(_attachment, **)
        {}
      end

      def upload_file_field
        :file
      end

      def parse_upload_response(data, _attachment)
        parse_file_response(data)
      end

      def upload_headers(_request); end

      def file_headers(_request); end

      def file_attachment(file, filename: nil)
        return Attachment.new(file, filename:, config:) unless file.is_a?(Attachment)

        file = file.dup.with_default_config(config) if file.url?
        return file if filename.nil?

        Attachment.from_h(file.to_h.merge(filename:), config: file.config)
      end

      def file_part(attachment, content_type: nil)
        Faraday::Multipart::FilePart.new(file_part_source(attachment), content_type || file_content_type(attachment),
                                         attachment.filename)
      end

      def file_content_type(attachment)
        @content_type || (attachment.extension == 'jsonl' ? 'application/jsonl' : attachment.mime_type)
      end

      def file_part_source(attachment)
        if attachment.path?
          attachment.source.to_s
        elsif attachment.io_like?
          attachment.source.tap { |io| io.rewind if io.respond_to?(:rewind) }
        else
          StringIO.new(attachment.content)
        end
      end

      def timestamp(value)
        return if value.nil?
        return Time.at(value) if value.is_a?(Numeric)
        return Time.at(value.to_i) if value.to_s.match?(/\A\d+\z/)

        Time.iso8601(value.to_s)
      end

      def uploaded_file(data, **attributes)
        UploadedFile.new(**attributes, provider: @provider.slug, metadata: data)
      end

      def with_file_body(attachment, &)
        if attachment.path?
          File.open(attachment.source, 'rb', &)
        else
          body = attachment.io_like? ? attachment.source : StringIO.new(attachment.content)
          body.rewind if body.respond_to?(:rewind)
          yield body
        end
      end

      def file_size(attachment)
        # Paths and IOs are uploaded directly, before any text transcoding.
        return attachment.byte_size if attachment.path? || attachment.io_like?

        attachment.content.bytesize
      end
    end
  end
end
