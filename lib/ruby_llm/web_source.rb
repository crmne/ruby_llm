# frozen_string_literal: true

module RubyLLM
  # A WebSource is a page a web search returned. They appear on
  # Message#web_sources for a hosted search inside a chat, and on
  # WebSearch#results for RubyLLM.search, normalized across providers. A
  # Citation is different: it links a span of the answer to what supports
  # it, so a search usually has more sources than citations.
  #
  #   response = chat.with_provider_tools(:web_search).ask "What changed in Ruby 4.0?"
  #   response.web_sources.map(&:url) # => ["https://www.ruby-lang.org/en/news/", ...]
  #
  # An address here comes from the outside world. See Message#web_sources
  # before treating one as safe to open.
  #
  class WebSource
    include Support::Inspectable

    # The address the provider reports for the page.
    attr_reader :url

    # The title the provider reports for the page, or +nil+.
    attr_reader :title

    # The passage of the page the provider chose as relevant to the query,
    # or +nil+. RubyLLM.search fills it; a hosted search inside a chat
    # usually reports none.
    attr_reader :snippet

    # The Date the provider reports the page was published, or +nil+.
    attr_reader :published_on

    def initialize(url:, title: nil, snippet: nil, published_on: nil) # :nodoc:
      @url = url
      @title = title
      @snippet = snippet
      @published_on = published_on
    end

    # Returns the source as a Hash with symbol keys, omitting what the
    # provider did not report.
    def to_h
      { url: url, title: title, snippet: snippet, published_on: published_on }.compact
    end

    def inspect_attributes # :nodoc:
      { url: url, title: title }
    end
  end
end
