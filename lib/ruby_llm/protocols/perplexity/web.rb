# frozen_string_literal: true

module RubyLLM
  module Protocols
    module Perplexity
      # Perplexity's Search API, which returns ranked results without a
      # generated answer. Each successful request is billed at the price
      # of its search type.
      class Web < WebTools
        def search_url(_payload)
          root_url('search')
        end

        def search_resource(payload)
          (payload[:search_type] || 'web').to_s
        end

        def render_search_payload(query, limit:, domains:, recency:, provider_options:)
          render_web_payload(
            { query:, max_results: limit, search_domain_filter: domains, search_recency_filter: recency&.to_s },
            provider_options
          )
        end

        def parse_search_response(response, model:)
          results = parse_web_sources(parse_web_body(response)['results'], snippet: 'snippet')
          parse_web_search(results, response:, model:, billed: true)
        end
      end
    end
  end
end
