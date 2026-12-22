# frozen_string_literal: true

module RubyLLM
  module Providers
    class VertexAI < Provider
      class Anthropic
        # Vertex AI Claude batch prediction rows.
        module Batches
          include Protocols::VertexAI::BatchPrediction

          private

          def vertex_batch_request(request)
            {
              custom_id: request[:custom_id],
              request: without_block_binding(batch_payload(request))
            }
          end

          # A batch row carries a body and no headers, so the binding would
          # travel without the beta it needs.
          def without_block_binding(payload)
            key = [:thinking, 'thinking'].find { |name| payload[name].is_a?(Hash) }
            return payload unless key

            payload.merge(key => payload[key].except(:block_binding, 'block_binding'))
          end

          def validate_batch_requests!(requests)
            if @config.vertexai_location.to_s == 'global'
              raise ConfigurationError, 'vertexai Anthropic batches require a regional vertexai_location'
            end

            return if requests.all? { |request| anthropic_batch_payload?(request.fetch(:payload)) }

            raise Error, 'vertexai Anthropic batch requests require Anthropic message payloads'
          end

          def anthropic_batch_payload?(payload)
            payload.key?(:messages) || payload.key?('messages')
          end

          def vertex_batch_model_path(model)
            @provider.model_path(model, publisher: 'anthropic')
          end

          def parse_vertex_batch_result(line, fallback_index)
            index = vertex_batch_result_index(line, fallback_index)
            body = vertex_batch_response(line)

            if body
              [index, parse_completion_body(body, raw: body)]
            else
              [index, nil, batch_failure(index, vertex_batch_status_message(line))]
            end
          end
        end
      end
    end
  end
end
