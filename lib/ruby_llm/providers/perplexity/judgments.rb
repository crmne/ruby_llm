# frozen_string_literal: true

module RubyLLM
  module Providers
    class Perplexity
      # Perplexity's dialect of the System One API: the Decisions route, with
      # images as data URL parts inside the state.
      module Judgments
        module_function

        def judgment_url
          'v1/decisions'
        end

        def render_judgment_payload(input, questions:, model:, with: [], provider_options: {})
          parts = with.map { |attachment| render_judgment_part(attachment) }
          super(render_judgment_state(input, parts), questions:, model:, provider_options:)
        end

        def render_judgment_part(attachment)
          raise UnsupportedAttachmentError, attachment.mime_type if attachment.provider_file? || !attachment.image?

          { type: 'image_url', image_url: { url: attachment.for_llm } }
        end
      end
    end
  end
end
