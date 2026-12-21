# frozen_string_literal: true

require 'base64'

module RubyLLM
  module Protocols
    class Interactions
      # Lyria music generation through an unstored interaction. Lyria takes
      # its length from the prompt, so the request has no duration field.
      # Interactions answer a Lyria request with empty steps before the
      # 2026-05-20 API revision, so the request names it.
      module Compositions
        API_REVISION = '2026-05-20'

        def rejected_options(operation)
          operation == :compose ? %i[duration] : super
        end

        def composition_url(**)
          completion_url
        end

        def render_composition_payload(prompt, model:, with: [], format: nil, provider_options: {}, **)
          input = with.map { |attachment| render_interaction_attachment(attachment) }
          input << { type: 'text', text: prompt.to_s }
          payload = { model:, store: false, input: }
          if format
            payload[:response_format] = { type: 'audio',
                                          mime_type: Speech::MIME_TYPES.fetch(format.to_s, "audio/#{format}") }
          end

          Support::Utils.deep_merge(payload, provider_options)
        end

        def composition_identity(payload, model:, duration:)
          [payload[:model] || model, duration]
        end

        def post_composition(url, payload)
          @connection.post(url, payload, usage: @usage_tracker) do |request|
            request.headers['Api-Revision'] = API_REVISION
          end
        end

        def parse_composition_response(response, model:, **)
          body = response.body
          content = composition_content(body)
          audio = content.find { |part| part['type'] == 'audio' }
          usage = parse_interaction_usage(body['usage'] || {})
          unless audio
            @usage_tracker&.observe_tokens(Tokens.new(input: usage[:input_tokens], output: usage[:output_tokens]))
            raise Error.new('Gemini returned no audio', response:)
          end

          RubyLLM::Composition.new(
            data: Base64.decode64(audio['data']), model: body['model'] || model, mime_type: audio['mime_type'],
            text: composition_text(content), input_tokens: usage[:input_tokens], output_tokens: usage[:output_tokens]
          )
        end

        private

        def composition_content(body)
          Array(body['steps']).select { |step| step['type'] == 'model_output' }
                              .flat_map { |step| Array(step['content']) }
        end

        def composition_text(content)
          text = content.filter_map { |part| part['text'] if part['type'] == 'text' }.join("\n")
          text unless text.empty?
        end
      end
    end
  end
end
