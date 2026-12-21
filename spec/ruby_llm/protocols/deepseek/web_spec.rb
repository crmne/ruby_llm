# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::DeepSeek::Web do
  include_context 'with configured RubyLLM'

  let(:result) do
    { rerank_score: 2.4, title: 'DeepSeek V4 model released', url: 'https://example.com/deepseek-v4',
      snippet: 'DeepSeek V4 is now available, with tool calling and long-context support.',
      summary: '', content: '', date: nil, site_name: nil, site_icon: nil, authority: -1 }
  end

  it 'expresses domains and recency as query operators' do
    allow(Date).to receive(:today).and_return(Date.new(2026, 12, 18))
    request = stub_request(:post, 'https://api.deepseek.com/v1/tools/search').with(
      body: { query: 'DeepSeek site:github.com OR site:huggingface.co after:2026-11-18', count: 10 }
    ).to_return_json(body: { results: [result] })

    search = RubyLLM.search('DeepSeek', provider: :deepseek, limit: 10, domains: %w[github.com huggingface.co],
                                        recency: :month)

    expect(request).to have_been_requested
    expect(search.results.first).to have_attributes(title: 'DeepSeek V4 model released', published_on: nil,
                                                    url: 'https://example.com/deepseek-v4')
    expect(search.tokens.search_units).to eq(1)
  end

  it 'reads an RFC 3339 publication time as its date' do
    stub_request(:post, 'https://api.deepseek.com/v1/tools/search')
      .to_return_json(body: { results: [result.merge(date: '2025-04-24T08:00:00Z')] })

    search = RubyLLM.search('DeepSeek', provider: :deepseek)

    expect(search.results.first.published_on).to eq(Date.new(2025, 4, 24))
  end

  it 'leaves an impossible publication date unknown' do
    stub_request(:post, 'https://api.deepseek.com/v1/tools/search')
      .to_return_json(body: { results: [result.merge(date: '2025-13-45T08:00:00Z')] })

    expect(RubyLLM.search('DeepSeek', provider: :deepseek).results.first.published_on).to be_nil
  end

  it 'bills nothing for a search without results' do
    stub_request(:post, 'https://api.deepseek.com/v1/tools/search').to_return_json(body: { results: [] })

    expect(RubyLLM.search('DeepSeek', provider: :deepseek).tokens.search_units).to eq(0)
  end

  it 'fetches a page as Markdown, billing only extracted content' do
    markdown = "# About Ruby\n\nWondering why Ruby is so popular?"
    stub_request(:post, 'https://api.deepseek.com/v1/tools/fetch')
      .with(body: { url: 'https://www.ruby-lang.org/en/about/' })
      .to_return_json(body: { title: 'About Ruby | Ruby', content: markdown })

    page = RubyLLM.fetch('https://www.ruby-lang.org/en/about/', provider: :deepseek)

    expect(page).to have_attributes(url: 'https://www.ruby-lang.org/en/about/', title: 'About Ruby | Ruby',
                                    markdown:, model: 'fetch')
    expect(page.tokens.search_units).to eq(1)
  end

  it 'names the page a provider option asked for' do
    stub_request(:post, 'https://api.deepseek.com/v1/tools/fetch')
      .with(body: { url: 'https://www.ruby-lang.org/en/about/' })
      .to_return_json(body: { title: 'About Ruby | Ruby', content: '# About Ruby' })

    options = { url: URI('https://www.ruby-lang.org/en/about/') }
    page = RubyLLM.fetch('https://www.ruby-lang.org/', provider: :deepseek, provider_options: options)

    expect(page.url).to eq('https://www.ruby-lang.org/en/about/')
  end

  it 'bills nothing for a page without content and keeps an empty title as none' do
    stub_request(:post, 'https://api.deepseek.com/v1/tools/fetch').to_return_json(body: { title: '', content: '' })

    page = RubyLLM.fetch('https://www.ruby-lang.org/en/about/', provider: :deepseek)

    expect(page.title).to be_nil
    expect(page.tokens.search_units).to eq(0)
  end
end
