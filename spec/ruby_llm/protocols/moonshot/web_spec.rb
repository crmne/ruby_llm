# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Moonshot::Web do
  include_context 'with configured RubyLLM'

  let(:result) do
    { authority: 'UK', date: '2026-11-18', icon: 'https://kimi-web-img.kimi.ai/prod-data/icon-cache-img/www.ruby-lang.org',
      mime: '', site_name: 'Ruby Programming Language',
      snippet: 'Ruby 3.4.13 has been released. This release includes security fixes.',
      title: 'Ruby 3.4.13 Released', url: 'https://www.ruby-lang.org/en/news/2026/11/18/ruby-3-4-13-released/' }
  end

  it 'searches through Web Search Basic without filters' do
    request = stub_request(:post, 'https://api.moonshot.ai/v1/tools/search')
              .with(body: { text_query: 'Ruby release', limit: 5 })
              .to_return_json(body: { search_results: [result, result.merge(date: '')] })

    search = RubyLLM.search('Ruby release', provider: :moonshot, limit: 5)

    expect(request).to have_been_requested
    expect(search.model).to eq('search')
    expect(search.results.first).to have_attributes(title: 'Ruby 3.4.13 Released', published_on: Date.new(2026, 11, 18),
                                                    snippet: start_with('Ruby 3.4.13 has been released.'))
    expect(search.results.last.published_on).to be_nil
    expect(search.tokens.search_units).to eq(1)
  end

  it 'moves to Web Search Pro for site and date filters' do
    allow(Date).to receive(:today).and_return(Date.new(2026, 12, 18))
    request = stub_request(:post, 'https://api.moonshot.ai/v1/tools/search_pro').with(
      body: { text_query: 'Kimi', sites: ['platform.kimi.ai'], time_window: { start: '2026-12-11' } }
    ).to_return_json(body: { search_results: [] })

    search = RubyLLM.search('Kimi', provider: :moonshot, domains: 'platform.kimi.ai', recency: :week)

    expect(request).to have_been_requested
    expect(search.model).to eq('search_pro')
    expect(search.tokens.search_units).to eq(0)
  end

  it 'moves to Web Search Pro for a site filter alone' do
    request = stub_request(:post, 'https://api.moonshot.ai/v1/tools/search_pro')
              .with(body: { text_query: 'Kimi', sites: ['platform.kimi.ai'] })
              .to_return_json(body: { search_results: [] })

    search = RubyLLM.search('Kimi', provider: :moonshot, domains: 'platform.kimi.ai')

    expect(request).to have_been_requested
    expect(search.model).to eq('search_pro')
  end

  it 'names a fetched page by the requested address when the response leaves it out' do
    stub_request(:post, 'https://api.moonshot.ai/v1/tools/fetch')
      .to_return_json(body: { markdown: "# API Overview\n\nDocumentation entry of the Kimi API open platform.",
                              title: 'API Overview - Kimi API Open Platform' })

    page = RubyLLM.fetch('https://platform.kimi.ai/docs/api/overview', provider: :moonshot)

    expect(page.url).to eq('https://platform.kimi.ai/docs/api/overview')
  end
end
