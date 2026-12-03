# frozen_string_literal: true

module RubyLLM
  module Providers
    class VertexAI < Provider
      # The Anthropic protocol over Vertex AI rawPredict endpoints. Vertex AI
      # can't fetch URLs, so remote images and documents travel inline.
      class Anthropic < Protocols::Anthropic
        include Protocols::Anthropic::InlineSources

        ANTHROPIC_VERSION = 'vertex-2023-10-16'

        def completion_url
          "#{@provider.model_path(@model.id, publisher: 'anthropic')}:rawPredict"
        end

        def stream_url
          "#{@provider.model_path(@model.id, publisher: 'anthropic')}:streamRawPredict"
        end

        def render_payload(messages, **)
          payload = inline_payload_sources(super)
          payload.delete(:model)
          payload.merge(anthropic_version: ANTHROPIC_VERSION)
        end

        def count_tokens(*, **)
          raise Error, "#{@provider.name} doesn't support token counting for Claude models"
        end

        def thinking_block_binding?
          false
        end

        def provider_file_references?
          false
        end
      end
    end
  end
end
