# frozen_string_literal: true

module RubyLLM
  module Providers
    class VertexAI < Provider
      # The Gemini Interactions API over Vertex AI endpoints.
      class Interactions < Protocols::Interactions # :nodoc:
        def completion_url
          "#{@provider.location_path}/interactions"
        end
      end
    end
  end
end
