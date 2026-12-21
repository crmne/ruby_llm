# frozen_string_literal: true

require 'stringio'

module RubyLLM
  module Protocols
    # Provider-managed custom voices for speech generation.
    class Voices < Protocol
      def rejected_options(operation)
        operation == :create_voice ? %i[consent language] : super
      end

      def create(sample, name:, consent: nil, language: nil, provider_options: {})
        reject_options(:create_voice, consent:, language:)
        sample = attachment(sample)
        consent = attachment(consent) if consent
        payload = render_voice_payload(sample, name:, consent:, language:, provider_options:)
        response = @connection.post(create_voice_url, payload, idempotent: false) do |request|
          request.headers.delete('Content-Type')
        end
        parse_voice(response.body, name:)
      end

      def find(id)
        parse_voice(@connection.get(voice_url(id)).body)
      end

      def list
        voices = []
        token = nil
        loop do
          page = @connection.get(list_voices_url(token)).body
          voices.concat(parse_voice_list(page))
          token = parse_next_page_token(page)
          break if token.to_s.empty?
        end
        voices
      end

      def delete(id)
        @connection.delete(voice_url(id))
      end

      private

      def create_voice_url
        voices_url
      end

      def voice_url(id)
        "#{voices_url}/#{URI.encode_uri_component(id.to_s)}"
      end

      def voice(data, **attributes)
        Voice.new(**attributes, provider_instance: @provider, metadata: data)
      end

      def attachment(source)
        Attachment.wrap(source, config:).first
      end

      def file_part(attachment)
        Faraday::Multipart::FilePart.new(StringIO.new(attachment.content), attachment.mime_type, attachment.filename)
      end

      def timestamp(value)
        return if value.nil?
        return Time.at(value) if value.is_a?(Numeric)

        Time.iso8601(value.to_s)
      end
    end
  end
end
