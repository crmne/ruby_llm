# frozen_string_literal: true

module RubyLLM
  module Protocols
    module ZAI
      # Z.ai's Web Search and Web Reader APIs. Search runs on the engine the
      # request names, billed per use; the reader's price is unpublished.
      # The search ignores its documented domain filter, so domains are
      # refused rather than sent. Dates come as ISO dates or as "Dec 16, 2026".
      class Web < WebTools
        RECENCY = { day: 'oneDay', week: 'oneWeek', month: 'oneMonth', year: 'oneYear' }.freeze
        private_constant :RECENCY

        def rejected_options(operation)
          operation == :search ? %i[domains] : super
        end

        def search_url(_payload)
          'web_search'
        end

        def search_resource(payload)
          payload[:search_engine].to_s
        end

        def render_search_payload(query, limit:, recency:, provider_options:, **)
          render_web_payload(
            { search_engine: 'search-prime', search_query: query, count: limit,
              search_recency_filter: RECENCY[recency] },
            provider_options
          )
        end

        def parse_search_response(response, model:)
          results = parse_web_sources(parse_web_body(response)['search_result'],
                                      snippet: 'content', url: 'link', date: 'publish_date')
          parse_web_search(results, response:, model:, billed: true)
        end

        def fetch_url
          'reader'
        end

        def fetch_resource
          'reader'
        end

        def parse_fetch_response(response, url:, model:)
          page = parse_web_body(response)['reader_result'] || {}
          parse_web_page(url: page['url'] || url, title: page['title'], markdown: page['content'].to_s,
                         response:, model:, billed: nil)
        end

        private

        def parse_published_on(value)
          return super unless value.is_a?(String) && value.match?(/\A[A-Z][a-z]{2} \d{1,2}, \d{4}\z/)

          Date.strptime(value, '%b %d, %Y')
        rescue Date::Error
          nil
        end
      end
    end
  end
end
