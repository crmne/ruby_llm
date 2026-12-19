# frozen_string_literal: true

require 'date'

module RubyLLM
  module Protocols
    # Shared parsing for the standalone web search and page fetch APIs some
    # providers offer beside chat. Each provider's subclass renders its own
    # request and reads its own response fields.
    class WebTools < Protocol
      RECENCY_DAYS = { day: 1, week: 7, month: 30, year: 365 }.freeze
      private_constant :RECENCY_DAYS

      abstract :render_search_payload, :search_url, :search_resource, :parse_search_response
      abstract :fetch_url, :fetch_resource, :parse_fetch_response

      def search(query, limit: nil, domains: nil, recency: nil, provider_options: {})
        payload = render_search_payload(query, limit:, domains:, recency:, provider_options:)
        resource = search_resource(payload)
        track_usage(:search, model_id: resource) do
          response = @connection.post search_url(payload), payload, usage: @usage_tracker
          parse_search_response(response, model: resource)
        end
      end

      def fetch(url, provider_options: {})
        resource = fetch_resource
        payload = render_fetch_payload(url, provider_options:)
        track_usage(:fetch, model_id: resource) do
          response = @connection.post fetch_url, payload, usage: @usage_tracker
          parse_fetch_response(response, url: (payload[:url] || url).to_s, model: resource)
        end
      rescue NotImplementedError
        raise Error, "#{@provider.name} doesn't support web page fetching"
      end

      def render_fetch_payload(url, provider_options:)
        render_web_payload({ url: }, provider_options)
      end

      private

      def root_url(path)
        "#{@provider.api_base.delete_suffix('/').delete_suffix('/v1')}/#{path}"
      end

      def render_web_payload(payload, provider_options)
        payload.compact.merge(provider_options.transform_keys(&:to_sym))
      end

      def render_recency_start(recency)
        (Date.today - RECENCY_DAYS.fetch(recency)).iso8601
      end

      # Reads WebSource values from +items+, taking each attribute from the
      # field the provider names for it.
      def parse_web_sources(items, snippet:, url: 'url', date: 'date')
        Array(items).map do |item|
          WebSource.new(url: item[url], title: presence(item['title']), snippet: presence(item[snippet]),
                        published_on: parse_published_on(date && item[date]))
        end
      end

      # Some of these endpoints label their JSON as HTML, so a body the
      # connection left as a String is read here.
      def parse_web_body(response)
        body = response.body
        body.is_a?(String) ? JSON.parse(body) : body
      rescue JSON::ParserError
        raise Error.new("#{@provider.name} returned a response that is not JSON", response:)
      end

      def parse_published_on(value)
        return unless value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}/)

        Date.iso8601(value[0, 10])
      rescue Date::Error
        nil
      end

      def parse_web_search(results, response:, model:, billed:)
        RubyLLM::WebSearch.new(results:, model:, provider: @provider.slug, raw: parse_web_body(response),
                               billed_requests: billed_requests(billed))
      end

      def parse_web_page(url:, title:, markdown:, response:, model:, billed:)
        RubyLLM::WebPage.new(url:, title: presence(title), markdown:, model:, provider: @provider.slug,
                             raw: parse_web_body(response), billed_requests: billed_requests(billed))
      end

      def billed_requests(billed)
        return if billed.nil?

        billed ? 1 : 0
      end

      def presence(value)
        value unless value.nil? || value.to_s.strip.empty?
      end
    end
  end
end
