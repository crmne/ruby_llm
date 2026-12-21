# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::WebSearch do
  include_context 'with configured RubyLLM'

  describe '.search' do
    after { RubyLLM.config.default_search_provider = nil }

    let(:endpoint) { 'https://api.perplexity.ai/search' }
    let(:body) do
      { id: 'search-1',
        results: [{ last_updated: '2026-12-08', title: 'Ruby Releases',
                    url: 'http://www.ruby-lang.org/en/downloads/releases/',
                    snippet: "Ruby Releases | Ruby\n### Install\nRecent News (RSS)" },
                  { last_updated: '2026-12-09', title: 'Recent News | Ruby', url: 'https://www.ruby-lang.org/en/news/',
                    snippet: "Recent News | Ruby\n### News\nRecent News (RSS)" }] }
    end

    it 'returns the ranked pages as web sources' do
      stub_request(:post, endpoint).to_return_json(body:)

      search = RubyLLM.search('ruby releases', provider: :perplexity)

      expect(search.results.map(&:title)).to eq(['Ruby Releases', 'Recent News | Ruby'])
      expect(search.results.first).to have_attributes(
        url: 'http://www.ruby-lang.org/en/downloads/releases/',
        snippet: "Ruby Releases | Ruby\n### Install\nRecent News (RSS)",
        published_on: nil
      )
      expect(search.results.first.to_h).to eq(url: 'http://www.ruby-lang.org/en/downloads/releases/',
                                              title: 'Ruby Releases',
                                              snippet: "Ruby Releases | Ruby\n### Install\nRecent News (RSS)")
      expect(search.model).to eq('web')
      expect(search.raw['id']).to eq('search-1')
      expect(search.inspect).to include('results: 2')
    end

    it 'asks for a provider when none is given or configured' do
      message = 'Pass provider: or set config.default_search_provider to search the web'

      expect(RubyLLM::Configuration.new.default_search_provider).to be_nil
      expect(RubyLLM.config.default_search_provider).to be_nil
      expect { RubyLLM.search('ruby') }.to raise_error(RubyLLM::ConfigurationError, message)
      expect { RubyLLM.context.search('ruby') }.to raise_error(RubyLLM::ConfigurationError, message)
    end

    it 'searches through the configured default provider' do
      RubyLLM.config.default_search_provider = 'perplexity'
      request = stub_request(:post, endpoint).to_return_json(body:)

      search = RubyLLM.search('ruby releases')

      expect(RubyLLM.config.default_search_provider).to eq(:perplexity)
      expect(search.results.length).to eq(2)
      expect(request).to have_been_requested
    end

    it 'prefers an explicit provider over the configured default' do
      RubyLLM.config.default_search_provider = :perplexity
      request = stub_request(:post, 'https://ollama.com/api/web_search').to_return_json(body: { results: [] })

      RubyLLM.search('ruby', provider: :ollama_cloud)

      expect(request).to have_been_requested
    end

    it "uses a context's default provider" do
      context = RubyLLM.context { |config| config.default_search_provider = 'ollama_cloud' }
      request = stub_request(:post, 'https://ollama.com/api/web_search').to_return_json(body: { results: [] })

      context.search('ruby')

      expect(context.config.default_search_provider).to eq(:ollama_cloud)
      expect(request).to have_been_requested
    end

    it 'asks for a provider when the default is cleared' do
      RubyLLM.config.default_search_provider = :perplexity
      context = RubyLLM.context { |config| config.default_search_provider = nil }

      expect { context.search('ruby') }
        .to raise_error(RubyLLM::ConfigurationError, /Pass provider: or set config.default_search_provider/)
    end

    it 'records one billed search unit under the search resource, priced when configured' do
      RubyLLM.config.price 'web', provider: :perplexity, search_units: { standard: { input_per_million: 5000 } }
      instrumenter = CaptureInstrumenter.new
      context = RubyLLM.context { |config| config.instrumenter = instrumenter }
      stub_request(:post, endpoint).to_return_json(body:)

      search = context.search('ruby releases', provider: :perplexity, owner: 'user-1')

      expect(search.tokens.search_units).to eq(1)
      expect(search.cost.total).to be_within(1e-9).of(0.005)
      usage = instrumenter.events.find { |name, _| name == 'usage.ruby_llm' }.last
      expect(usage).to include(operation: :search, provider: 'perplexity', model: 'web', status: :succeeded,
                               owner: 'user-1')
      event = instrumenter.events.find { |name, _| name == 'search.ruby_llm' }.last
      expect(event).to include(query: 'ruby releases', response_model: 'web')
    end

    it 'reports the whole ledger after a retry, leaving the cost unknown when an attempt may have billed' do
      RubyLLM.config.price 'web', provider: :perplexity, search_units: { standard: { input_per_million: 5000 } }
      context = RubyLLM.context { |config| config.max_retries = 1 }
      stub_request(:post, endpoint).to_return(status: 502).then.to_return_json(body:)

      search = context.search('ruby releases', provider: :perplexity)

      expect(search.ruby_llm_usage_entries.map(&:status)).to eq(%i[failed succeeded])
      expect(search.tokens.search_units).to eq(1)
      expect(search.cost.total).to be_nil
    end

    it 'leaves the cost unknown without a configured price' do
      stub_request(:post, endpoint).to_return_json(body:)

      search = RubyLLM.search('ruby releases', provider: :perplexity)

      expect(search.tokens.search_units).to eq(1)
      expect(search.cost.total).to be_nil
    end

    it 'rejects an empty query and an unknown recency before any request' do
      expect { RubyLLM.search(' ', provider: :perplexity) }.to raise_error(ArgumentError, /nonempty query/)
      expect { RubyLLM.search('ruby', provider: :perplexity, recency: :decade) }
        .to raise_error(ArgumentError, /recency must be one of :day, :week, :month, :year/)
    end

    it 'names an unknown provider' do
      expect { RubyLLM.search('ruby', provider: :nope) }.to raise_error(RubyLLM::Error, /nope/)
    end

    it 'raises clearly for providers without a search API' do
      expect { RubyLLM.search('ruby', provider: :anthropic) }
        .to raise_error(RubyLLM::Error, "Anthropic doesn't support web search")
      expect { RubyLLM.search('ruby', provider: :bedrock) }
        .to raise_error(RubyLLM::Error, "Bedrock doesn't support web search")
    end

    it 'needs no model, while Bedrock still needs one for everything but guardrails' do
      expect(RubyLLM::Providers::Bedrock.model_required?(operation: :search)).to be(false)
      expect(RubyLLM::Providers::Bedrock.model_required?(operation: :moderate)).to be(false)
      expect(RubyLLM::Providers::Bedrock.model_required?(operation: :rerank)).to be(true)
    end

    it 'refuses filters a provider cannot express rather than dropping them' do
      expect { RubyLLM.search('ruby', provider: :ollama_cloud, domains: 'ruby-lang.org') }
        .to raise_error(ArgumentError, /does not accept domains/)
    end

    it 'treats an empty domain list as no filter' do
      request = stub_request(:post, 'https://ollama.com/api/web_search')
                .with(body: { query: 'ruby' }).to_return_json(body: { results: [] })

      RubyLLM.search('ruby', provider: :ollama_cloud, domains: [])

      expect(request).to have_been_requested
    end
  end

  describe 'live searches', :live do
    {
      perplexity: 'PERPLEXITY_API_KEY',
      deepseek: 'DEEPSEEK_API_KEY',
      moonshot: 'MOONSHOT_API_KEY',
      zai: 'ZAI_API_KEY',
      ollama_cloud: 'OLLAMA_CLOUD_API_KEY'
    }.each do |provider, key|
      it "returns ranked pages from #{provider}" do
        skip_without_cassette_or_key(key)

        search = RubyLLM.search('Ruby programming language official site', provider:, limit: 3)

        expect(search.results).not_to be_empty
        expect(search.results.length).to be <= 3
        expect(search.results).to all(have_attributes(url: start_with('http')))
        expect(search.results.first.title).to be_a(String)
        expect(search.results.first.snippet).to be_a(String)
      end
    end

    { perplexity: 'PERPLEXITY_API_KEY', deepseek: 'DEEPSEEK_API_KEY',
      moonshot: 'MOONSHOT_API_KEY' }.each do |provider, key|
      it "keeps #{provider} results to the requested domain" do
        skip_without_cassette_or_key(key)

        search = RubyLLM.search('Ruby release', provider:, limit: 3, domains: ['ruby-lang.org'], recency: :year)

        expect(search.results).not_to be_empty
        expect(search.results.map { |result| URI(result.url).host }).to all(end_with('ruby-lang.org'))
      end
    end
  end
end
