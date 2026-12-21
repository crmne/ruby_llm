# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Perplexity::Web do
  include_context 'with configured RubyLLM'

  it 'sends the shared filters in the Search API vocabulary' do
    request = stub_request(:post, 'https://api.perplexity.ai/search').with(
      body: { query: 'ruby', max_results: 5, search_domain_filter: ['ruby-lang.org'],
              search_recency_filter: 'month' }
    ).to_return_json(body: { id: 'search-1', results: [] })

    RubyLLM.search('ruby', provider: :perplexity, limit: 5, domains: 'ruby-lang.org', recency: :month)

    expect(request).to have_been_requested
  end

  it 'records Fast Search under its own search type' do
    stub_request(:post, 'https://api.perplexity.ai/search')
      .with(body: { query: 'ruby', search_type: 'fast' }).to_return_json(body: { id: 'search-1', results: [] })

    search = RubyLLM.search('ruby', provider: :perplexity, provider_options: { 'search_type' => 'fast' })

    expect(search.model).to eq('fast')
  end
end
