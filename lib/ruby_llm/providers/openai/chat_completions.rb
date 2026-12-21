# frozen_string_literal: true

module RubyLLM
  module Providers
    class OpenAI
      # OpenAI's Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include OpenAI::Speech
      end
    end
  end
end
