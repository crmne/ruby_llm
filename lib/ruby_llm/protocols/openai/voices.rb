# frozen_string_literal: true

module RubyLLM
  module Protocols
    module OpenAI
      # Custom voices created from a recording and a consent recording of
      # the same speaker.
      class Voices < Protocols::Voices
        def create(sample, name:, consent: nil, language: nil, provider_options: {})
          return super(sample, name:, provider_options:) unless consent
          if provider_options.transform_keys(&:to_sym).key?(:consent)
            raise ArgumentError, 'Pass a consent recording as consent: or an OpenAI consent id in ' \
                                 'provider_options, not both'
          end

          sample = attachment(sample).tap(&:content)
          consent_id = create_consent(attachment(consent), name:, language:)
          with_consent_id_on_failure(consent_id) do
            super(sample, name:, provider_options: provider_options.merge(consent: consent_id))
          end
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

        def render_voice_payload(sample, name:, provider_options: {}, **)
          { name: }.merge(provider_options.transform_keys(&:to_sym)).merge(audio_sample: file_part(sample))
        end

        def create_consent(recording, name:, language:)
          payload = { name:, language:, recording: file_part(recording) }.compact
          response = @connection.post('audio/voice_consents', payload, idempotent: false) do |request|
            request.headers.delete('Content-Type')
          end
          response.body.fetch('id')
        end

        def with_consent_id_on_failure(consent_id)
          yield
        rescue RubyLLM::Error, Faraday::Error => e
          raise e.exception("#{e.message} (OpenAI kept consent #{consent_id}: pass provider_options: " \
                            "{ consent: \"#{consent_id}\" } to retry without recording it again)")
        end

        def parse_voice(data, **)
          voice(data, id: data.fetch('id'), name: data['name'], created_at: timestamp(data['created_at']))
        end
      end
    end
  end
end
