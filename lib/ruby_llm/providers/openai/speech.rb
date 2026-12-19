# frozen_string_literal: true

module RubyLLM
  module Providers
    class OpenAI
      # OpenAI's speech dialect, which names a custom voice with an object
      # holding its id and a built-in voice by name.
      module Speech
        private

        def render_speech_payload(input, voice:, provider_options: {}, **)
          payload = super(input, voice:, provider_options: {}, **)
          payload[:voice] = { id: voice } if voice.to_s.start_with?('voice_')
          Support::Utils.deep_merge(payload, provider_options).tap do |rendered|
            effective = Support::Utils.deep_symbolize_keys(rendered)[:voice]
            @effective_voice = effective.is_a?(Hash) ? effective[:id] : effective
          end
        end

        def parse_speech_response(response, voice:, **)
          super(response, voice: @effective_voice || voice, **)
        end
      end
    end
  end
end
