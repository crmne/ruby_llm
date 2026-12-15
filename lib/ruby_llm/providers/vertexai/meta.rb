# frozen_string_literal: true

module RubyLLM
  module Providers
    class VertexAI < Provider
      # Meta's Muse models speak Meta's dialect of the Responses API through
      # the meta publisher endpoint. We reuse Meta's dialect wholesale and
      # only swap the URL. Vertex AI has no Muse transcription or input-token
      # counting endpoint, and its uploads are Cloud Storage objects the
      # Responses API cannot reference, so attachments travel inline.
      class Meta < Providers::Meta::Responses
        abstract :transcription_url, :count_tokens_url

        # The Muse models, by their bare Vertex AI catalog names.
        MODELS = /\Amuse-/

        def completion_url
          "#{@provider.location_path}/publishers/meta/v1/responses"
        end

        def provider_file_references?
          false
        end
      end
    end
  end
end
