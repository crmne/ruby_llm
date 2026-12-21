# frozen_string_literal: true

module RubyLLM
  module Protocols
    class ElevenLabs
      # Music and sound effects for the ElevenLabs API. Music models post to
      # v1/music, or v1/music/stream when streamed, and sound effect models
      # to v1/sound-generation, which does not stream. Both return raw audio
      # in the output_format query value, which defaults to MP3.
      module Compositions
        SOUND_EFFECT_MODEL_PREFIX = 'eleven_text_to_sound'

        def rejected_options(operation)
          operation == :compose ? %i[with] : super
        end

        def composition_url(model:, format: nil, streaming: false, **)
          path = if sound_effect_model?(model) then 'v1/sound-generation'
                 elsif streaming then 'v1/music/stream'
                 else 'v1/music'
                 end
          return path unless format

          "#{path}?output_format=#{URI.encode_uri_component(output_format_for(format))}"
        end

        def render_composition_payload(prompt, model:, duration: nil, provider_options: {}, **)
          payload = if sound_effect_model?(payload_value(provider_options, :model_id) || model)
                      { text: prompt, model_id: model, duration_seconds: duration }
                    else
                      { prompt:, model_id: model, music_length_ms: duration && (duration * 1000).round }
                    end

          Support::Utils.deep_merge(payload.compact, provider_options)
        end

        def composition_identity(payload, model:, **)
          length_ms = payload_value(payload, :music_length_ms)
          seconds = payload_value(payload, :duration_seconds) || (length_ms && (length_ms / 1000.0))
          [payload_value(payload, :model_id) || model, seconds]
        end

        def parse_composition_response(response, model:, duration: nil, format: nil)
          RubyLLM::Composition.new(data: response.body, model:, duration:,
                                   format: format ? container_for(format) : 'mp3')
        end

        def stream_composition(payload, model:, duration: nil, format: nil)
          if sound_effect_model?(model)
            raise Error, "#{@provider.name} doesn't stream sound effects. Call RubyLLM.compose without a block."
          end

          container = format ? container_for(format) : 'mp3'
          response = stream_binary(composition_url(model:, format:, streaming: true), payload) do |data|
            chunk = CompositionChunk.new(data:, format: container)
            @usage_tracker.observe(chunk)
            yield chunk
          end
          parse_composition_response(response, model:, duration:, format:)
        end

        private

        def payload_value(payload, key)
          payload.key?(key) ? payload[key] : payload[key.to_s]
        end

        def sound_effect_model?(model)
          model.to_s.start_with?(SOUND_EFFECT_MODEL_PREFIX)
        end
      end
    end
  end
end
