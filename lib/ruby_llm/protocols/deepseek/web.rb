# frozen_string_literal: true

module RubyLLM
  module Protocols
    module DeepSeek
      # DeepSeek's Search and Fetch APIs. Search filters by domain and date
      # through operators in the query. Only a request that returns results
      # or page content is billed.
      class Web < WebTools
        def search_url(_payload)
          root_url('v1/tools/search')
        end

        def search_resource(_payload)
          'search'
        end

        def render_search_payload(query, limit:, domains:, recency:, provider_options:)
          render_web_payload({ query: render_search_query(query, domains, recency), count: limit }, provider_options)
        end

        def parse_search_response(response, model:)
          results = parse_web_sources(parse_web_body(response)['results'], snippet: 'snippet')
          parse_web_search(results, response:, model:, billed: results.any?)
        end

        def fetch_url
          root_url('v1/tools/fetch')
        end

        def fetch_resource
          'fetch'
        end

        def parse_fetch_response(response, url:, model:)
          data = parse_web_body(response)
          markdown = data['content'].to_s
          parse_web_page(url:, title: data['title'], markdown:, response:, model:, billed: !markdown.strip.empty?)
        end

        private

        def render_search_query(query, domains, recency)
          terms = [query]
          terms << domains.map { |domain| "site:#{domain}" }.join(' OR ') if domains
          terms << "after:#{render_recency_start(recency)}" if recency
          terms.join(' ')
        end
      end
    end
  end
end
