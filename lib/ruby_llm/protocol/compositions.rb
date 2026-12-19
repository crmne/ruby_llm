# frozen_string_literal: true

module RubyLLM
  class Protocol
    # Music and sound generation, served by the render_composition_payload,
    # composition_url, and parse_composition_response seams.
    module Compositions # :nodoc: all
      def compose(prompt, model:, duration: nil, format: nil, with: nil, provider_options: {}, &block)
        attachments = Attachment.wrap(with, config: @config)
        payload = render_composition_payload(prompt, model:, duration:, format:, with: attachments, provider_options:)
        model, duration = composition_identity(payload, model:, duration:)
        track_usage(:composition, model_id: model) do
          next stream_composition(payload, model:, duration:, format:, &block) if block

          response = post_composition(composition_url(model:, duration:, format:), payload)
          parse_composition_response(response, model:, duration:, format:)
        end
      end

      # The model and length the payload asks for, which provider_options
      # can change, so the result and its usage name what was sent.
      def composition_identity(_payload, model:, duration:)
        [model, duration]
      end

      def post_composition(url, payload)
        @connection.post url, payload, usage: @usage_tracker
      end

      def stream_composition(*, **, &)
        raise Error, "#{@provider.name} doesn't support streaming music and sound with this protocol"
      end
    end
  end
end
