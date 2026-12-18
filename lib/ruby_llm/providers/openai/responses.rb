# frozen_string_literal: true

module RubyLLM
  module Providers
    class OpenAI
      # OpenAI's Responses API, including input-token counting.
      class Responses < Protocols::Responses
        include Protocols::Responses::TokenCounting
        include Protocols::Responses::Compaction

        def document_urls?
          true
        end

        def web_search_sources?
          true
        end

        private

        def render_speech_payload(input, voice:, **)
          payload = super
          payload[:voice] = { id: voice } if voice.to_s.start_with?('voice_')
          payload
        end
      end
    end
  end
end
