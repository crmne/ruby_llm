# frozen_string_literal: true

module RubyLLM
  module Protocols
    module OpenAI
      # Custom voices created from a recording and a consent recording of
      # the same speaker.
      class Voices < Protocols::Voices
        def rejected_options(operation)
          operation == :create_voice ? [] : super
        end

        def find(_id)
          raise Error, "#{@provider.name} doesn't support finding voices"
        end

        def list
          raise Error, "#{@provider.name} doesn't support listing voices"
        end

        private

        def voices_url
          'audio/voices'
        end

        def render_voice_payload(sample, name:, consent: nil, language: nil, provider_options: {})
          consent_id = create_consent(consent, name:, language:) if consent
          { name:, consent: consent_id }.compact.merge(provider_options.transform_keys(&:to_sym))
                                        .merge(audio_sample: file_part(sample))
        end

        def create_consent(recording, name:, language:)
          payload = { name:, language:, recording: file_part(recording) }.compact
          response = @connection.post('audio/voice_consents', payload, idempotent: false) do |request|
            request.headers.delete('Content-Type')
          end
          response.body.fetch('id')
        end

        def parse_voice(data, **)
          voice(data, id: data.fetch('id'), name: data['name'], created_at: timestamp(data['created_at']))
        end
      end
    end
  end
end
