# frozen_string_literal: true

module RubyLLM
  class Protocol
    # Music and sound generation, served by the render_composition_payload,
    # composition_url, and parse_composition_response seams.
    module Compositions # :nodoc: all
      def compose(prompt, model:, duration: nil, format: nil, with: nil, provider_options: {}, &block)
        track_usage(:composition) do
          attachments = Attachment.wrap(with, config: @config)
          payload = render_composition_payload(prompt, model:, duration:, format:, with: attachments, provider_options:)
          next stream_composition(payload, model:, duration:, format:, &block) if block

          response = post_composition(composition_url(model:, duration:, format:), payload)
          parse_composition_response(response, model:, duration:, format:)
        end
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
