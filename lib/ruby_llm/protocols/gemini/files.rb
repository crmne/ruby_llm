# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Gemini
      # Gemini Files API.
      class Files < Protocols::Files
        PROCESSING_POLL_INTERVAL = 2
        PROCESSING_TIMEOUT = 600

        # rubocop:disable-next Lint/UnusedMethodArgument
        def upload(file, filename: nil, purpose: nil, expires_in: nil, uri: nil, content_type: nil,
                   provider_options: {})
          @content_type = content_type
          attachment = file_attachment(file, filename:)
          resource = { display_name: attachment.filename }.merge(provider_options.transform_keys(&:to_sym))
          upload_url = start_resumable_upload(attachment, resource:)
          response = upload_file_bytes(upload_url, attachment)
          await_active(parse_file_response(response.body.fetch('file')))
        end

        def download(file_id)
          file = find(file_id)
          download_uri = file.metadata['downloadUri']
          raise Error, 'gemini file has no download URI' unless download_uri

          gemini_connection(request_json: false, response_json: false).get(download_uri) do |request|
            request.headers.merge!(@provider.request_headers)
          end.body
        end

        def parse_file_id(file_id)
          gemini_file_name(file_id)
        end

        private

        # Gemini rejects a file reference until processing finishes, which
        # for video takes far longer than the upload itself.
        def await_active(file)
          deadline = Time.now + PROCESSING_TIMEOUT

          while file.status == 'PROCESSING'
            raise Error, "gemini is still processing #{file.id}" if Time.now >= deadline

            sleep PROCESSING_POLL_INTERVAL
            file = find(file.id)
          end

          raise Error, "gemini failed to process #{file.id}" if file.status == 'FAILED'

          file
        end

        def render_list_params(cursor)
          { pageSize: 100, pageToken: cursor }.compact
        end

        def parse_file_list(data, _cursor)
          [Array(data['files']).map { |file| parse_file_response(file) }, page_cursor(data['nextPageToken'])]
        end

        def file_info_url(file_id)
          gemini_file_name(file_id)
        end

        def start_resumable_upload(attachment, resource:)
          response = gemini_connection(request_json: true, response_json: true).post(gemini_upload_url) do |request|
            request.headers.merge!(@provider.request_headers)
            request.headers['X-Goog-Upload-Protocol'] = 'resumable'
            request.headers['X-Goog-Upload-Command'] = 'start'
            request.headers['X-Goog-Upload-Header-Content-Length'] = attachment.content.bytesize.to_s
            request.headers['X-Goog-Upload-Header-Content-Type'] = file_content_type(attachment)
            request.headers['Content-Type'] = 'application/json'
            request.body = { file: resource }
          end

          response.headers['x-goog-upload-url'] || response.headers['X-Goog-Upload-URL'] ||
            raise(Error, 'gemini did not return an upload URL')
        end

        def upload_file_bytes(upload_url, attachment)
          gemini_connection(request_json: false, response_json: true).post(upload_url) do |request|
            request.headers.merge!(@provider.request_headers)
            request.headers['Content-Length'] = attachment.content.bytesize.to_s
            request.headers['X-Goog-Upload-Offset'] = '0'
            request.headers['X-Goog-Upload-Command'] = 'upload, finalize'
            request.body = attachment.content
          end
        end

        def parse_file_response(data)
          uploaded_file(
            data,
            id: data['name'],
            filename: data['displayName'],
            byte_size: data['sizeBytes']&.to_i,
            created_at: timestamp(data['createTime']),
            expires_at: timestamp(data['expirationTime']),
            mime_type: data['mimeType'],
            status: data['state'],
            uri: data['uri']
          )
        end

        def gemini_file_name(file_id)
          file_id.to_s.start_with?('files/') ? file_id : "files/#{file_id}"
        end

        def gemini_upload_url
          base = @provider.api_base.to_s.sub(%r{/+\z}, '')
          "#{base.sub(%r{/v1beta\z}, '/upload/v1beta').sub(%r{/v1\z}, '/upload/v1')}/files"
        end

        def gemini_connection(request_json:, response_json:)
          connection = Transport::Connection.basic(@config) do |connection|
            connection.request :json if request_json
            connection.use Transport::JsonResponse if response_json
            connection.adapter @config.faraday_adapter
            connection.use :llm_errors, provider: @provider
          end
          connection.url_prefix = @provider.api_base
          connection
        end
      end
    end
  end
end
