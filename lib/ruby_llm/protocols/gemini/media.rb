# frozen_string_literal: true

require 'base64'
require 'stringio'

module RubyLLM
  module Protocols
    class Gemini # rubocop:disable Style/Documentation
      # Media handling methods for the Gemini API integration
      module Media
        EXCEL_MIME_TYPES = %w[
          application/vnd.ms-excel
          application/vnd.openxmlformats-officedocument.spreadsheetml.sheet
        ].freeze

        module_function

        def supported_attachment?(attachment)
          %i[image audio video pdf text].include?(attachment.type) || EXCEL_MIME_TYPES.include?(attachment.mime_type)
        end

        def render_content(content, attachments = [])
          parts = []
          parts << render_text(content) if content

          attachments.each do |attachment|
            part = with_media_resolution(render_content_attachment(attachment), attachment)
            parts << with_media_processing(part, attachment)
          end

          parts
        end

        def render_content_attachment(attachment)
          raise UnsupportedAttachmentError, attachment.mime_type unless supported_attachment?(attachment)

          return render_file_data(attachment) if attachment.provider_file?

          attachment.type == :text ? render_text_file(attachment) : render_attachment(attachment)
        end

        def render_attachment(attachment)
          {
            inline_data: {
              mime_type: attachment.mime_type,
              data: attachment.encoded
            }
          }
        end

        def with_media_resolution(part, attachment)
          return part unless attachment.resolution && %i[image video pdf].include?(attachment.type)

          level = attachment.resolution == :original ? :ultra_high : attachment.resolution
          level = :high if level == :ultra_high && attachment.type != :image
          part.merge(media_resolution: { level: "MEDIA_RESOLUTION_#{level.upcase}" })
        end

        def with_media_processing(part, attachment)
          return part unless attachment.processing && attachment.video?

          part.merge(media_processing: attachment.processing.to_s.upcase)
        end

        def render_file_data(attachment)
          uri = attachment.provider_file_uri || attachment.provider_file_id
          {
            file_data: {
              mime_type: attachment.mime_type,
              file_uri: uri
            }
          }
        end

        def render_text_file(text_file)
          {
            text: text_file.for_llm
          }
        end

        def render_text(text)
          {
            text: text
          }
        end

        def attachment_filename(mime_type, index)
          return "gemini_attachment_#{index + 1}" unless mime_type

          extension = mime_type.split('/').last.to_s
          extension = 'jpg' if extension == 'jpeg'
          extension = 'txt' if extension == 'plain'
          extension = 'mp3' if mime_type == 'audio/mpeg'
          extension = extension.tr('+', '.')
          "gemini_attachment_#{index + 1}.#{extension}"
        end
      end

      def build_response_content(parts) # rubocop:disable Metrics/PerceivedComplexity
        text = []
        attachments = []

        parts.each_with_index do |part, index|
          if part['text']
            text << part['text']
          elsif part['inlineData']
            attachment = build_inline_attachment(part['inlineData'], index)
            attachments << attachment if attachment
          elsif part['fileData']
            attachment = build_file_attachment(part['fileData'], index)
            attachments << attachment if attachment
          end
        end

        text = text.join
        text = nil if text.empty?
        [text, attachments]
      end

      def build_inline_attachment(inline_data, index)
        encoded = inline_data['data']
        return unless encoded

        mime_type = inline_data['mimeType']
        decoded = Base64.decode64(encoded)
        io = StringIO.new(decoded)
        io.set_encoding(Encoding::BINARY) if io.respond_to?(:set_encoding)

        filename = Media.attachment_filename(mime_type, index)
        RubyLLM::Attachment.new(io, filename:)
      rescue ArgumentError => e
        RubyLLM.logger.warn "Failed to decode Gemini inline data attachment: #{e.message}"
        nil
      end

      def build_file_attachment(file_data, index)
        uri = file_data['fileUri']
        return unless uri

        filename = file_data['filename'] || Media.attachment_filename(file_data['mimeType'], index)
        RubyLLM::Attachment.new(uri, filename:, mime_type: file_data['mimeType'], config: @config)
      end
    end
  end
end
