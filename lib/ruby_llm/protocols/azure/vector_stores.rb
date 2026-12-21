# frozen_string_literal: true

module RubyLLM
  module Protocols
    module Azure
      # Azure OpenAI exposes the OpenAI vector stores API under /openai/v1.
      class VectorStores < Protocols::OpenAI::VectorStores
        private

        def stores_url
          "#{@provider.azure_openai_v1_base}/vector_stores"
        end
      end
    end
  end
end
