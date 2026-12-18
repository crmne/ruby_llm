# frozen_string_literal: true

module RubyLLM
  module Providers
    # ChatGPT plan usage through Sign in with ChatGPT. The app supplies
    # a plan-authorized access token on a separate context for each user.
    class ChatGPT < Provider
      # Plan requests always stream, even when the caller wants one answer.
      class Responses < Protocols::Responses
        def complete(*, **, &block)
          super(*, **, &block || proc {})
        end

        def complete_request(payload, ...)
          super(payload.except('store', 'stream').merge(store: false, stream: true), ...)
        end

        def build_chunk(data)
          return super unless data['type'] == 'response.incomplete'

          @usage_tracker.observe(build_final_chunk(data))
          raise Error, 'ChatGPT returned an incomplete response'
        end

        def parse_list_models_response(response, slug)
          response.body.fetch('models').filter_map do |entry|
            next unless entry['visibility'] == 'list'

            Model.new(id: entry.fetch('slug'), name: entry.fetch('display_name'), provider: slug)
          end
        end
      end

      protocol :responses, Responses

      def api_base
        'https://api.openai.com/v1'
      end

      def headers
        { 'Authorization' => "Bearer #{@config.chatgpt_token}" }
      end

      class << self
        def configuration_options
          %i[chatgpt_token]
        end

        def configuration_requirements
          configuration_options
        end

        def assume_models_exist?
          true
        end
      end
    end
  end
end
