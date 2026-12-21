# frozen_string_literal: true

module RubyLLM
  # A WebPage is the readable text of a page a provider fetched for you.
  # RubyLLM.fetch returns one:
  #
  #   page = RubyLLM.fetch("https://www.ruby-lang.org/en/news/", provider: :deepseek)
  #   page.title    # => "News"
  #   page.markdown # => "# News\n\n..."
  #
  # The provider requests the page from its own servers, so your
  # application never connects to the address.
  class WebPage
    include Support::Inspectable
    include Accounting::BilledRequests

    # The address of the page.
    attr_reader :url

    # The page title, or +nil+ when the provider reports none.
    attr_reader :title

    # The page's main content as Markdown.
    attr_reader :markdown

    # The provider resource that read the page, such as its fetch
    # endpoint, as a String. Usage rows record it as their model.
    attr_reader :model

    # The raw provider response body.
    attr_reader :raw

    def initialize(url:, title:, markdown:, model:, provider:, raw: nil, billed_requests: nil) # :nodoc:
      @url = url
      @title = title
      @markdown = markdown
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

    # Returns the fetch cost, priced through Configuration#price under the
    # #model resource. Returns a Cost whose +total+ is +nil+ without a price.
    def cost
      billed_cost
    end

    def inspect_attributes # :nodoc:
      { url: url, model: model }
    end

    # Reads the page at +url+ and returns a WebPage. Most code calls this
    # through RubyLLM.fetch. +provider:+ picks the provider that reads the
    # page, and defaults to the configured +default_fetch_provider+.
    # RubyLLM ships no default provider.
    # +provider_options:+ merges options into the request in the
    # provider's vocabulary.
    # +context:+ supplies a Context whose configuration replaces the global
    # one, and +metadata:+ is included in the instrumentation payload.
    # +owner:+ attributes the usage to a record, such as a user, and wins
    # over RubyLLM.with_owner.
    #
    #   RubyLLM.fetch "https://guides.rubyonrails.org/", provider: :moonshot
    #
    # Raises RubyLLM::ConfigurationError without a provider, and
    # RubyLLM::Error when the provider cannot fetch pages.
    def self.fetch(url, provider: nil, context: nil, provider_options: {}, metadata: nil, owner: nil)
      url = url.to_s
      raise ArgumentError, 'Fetch requires a URL' if url.strip.empty?

      provider ||= (context&.config || RubyLLM.config).default_fetch_provider
      raise ConfigurationError, 'Pass provider: or set config.default_fetch_provider to fetch a page' unless provider

      Provider.resolve!(provider)

      Accounting::Operation.new(
        'fetch', nil, operation: :fetch, category: :search_units, provider:, context:, owner:
      ).run(url:, provider_options:, metadata:) do |provider_instance, _model|
        provider_instance.fetch(url, provider_options:)
      end
    end
  end
end
