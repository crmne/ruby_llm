# frozen_string_literal: true

module RubyLLM
  module Protocols
    module Moonshot
      # Kimi's web search and URL fetch tools. Only Web Search Pro filters
      # by site and date, so a search with filters goes there. Only a
      # request that returns results or page content is billed.
      class Web < WebTools
        def search_url(payload)
          "tools/#{search_resource(payload)}"
        end

        def search_resource(payload)
          payload.key?(:sites) || payload.key?(:time_window) ? 'search_pro' : 'search'
        end

        def render_search_payload(query, limit:, domains:, recency:, provider_options:)
          time_window = { start: render_recency_start(recency) } if recency
          render_web_payload({ text_query: query, limit:, sites: domains, time_window: }, provider_options)
        end

        def parse_search_response(response, model:)
          results = parse_web_sources(parse_web_body(response)['search_results'], snippet: 'snippet')
          parse_web_search(results, response:, model:, billed: results.any?)
        end

        def fetch_url
          'tools/fetch'
        end

        def fetch_resource
          'fetch'
        end

        def parse_fetch_response(response, url:, model:)
          data = parse_web_body(response)
          markdown = data['markdown'].to_s
          parse_web_page(url: data['url'] || url, title: data['title'], markdown:, response:, model:,
                         billed: !markdown.strip.empty?)
        end
      end
    end
  end
end
