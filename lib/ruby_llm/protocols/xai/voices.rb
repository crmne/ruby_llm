# frozen_string_literal: true

module RubyLLM
  module Protocols
    module XAI
      # xAI custom voices cloned from a reference clip.
      class Voices < Protocols::Voices
        def rejected_options(operation)
          operation == :create_voice ? %i[consent] : super
        end

        private

        def voices_url
          'custom-voices'
        end

        def list_voices_url(token)
          query = { limit: 1000, pagination_token: token }.compact
          "#{voices_url}?#{URI.encode_www_form(query)}"
        end

        def render_voice_payload(sample, name:, language: nil, provider_options: {}, **)
          { name:, language: }.compact.merge(provider_options.transform_keys(&:to_sym)).merge(file: file_part(sample))
        end

        def parse_voice(data, **)
          voice(data, id: data.fetch('voice_id'), name: data['name'], created_at: timestamp(data['created_at']))
        end

        def parse_voice_list(data)
          data.fetch('voices').map { |voice| parse_voice(voice) }
        end

        def parse_next_page_token(data)
          data['pagination_token']
        end
      end
    end
  end
end
