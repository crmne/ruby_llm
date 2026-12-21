# What's New in 2.3

<p class="fs-6 fw-300">RubyLLM 2.3 searches the web and reads pages through your providers, with ranked results and no generated answer.</p>

After reading this guide, you will know:

* How to search the web and read pages without a chat.
* How to give any chat model web access.

For everything that arrived in 2.2, see [What's New in 2.2](whats-new-in-2-2.md).

## Web Search and Fetch

`RubyLLM.search` returns the pages a provider's search API found, best match first, and `RubyLLM.fetch` returns a page's text as Markdown. Neither asks a model to write an answer:

```ruby
search = RubyLLM.search("Ruby 4.0 release notes", provider: :perplexity, limit: 5, recency: :month)
search.results.first.url # => "https://www.ruby-lang.org/en/news/2025/12/25/ruby-4-0-0-released/"

page = RubyLLM.fetch(search.results.first.url, provider: :deepseek)
page.markdown # => "# Ruby 4.0.0 Released\n\n..."
```

Search works on Perplexity, DeepSeek, Moonshot, Z.ai, and Ollama Cloud, and fetch on all of them but Perplexity, with the keys you already configured. Pass `provider:` on each call, or set `config.default_search_provider` and `config.default_fetch_provider` once and leave it out. RubyLLM has no built-in default for either. The provider reads the page, so your application never connects to the address. Results are the same `RubyLLM::WebSource` values a hosted search returns inside a chat, now with a `snippet` and a `published_on` date.

Wrap both in two small tools and any chat model can search, read, and cite the web, including models without a hosted search tool. Each search and fetch writes its own row in the usage ledger. See [Web Search and Fetch](../getting-started/web-search.md).
