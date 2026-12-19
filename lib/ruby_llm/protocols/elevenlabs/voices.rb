# frozen_string_literal: true

module RubyLLM
  module Protocols
    class ElevenLabs
      # Instant voice cloning and the account's own voices.
      class Voices < Protocols::Voices
        def create(sample, name:, provider_options: {}, **)
          options = provider_options.transform_keys(&:to_sym)
          super(sample, name: options.fetch(:name, name), provider_options:, **)
        end

        private

        def voices_url
          'v1/voices'
        end

        def create_voice_url
          'v1/voices/add'
        end

        def list_voices_url(token)
          query = { voice_type: 'personal', page_size: 100, next_page_token: token }.compact
          "v2/voices?#{URI.encode_www_form(query)}"
        end

        def render_voice_payload(sample, name:, provider_options: {}, **)
          { name: }.merge(provider_options.transform_keys(&:to_sym)).merge(files: file_part(sample))
        end

        def parse_voice(data, name: nil)
          voice(data, id: data.fetch('voice_id'), name: data['name'] || name,
                      created_at: timestamp(data['created_at_unix']))
        end

        def parse_voice_list(data)
          data.fetch('voices').map { |voice| parse_voice(voice) }
        end

        def parse_next_page_token(data)
          data['next_page_token'] if data['has_more']
        end
      end
    end
  end
end
