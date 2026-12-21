# frozen_string_literal: true

module RubyLLM
  module Protocols
    module Bedrock
      # S3-backed file storage for Bedrock batch input and output.
      class Files < Protocols::Files
        # S3 object keys allow spaces and other characters URI() rejects or
        # reads as a query or fragment.
        S3_URI = %r{\As3://([^/]+)/?(.*)\z}m

        def rejected_options(operation)
          case operation
          when :upload then %i[purpose expires_in]
          when :list then []
          else super
          end
        end

        # rubocop:disable-next Lint/UnusedMethodArgument
        def upload(file, filename: nil, purpose: nil, expires_in: nil, uri: nil, content_type: nil,
                   provider_options: {})
          attachment = file_attachment(file, filename:)
          target_uri = uri || storage_uri_for(attachment)
          bucket, key = parse_s3_uri(target_uri)
          mime_type = content_type || file_content_type(attachment)

          with_file_body(attachment) do |body|
            s3_client.put_object(**provider_options.transform_keys(&:to_sym), bucket:, key:, body:,
                                                                              content_type: mime_type)
          end

          uploaded_file(
            { 'uri' => target_uri },
            id: target_uri,
            uri: target_uri,
            filename: attachment.filename,
            byte_size: file_size(attachment),
            mime_type:
          )
        end

        def find(file_id)
          bucket, key = parse_s3_uri(file_id)
          response = s3_client.head_object(bucket: bucket, key: key)

          uploaded_file(
            { 'uri' => file_id },
            id: file_id,
            uri: file_id,
            filename: File.basename(key),
            byte_size: response.content_length,
            created_at: response.last_modified,
            mime_type: response.content_type
          )
        end

        def download(file_id)
          bucket, key = parse_s3_uri(file_id)
          s3_client.get_object(bucket: bucket, key: key).body.read
        end

        def list(uri: nil)
          bucket, prefix = parse_s3_uri(uri || "#{storage_base}/")
          Enumerator.new do |files|
            token = nil
            loop do
              response = s3_client.list_objects_v2(bucket:, prefix:, **{ continuation_token: token }.compact)
              Array(response.contents).each { |object| files << storage_file(bucket, object) }
              token = response.next_continuation_token
              break unless token
            end
          end
        end

        def delete(file_id)
          bucket, key = parse_s3_uri(file_id)
          s3_client.delete_object(bucket:, key:)
        end

        def list_uris(prefix_uri)
          list(uri: prefix_uri).map(&:uri)
        end

        private

        def storage_uri_for(attachment)
          "#{storage_base}/ruby_llm_uploads/#{SecureRandom.hex(8)}/#{attachment.filename}"
        end

        def storage_base
          base = @config.bedrock_batch_s3_uri.to_s.sub(%r{/+\z}, '')
          raise ConfigurationError, 'Set bedrock_batch_s3_uri to an s3:// bucket prefix' if base.empty?

          base
        end

        def storage_file(bucket, object)
          uri = "s3://#{bucket}/#{object.key}"
          uploaded_file({ 'uri' => uri }, id: uri, uri:, filename: File.basename(object.key),
                                          byte_size: object.size, created_at: object.last_modified)
        end

        def s3_client
          require 'aws-sdk-s3'

          ::Aws::S3::Client.new(**s3_client_options)
        rescue LoadError
          raise Error, 'The aws-sdk-s3 gem is required for Bedrock file uploads. ' \
                       'Please add it to your Gemfile: gem "aws-sdk-s3"'
        end

        def s3_client_options
          options = { region: @config.bedrock_region }

          if @config.bedrock_credential_provider
            options[:credentials] = @config.bedrock_credential_provider
          else
            options.merge!(
              access_key_id: @config.bedrock_api_key,
              secret_access_key: @config.bedrock_secret_key,
              session_token: @config.bedrock_session_token
            )
          end

          options
        end

        def parse_s3_uri(uri)
          match = S3_URI.match(uri.to_s)
          raise ArgumentError, "Expected an s3:// URI, got: #{uri}" unless match

          [match[1], match[2]]
        end
      end
    end
  end
end
