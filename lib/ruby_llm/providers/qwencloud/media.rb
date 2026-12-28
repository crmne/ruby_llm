# frozen_string_literal: true

module RubyLLM
  module Providers
    class QwenCloud
      # Formats media content for QwenCloud, which fetches remote files itself.
      module Media
        module_function

        def supported_attachment?(attachment)
          return false if attachment.provider_file?

          attachment.video? || Protocols::ChatCompletions::Media.supported_attachment?(attachment)
        end

        def render_content(content, attachments = [])
          Protocols::ChatCompletions::Media.render_parts(content, attachments) do |attachment|
            raise UnsupportedAttachmentError, attachment.mime_type unless supported_attachment?(attachment)

            case attachment.type
            when :video then render_video(attachment)
            when :audio then render_audio(attachment)
            when :pdf then render_pdf(attachment)
            else
              Protocols::ChatCompletions::Media.render_attachment(
                attachment, document_attachments: :pdf, image_attachments: true, audio_attachments: true
              )
            end
          end
        end

        def render_video(video)
          { type: 'video_url', video_url: { url: video.url_or_data_uri } }
        end

        def render_audio(audio)
          { type: 'input_audio', input_audio: { data: audio.url_or_data_uri, format: audio.format } }
        end

        def render_pdf(pdf)
          return Protocols::ChatCompletions::Media.render_document(pdf) unless pdf.url?

          { type: 'file', file: { file_url: pdf.source.to_s } }
        end
      end
    end
  end
end
