# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Gemini
      # Stored voices replicated from a speaker's recording.
      class Voices < Protocols::Voices
        def rejected_options(operation)
          operation == :create_voice ? %i[language] : super
        end

        private

        def voices_url
          'voices'
        end

        def list_voices_url(token)
          query = [%w[type replicated], %w[type prompted], ['page_size', 1000]]
          query << ['page_token', token] if token
          "#{voices_url}?#{URI.encode_www_form(query)}"
        end

        def render_voice_payload(sample, name:, consent: nil, provider_options: {}, **)
          replicated = { source_audio: inline_audio(sample), consent_audio: (inline_audio(consent) if consent) }
          payload = { store: true, voice: { type: 'replicated', display_name: name, replicated: replicated.compact } }
          Support::Utils.deep_merge(payload, provider_options)
        end

        def inline_audio(attachment)
          { mime_type: attachment.mime_type, data: attachment.encoded }
        end

        def parse_voice(data, name: nil)
          voice(data, id: data.fetch('id'), name: data['display_name'] || name,
                      expires_at: timestamp(data['expire_time']))
        end

        def parse_voice_list(data)
          Array(data['voices']).map { |voice| parse_voice(voice) }
        end

        def parse_next_page_token(data)
          data['next_page_token']
        end
      end
    end
  end
end
