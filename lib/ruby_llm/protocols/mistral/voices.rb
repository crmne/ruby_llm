# frozen_string_literal: true

module RubyLLM
  module Protocols
    module Mistral
      # Mistral's saved voices for Voxtral text to speech.
      class Voices < Protocols::Voices
        def rejected_options(operation)
          operation == :create_voice ? %i[consent] : super
        end

        private

        def voices_url
          'audio/voices'
        end

        def list_voices_url(token)
          query = { type: 'custom', page_size: 100, page_token: token }.compact
          URI.join("#{@provider.api_base.chomp('/')}/", "../v2/audio/voices?#{URI.encode_www_form(query)}").to_s
        end

        def render_voice_payload(sample, name:, language: nil, provider_options: {}, **)
          {
            name:,
            sample_audio: sample.encoded,
            sample_filename: sample.filename,
            languages: (Array(language) if language)
          }.compact.merge(provider_options)
        end

        def parse_voice(data, **)
          voice(data, id: data.fetch('id'), name: data['name'], created_at: timestamp(data['created_at']))
        end

        def parse_voice_list(data)
          data.fetch('data').map { |voice| parse_voice(voice) }
        end

        def parse_next_page_token(data)
          data['next_page_token']
        end
      end
    end
  end
end
