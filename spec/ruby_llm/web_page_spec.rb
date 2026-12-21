# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::WebPage do
  include_context 'with configured RubyLLM'

  describe '.fetch' do
    after { RubyLLM.config.default_fetch_provider = nil }

    let(:url) { 'https://platform.kimi.ai/docs/api/overview' }
    let(:body) do
      { url:, markdown: "# API Overview\n\nDocumentation entry of the Kimi API open platform.",
        title: 'API Overview - Kimi API Open Platform' }
    end

    it 'returns the page text the provider read' do
      request = stub_request(:post, 'https://api.moonshot.ai/v1/tools/fetch').with(body: { url: })
                                                                             .to_return_json(body:)

      page = RubyLLM.fetch(url, provider: :moonshot)

      expect(page).to have_attributes(url:, title: 'API Overview - Kimi API Open Platform', model: 'fetch',
                                      markdown: "# API Overview\n\nDocumentation entry of the Kimi API open platform.")
      expect(page.tokens.search_units).to eq(1)
      expect(page.inspect).to include('model: "fetch"')
      expect(request).to have_been_requested
    end

    it 'asks for a provider when none is given or configured' do
      message = 'Pass provider: or set config.default_fetch_provider to fetch a page'

      expect(RubyLLM::Configuration.new.default_fetch_provider).to be_nil
      expect(RubyLLM.config.default_fetch_provider).to be_nil
      expect { RubyLLM.fetch(url) }.to raise_error(RubyLLM::ConfigurationError, message)
      expect { RubyLLM.context.fetch(url) }.to raise_error(RubyLLM::ConfigurationError, message)
    end

    it 'reads through the configured default provider' do
      RubyLLM.config.default_fetch_provider = 'deepseek'
      request = stub_request(:post, 'https://api.deepseek.com/v1/tools/fetch').to_return_json(body:)

      RubyLLM.fetch(url)

      expect(RubyLLM.config.default_fetch_provider).to eq(:deepseek)
      expect(request).to have_been_requested
    end

    it 'prefers an explicit provider over the configured default' do
      RubyLLM.config.default_fetch_provider = :deepseek
      request = stub_request(:post, 'https://api.moonshot.ai/v1/tools/fetch').to_return_json(body:)

      RubyLLM.fetch(url, provider: :moonshot)

      expect(request).to have_been_requested
    end

    it "uses a context's default provider, which an explicit provider overrides" do
      context = RubyLLM.context { |config| config.default_fetch_provider = :moonshot }
      moonshot = stub_request(:post, 'https://api.moonshot.ai/v1/tools/fetch').to_return_json(body:)
      deepseek = stub_request(:post, 'https://api.deepseek.com/v1/tools/fetch').to_return_json(body:)

      context.fetch(url)
      context.fetch(url, provider: :deepseek)

      expect(moonshot).to have_been_requested.once
      expect(deepseek).to have_been_requested.once
    end

    it 'asks for a provider when the default is cleared' do
      RubyLLM.config.default_fetch_provider = :deepseek
      context = RubyLLM.context { |config| config.default_fetch_provider = nil }

      expect { context.fetch(url) }
        .to raise_error(RubyLLM::ConfigurationError, /Pass provider: or set config.default_fetch_provider/)
    end

    it 'records the fetch on the usage ledger' do
      instrumenter = CaptureInstrumenter.new
      context = RubyLLM.context { |config| config.instrumenter = instrumenter }
      stub_request(:post, 'https://api.moonshot.ai/v1/tools/fetch').to_return_json(body:)

      context.fetch(URI(url), provider: :moonshot)

      usage = instrumenter.events.find { |name, _| name == 'usage.ruby_llm' }.last
      expect(usage).to include(operation: :fetch, provider: 'moonshot', model: 'fetch', status: :succeeded)
    end

    it 'rejects an empty address before any request' do
      expect { RubyLLM.fetch('', provider: :moonshot) }.to raise_error(ArgumentError, /requires a URL/)
    end

    it 'names an unknown provider' do
      expect { RubyLLM.fetch(url, provider: :nope) }.to raise_error(RubyLLM::Error, /nope/)
    end

    it 'raises clearly for providers that cannot fetch pages' do
      expect { RubyLLM.fetch(url, provider: :perplexity) }
        .to raise_error(RubyLLM::Error, "Perplexity doesn't support web page fetching")
    end
  end

  describe 'live fetches', :live do
    { deepseek: 'DEEPSEEK_API_KEY', moonshot: 'MOONSHOT_API_KEY', zai: 'ZAI_API_KEY',
      ollama_cloud: 'OLLAMA_CLOUD_API_KEY' }.each do |provider, key|
      it "reads a page through #{provider}" do
        skip_without_cassette_or_key(key)

        page = RubyLLM.fetch('https://www.ruby-lang.org/en/about/', provider:)

        expect(page.markdown).to include('Ruby')
        expect(page.url).to start_with('https://www.ruby-lang.org/')
      end
    end
  end
end
