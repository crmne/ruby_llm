# frozen_string_literal: true

require 'base64'

module RubyLLM
  module Protocols
    class Gemini
      # Lyria music generation through generateContent. Lyria takes its
      # length, lyrics, and instrumentation from the prompt, so the request
      # has no duration field. The response holds the audio as inline data
      # and any lyrics as text parts.
      module Compositions
        def rejected_options(operation)
          operation == :compose ? %i[duration] : super
        end

        def composition_url(model:, **)
          "models/#{model}:generateContent"
        end

        def render_composition_payload(prompt, with: [], format: nil, provider_options: {}, **)
          payload = { contents: [{ role: 'user', parts: Media.render_content(prompt, with) }] }
          if format
            payload[:generationConfig] = { responseFormat: { audio: { mimeType: "AUDIO_#{format.to_s.upcase}" } } }
          end

          Support::Utils.deep_merge(payload, provider_options)
        end

        def parse_composition_response(response, model:, **)
          parts = Array(response.body.dig('candidates', 0, 'content', 'parts'))
          audio = parts.find { |part| part.dig('inlineData', 'mimeType').to_s.start_with?('audio/') }
          usage = response.body['usageMetadata'] || {}
          unless audio
            @usage_tracker&.observe_tokens(Tokens.new(input: usage['promptTokenCount'],
                                                      output: usage['candidatesTokenCount']))
            raise Error.new('Gemini returned no audio', response:)
          end

          RubyLLM::Composition.new(
            data: Base64.decode64(audio.dig('inlineData', 'data')), model:,
            mime_type: audio.dig('inlineData', 'mimeType'), text: composition_text(parts),
            input_tokens: usage['promptTokenCount'], output_tokens: usage['candidatesTokenCount']
          )
        end

        private

        def composition_text(parts)
          text = parts.filter_map { |part| part['text'] }.join("\n")
          text unless text.empty?
        end
      end
    end
  end
end
