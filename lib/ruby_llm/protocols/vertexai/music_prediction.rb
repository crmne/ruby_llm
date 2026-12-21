# frozen_string_literal: true

require 'base64'

module RubyLLM
  module Protocols
    module VertexAI
      # Lyria 2 on Vertex AI, which generates an instrumental WAV clip of a
      # fixed length through predict. The request has no length or format
      # field, and takes no reference media. Provider options are fields of
      # the one instance, such as +negative_prompt+ and +seed+, except
      # +parameters+, which is the request's own.
      class MusicPrediction < Protocol
        MODELS = %w[lyria-002].freeze

        def rejected_options(operation)
          operation == :compose ? %i[duration with] : super
        end

        def composition_url(model:, **)
          "#{@provider.model_path(model)}:predict"
        end

        def render_composition_payload(prompt, format: nil, provider_options: {}, **)
          unless format.nil? || format.to_s == 'wav'
            raise ArgumentError, "Lyria 2 returns WAV audio and does not accept format #{format.inspect}"
          end

          options = Support::Utils.deep_symbolize_keys(provider_options || {})
          parameters = options.delete(:parameters) || {}
          { instances: [{ prompt: }.merge(options)], parameters: }
        end

        def parse_composition_response(response, model:, **)
          audio = response.body.dig('predictions', 0, 'bytesBase64Encoded')
          raise Error.new('Vertex AI returned no audio', response:) unless audio

          RubyLLM::Composition.new(data: Base64.decode64(audio), model:, format: 'wav')
        end
      end
    end
  end
end
