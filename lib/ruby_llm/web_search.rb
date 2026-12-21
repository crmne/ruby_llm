# frozen_string_literal: true

module RubyLLM
  # A WebSearch is the ranked list of pages a provider's search API
  # returned for a query, with no generated answer. RubyLLM.search returns
  # one:
  #
  #   search = RubyLLM.search("Ruby 4.0 release notes", provider: :perplexity)
  #   search.results.first.title   # => "Ruby 4.0.0 Released"
  #   search.results.first.url     # => "https://www.ruby-lang.org/en/news/..."
  #   search.results.first.snippet # => "We are pleased to announce..."
  #
  class WebSearch
    include Support::Inspectable
    include Accounting::BilledRequests

    RECENCIES = %i[day week month year].freeze # :nodoc:

    # The pages the search returned, best match first, as an array of
    # WebSource.
    attr_reader :results

    # The provider resource that ran the search, such as its search
    # endpoint or engine, as a String. Usage rows record it as their model.
    attr_reader :model

    # The raw provider response body.
    attr_reader :raw

    def initialize(results:, model:, provider:, raw: nil, billed_requests: nil) # :nodoc:
      @results = results
      @model = model
      @provider = provider
      @raw = raw
      @billed_requests = billed_requests
    end

    # Returns the usage across every provider attempt, with one search
    # unit for each request the provider bills, or +nil+ units when its
    # pricing is not per request.
    def tokens
      billed_tokens
    end

    # Returns the search cost, priced through Configuration#price under the
    # #model resource. Returns a Cost whose +total+ is +nil+ without a price.
    def cost
      billed_cost
    end

    def inspect_attributes # :nodoc:
      { model: model, results: results.length }
    end

    # Searches the web for +query+ and returns a WebSearch. Most code calls
    # this through RubyLLM.search. +provider:+ picks the provider whose
    # search API runs the query, and defaults to the configured
    # +default_search_provider+. RubyLLM ships no default provider.
    #
    # +limit:+ caps how many results come back. +domains:+ keeps results to
    # the given domains, such as <tt>["ruby-lang.org"]</tt>. +recency:+
    # keeps results published within the last +:day+, +:week+, +:month+,
    # or +:year+. A provider that cannot express one of these raises
    # ArgumentError rather than ignoring it. +provider_options:+ merges
    # options into the request in the provider's vocabulary. +context:+
    # supplies a Context whose configuration replaces the global one, and
    # +metadata:+ is included in the instrumentation payload. +owner:+
    # attributes the usage to a record, such as a user, and wins over
    # RubyLLM.with_owner.
    #
    #   RubyLLM.search "rails 8.2 solid cable", provider: :perplexity, limit: 5
    #   RubyLLM.search "ruby releases", provider: :moonshot, domains: ["ruby-lang.org"], recency: :month
    #
    # Raises RubyLLM::ConfigurationError without a provider, and
    # RubyLLM::Error when the provider has no search API.
    def self.search(query,
                    provider: nil,
                    limit: nil,
                    domains: nil,
                    recency: nil,
                    context: nil,
                    provider_options: {},
                    metadata: nil,
                    owner: nil)
      raise ArgumentError, 'Search requires a nonempty query' unless query.is_a?(String) && !query.strip.empty?
      unless recency.nil? || RECENCIES.include?(recency)
        raise ArgumentError, "recency must be one of #{RECENCIES.map(&:inspect).join(', ')}"
      end

      provider = resolve_provider(provider, context)
      domains = Array(domains).map(&:to_s)
      domains = nil if domains.empty?
      Accounting::Operation.new(
        'search', nil, operation: :search, category: :search_units, provider:, context:, owner:
      ).run(query:, limit:, domains:, recency:, provider_options:, metadata:) do |provider_instance, _model|
        provider_instance.search(query, limit:, domains:, recency:, provider_options:)
      end
    end

    def self.resolve_provider(provider, context)
      provider ||= (context&.config || RubyLLM.config).default_search_provider
      raise ConfigurationError, 'Pass provider: or set config.default_search_provider to search the web' unless provider

      Provider.resolve!(provider)
      provider
    end
    private_class_method :resolve_provider
  end
end
