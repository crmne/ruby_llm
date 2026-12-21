# Web Search and Fetch

<p class="fs-6 fw-300">Search the web and read pages through a provider, with ranked results and no generated answer</p>

After reading this guide, you will know:

* How to choose the provider that searches and fetches.
* How to search the web with `RubyLLM.search` and read the ranked results.
* How to narrow a search by result count, domain, and recency.
* How to read a page's text with `RubyLLM.fetch`.
* How to give any chat model web access with two small tools.
* How to track what searches and fetches cost.

## Choosing a Provider

Search and fetch run on a provider's own endpoint, not on a model, so you choose a provider instead of a model. Perplexity, DeepSeek, Moonshot, Z.ai, and Ollama Cloud search the web, and all of them but Perplexity read pages, each with the API key you already configured for chat.

RubyLLM has no built-in default provider for either. Set the ones your application uses once, in your initializer:

```ruby
# config/initializers/ruby_llm.rb
RubyLLM.configure do |config|
  config.default_search_provider = :perplexity # RubyLLM.search
  config.default_fetch_provider = :deepseek    # RubyLLM.fetch
end
```

Search and fetch have separate settings because not every provider offers both. The examples in this guide assume this configuration.

Pass `provider:` to pick the provider for one call:

```ruby
RubyLLM.search("Ruby 4.0 release notes", provider: :moonshot)
RubyLLM.fetch("https://www.ruby-lang.org/en/about/", provider: :zai)
```

Without a configured default or a `provider:`, both raise `RubyLLM::ConfigurationError`. A [context](configuration.md#giving-part-of-your-application-its-own-settings) can carry its own defaults, and `context.search` and `context.fetch` use them.

## Searching the Web

With a search provider configured, `RubyLLM.search` sends a query to a provider's search API and returns the pages it found, best match first. No model writes an answer, so you get the sources themselves:

```ruby
search = RubyLLM.search("Ruby 4.0 release notes")

search.results.first.title   # => "Ruby 4.0.0 Released"
search.results.first.url     # => "https://www.ruby-lang.org/en/news/2025/12/25/ruby-4-0-0-released/"
search.results.first.snippet # => "We are pleased to announce the release of Ruby 4.0.0..."
```

Each result is a `RubyLLM::WebSource`, the same value a hosted search inside a chat returns on `response.web_sources`:

```ruby
result = search.results.first

result.url          # => "https://www.ruby-lang.org/en/news/2025/12/25/ruby-4-0-0-released/"
result.title        # => "Ruby 4.0.0 Released"
result.snippet      # => the passage the provider picked for your query
result.published_on # => #<Date: 2025-12-25>, or nil when the provider doesn't say
```

## Narrowing a Search

Three options work across providers:

```ruby
RubyLLM.search("solid queue recurring jobs",
               limit: 5,
               domains: ["github.com", "rubyonrails.org"],
               recency: :month)
```

`limit:` caps how many results come back. `domains:` keeps results to the sites you list. `recency:` keeps results published within the last `:day`, `:week`, `:month`, or `:year`.

Not every search API can filter. Ollama Cloud takes neither `domains:` nor `recency:`, and Z.ai takes no `domains:`. RubyLLM raises `ArgumentError` when you pass one to a provider that can't apply it, rather than returning unfiltered results you'd mistake for filtered ones. Moonshot applies filters through its Web Search Pro endpoint, which it bills separately from basic search.

For anything else, pass the provider's own parameters with `provider_options:`:

```ruby
RubyLLM.search("rails 8.2", provider: :perplexity, provider_options: { search_type: "fast" })
RubyLLM.search("rails 8.2", provider: :deepseek, provider_options: { need_content: true })
```

## Reading a Page

`RubyLLM.fetch` asks the configured fetch provider to read a page and returns its main content as Markdown:

```ruby
page = RubyLLM.fetch("https://www.ruby-lang.org/en/about/")

page.title    # => "About Ruby | Ruby"
page.markdown # => "# About Ruby\n\nWondering why Ruby is so popular?..."
```

The provider requests the page from its own servers, so your application never opens a connection to the address it was given. That matters when the address comes from a model or a user.

`fetch` reads public web pages. To read back a file you uploaded to a provider, use [`RubyLLM.download`](../core-features/files.md).

## Giving a Chat Web Access

Many models can search on their own through [provider tools](../tools/provider-tools.md). For a model that can't, or to choose which search API every model uses, wrap `search` and `fetch` in two tools:

```ruby
class SearchWeb < RubyLLM::Tool
  description "Searches the web and returns the most relevant pages"
  parameter :query, description: "What to search for"

  def execute(query:)
    pages = RubyLLM.search(query, limit: 5).results
    return "No results for #{query}" if pages.empty?

    RubyLLM::SearchResults.new(
      *pages.map { |page| { title: page.title || page.url, url: page.url, text: page.snippet.to_s } }
    )
  end
end

class ReadPage < RubyLLM::Tool
  description "Reads the text of a web page"
  parameter :url, description: "The address of the page"

  def execute(url:)
    RubyLLM.fetch(url).markdown
  end
end

response = RubyLLM.chat(model: "<%= site.models.anthropic_current %>")
  .with_tools(SearchWeb, ReadPage)
  .with_citations
  .ask "What changed in the latest Ruby release? Cite your sources."
```

Returning `RubyLLM::SearchResults` lets Claude and Cohere models cite the pages they used, and the citations come back on `response.citations`. Other models receive the results as JSON text and can still name the links in their answer, but `response.citations` stays empty. See [Citations](../core-features/citations.md) for which providers cite tool results.

Each tool call is a separate search or fetch with its own usage, so a chat that searches five times records five searches.

## Cost and Usage

Searches and fetches report usage like chat: every request emits a `usage.ruby_llm` event, and a Rails application with RubyLLM's `ruby_llm_usages` table writes a row for each. An application installed on 2.2, or that already ran the 2.2 upgrade, needs one more migration before those rows can be written; see [Upgrading](../reference/upgrading.md#searches-and-fetches-write-usage-rows). Providers bill searches and fetches per request, so RubyLLM counts each billed request as one search unit:

```ruby
search = RubyLLM.search("ruby", provider: :perplexity)

search.tokens.search_units # => 1
search.model               # => "web"
```

`model` names the provider resource that ran the request, such as Perplexity's search type or Z.ai's search engine, because there is no model. DeepSeek and Moonshot bill only requests that return results or page content, so an empty search counts zero units. Ollama Cloud counts searches against your plan, and Z.ai doesn't publish a reader price, so those stay `nil`.

The model registry carries no prices for these resources. Set the price you pay with `config.price` under each result's `model`, in US dollars per million units, and `cost` uses it. Searches and fetches run on different resources, so price both, for example `search` and `fetch` on DeepSeek:

```ruby
RubyLLM.configure do |config|
  config.price "web", provider: :perplexity, search_units: { standard: { input_per_million: 5_000 } }
  config.price "search", provider: :deepseek, search_units: { standard: { input_per_million: 750 } }
  config.price "fetch", provider: :deepseek, search_units: { standard: { input_per_million: 750 } }
end

RubyLLM.search("ruby", provider: :perplexity).cost.total # => 0.005
```

Without a price, `cost.total` is `nil`. See [Tokens and Costs](../core-features/cost-and-usage-tracking.md) for the ledger.

## Next Steps

* [Tools](tools.md) - write the tools that give a chat web access.
* [Citations](../core-features/citations.md) - read what an answer cites.
* [RAG](../advanced/rag.md) - search your own documents instead of the web.
