# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Responses
      # Manual context compaction through the Responses API.
      module Compaction
        # The endpoint writes its summary on its own terms, so it takes no
        # instructions and no other model.
        MANUAL_OPTIONS = %i[at pause_after].freeze

        def manual_compaction?(compaction)
          (compaction.keys - MANUAL_OPTIONS).empty?
        end

        def compaction_url
          "#{completion_url}/compact"
        end

        def render_compaction_payload(messages)
          { model: model.id, input: render_input(messages, caching: false),
            instructions: render_instructions(messages, caching: false) }.compact
        end

        def parse_compaction_response(response)
          body = response.body
          unless body['object'] == 'response.compaction' && body['output'].is_a?(Array)
            raise Error.new('The provider returned an invalid compaction response', response:)
          end

          Message.new(role: :assistant, content: '', model: model.id, finish_reason: :stop,
                      raw_content: body.merge(Message::COMPACTION => {}), raw: response,
                      **parse_usage(body['usage'] || {}))
        end
      end
    end
  end
end
