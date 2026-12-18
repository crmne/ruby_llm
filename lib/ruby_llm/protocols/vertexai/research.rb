# frozen_string_literal: true

module RubyLLM
  module Protocols
    module VertexAI
      # Single-turn hosted Deep Research through Vertex AI Interactions, which
      # serves the agent only from the global location.
      class Research < Interactions::Research
        private

        def research_jobs_url
          unless @config.vertexai_location == 'global'
            raise ArgumentError, 'Vertex AI hosted research requires vertexai_location = "global"'
          end

          "#{@provider.location_path}/interactions"
        end
      end
    end
  end
end
