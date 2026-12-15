# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::Perplexity do
  let(:config) do
    RubyLLM::Configuration.new.tap { |configuration| configuration.perplexity_api_key = 'test' }
  end
  let(:provider) { described_class.new(config) }

  describe '#headers' do
    it 'sends X-Pplx-Integration for the official Perplexity host' do
      expect(provider.headers['X-Pplx-Integration']).to eq('ruby-llm')
    end

    it 'matches the official Perplexity host case-insensitively' do
      config.perplexity_api_base = 'https://API.PERPLEXITY.AI'

      expect(provider.headers['X-Pplx-Integration']).to eq('ruby-llm')
    end

    it 'recognizes the fully qualified host with a final dot' do
      config.perplexity_api_base = 'https://api.perplexity.ai.'

      expect(provider.headers['X-Pplx-Integration']).to eq('ruby-llm')
    end

    it 'omits X-Pplx-Integration for a custom proxy host' do
      config.perplexity_api_base = 'https://proxy.example.com'

      expect(provider.headers).not_to have_key('X-Pplx-Integration')
    end

    it 'omits X-Pplx-Integration for an invalid api_base URI' do
      allow(provider).to receive(:api_base).and_return('http://[::1')

      expect(provider.headers).not_to have_key('X-Pplx-Integration')
    end
  end
end
