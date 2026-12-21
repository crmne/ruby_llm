# frozen_string_literal: true

module RubyLLM
  module Protocols
    module Ollama
      # Ollama's hosted web search and web fetch APIs on ollama.com. They
      # take no domain or date filters, and usage counts against the
      # account's plan rather than a per-request price.
      class Web < WebTools
        def rejected_options(operation)
          operation == :search ? %i[domains recency] : super
        end

        def search_url(_payload)
          root_url('api/web_search')
        end

        def search_resource(_payload)
          'web_search'
        end

        def render_search_payload(query, limit:, provider_options:, **)
          render_web_payload({ query:, max_results: limit }, provider_options)
        end

        def parse_search_response(response, model:)
          results = parse_web_sources(parse_web_body(response)['results'], snippet: 'content', date: nil)
          parse_web_search(results, response:, model:, billed: nil)
        end

        def fetch_url
          root_url('api/web_fetch')
        end

        def fetch_resource
          'web_fetch'
        end

        def parse_fetch_response(response, url:, model:)
          data = parse_web_body(response)
          parse_web_page(url:, title: data['title'], markdown: data['content'].to_s, response:, model:, billed: nil)
        end
      end
    end
  end
end
