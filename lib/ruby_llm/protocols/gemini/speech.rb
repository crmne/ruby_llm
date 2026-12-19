# frozen_string_literal: true

require 'base64'

module RubyLLM
  module Protocols
    class Gemini
      # Speech generation methods for the Gemini API implementation
      module Speech
        CUSTOM_VOICE = /\Avoice(?:key)?_/

        def speech_url(model:)
          "models/#{model}:generateContent"
        end

        def render_speech_payload(input, model:, voice:, format:, provider_options: {})
          unless format.nil? || format.to_s == 'pcm'
            raise ArgumentError, "Gemini speech returns PCM audio and does not accept format #{format.inspect}"
          end

          payload = {
            contents: [
              {
                role: 'user',
                parts: [
                  { text: input }
                ]
              }
            ],
            generationConfig: {
              responseModalities: ['AUDIO'],
              speechConfig: { voiceConfig: render_voice_config(voice) }
            },
            model: model
          }

          Support::Utils.deep_merge(payload, provider_options)
        end

        def render_voice_config(voice)
          return { voice: } if voice.to_s.match?(CUSTOM_VOICE)

          { prebuiltVoiceConfig: { voiceName: voice || 'Kore' } }
        end

        def parse_speech_response(response, model:, voice:, **)
          audio = response.body.dig('candidates', 0, 'content', 'parts', 0, 'inlineData', 'data')
          raise Error, 'Unexpected response format from Gemini speech generation API' unless audio

          usage = response.body['usageMetadata'] || {}

          RubyLLM::Speech.new(
            data: Base64.decode64(audio),
            model: model,
            voice: voice || 'Kore',
            format: 'pcm',
            input_tokens: usage['promptTokenCount'],
            output_tokens: usage['candidatesTokenCount']
          )
        end
      end
    end
  end
end
