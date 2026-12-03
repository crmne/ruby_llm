# frozen_string_literal: true

module RubyLLM
  module Providers
    class Hetzner
      # Hetzner's dialect of the Anthropic Messages API, which counts the
      # tokens of a request. Hetzner's servers can't fetch URLs, so remote
      # images travel inline.
      class Anthropic < Protocols::Anthropic
        include Protocols::Anthropic::InlineSources

        def count_tokens_url
          'messages/count_tokens'
        end

        def render_payload(messages, **)
          inline_payload_sources(super)
        end
      end
    end
  end
end
