# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Responses
      # OpenAI file-backed Batch API for Responses requests.
      module Batches
        include Protocols::OpenAI::Batches

        private

        def batch_endpoint
          '/v1/responses'
        end

        def validate_batch_requests!(requests)
          return if requests.all? { |request| responses_payload?(request.fetch(:payload)) }

          raise Error, "#{@provider.slug} batch requests require responses payloads"
        end

        def responses_payload?(payload)
          payload.key?(:input) || payload.key?('input')
        end

        def parse_batch_completion_response(body)
          tools = yield || {}
          @computer_driver = RubyLLM::Computer.from_tools(tools)
          route_native_tool_calls(parse_completion_body(body, raw: body), tools)
        end
      end
    end
  end
end
