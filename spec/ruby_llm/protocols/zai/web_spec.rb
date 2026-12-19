# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::ZAI::Web do
  include_context 'with configured RubyLLM'

  let(:response) do
    { created: 1_748_261_757, id: '20250526201557dda85ca6801b467b', request_id: '20250526201557dda85ca6801b467b',
      search_result: [{ content: "1. China's outward direct investment from January to April reached $57.54 billion.",
                        icon: 'https://sfile.chatglm.cn/searchImage/sohu_icon_new.jpg',
                        link: 'https://www.sohu.com/a/897879632_121123890', media: 'Sohu',
                        publish_date: '2025-05-23', refer: 'ref_1',
                        title: 'Financial Morning Briefing for May 23, 2025' }] }
  end

  it 'searches with the search-prime engine and the shared filters' do
    request = stub_request(:post, 'https://api.z.ai/api/paas/v4/web_search').with(
      body: { search_engine: 'search-prime', search_query: 'search economic events', count: 15,
              search_recency_filter: 'oneYear' }
    ).to_return_json(body: response)

    search = RubyLLM.search('search economic events', provider: :zai, limit: 15, recency: :year)

    expect(request).to have_been_requested
    expect(search.model).to eq('search-prime')
    expect(search.results.first).to have_attributes(
      url: 'https://www.sohu.com/a/897879632_121123890', title: 'Financial Morning Briefing for May 23, 2025',
      published_on: Date.new(2025, 5, 23)
    )
    expect(search.tokens.search_units).to eq(1)
  end

  it 'reads the month-name dates the live API returns' do
    result = response[:search_result].first.merge(publish_date: 'Dec 16, 2026')
    stub_request(:post, 'https://api.z.ai/api/paas/v4/web_search')
      .to_return_json(body: response.merge(search_result: [result, result.merge(publish_date: '')]))

    search = RubyLLM.search('ruby', provider: :zai)

    expect(search.results.map(&:published_on)).to eq([Date.new(2026, 12, 16), nil])
  end

  it 'refuses a domain filter, which the search ignores' do
    expect { RubyLLM.search('ruby', provider: :zai, domains: 'ruby-lang.org') }
      .to raise_error(ArgumentError, /does not accept domains/)
  end

  it 'reads a page through the web reader, leaving its unpublished price unknown' do
    reader_result = { content: "Wondering why Ruby is so popular? Its fans call it a beautiful, artful\nlanguage.",
                      description: 'Wondering why Ruby is so popular?', title: 'About Ruby | Ruby',
                      url: 'https://www.ruby-lang.org/en/about/' }
    stub_request(:post, 'https://api.z.ai/api/paas/v4/reader')
      .with(body: { url: 'https://www.ruby-lang.org/en/about/' })
      .to_return_json(body: { id: 'task-1', created: 1_797_614_746, request_id: 'r-1', reader_result: })

    page = RubyLLM.fetch('https://www.ruby-lang.org/en/about/', provider: :zai)

    expect(page).to have_attributes(title: 'About Ruby | Ruby', markdown: start_with('Wondering why Ruby'),
                                    model: 'reader')
    expect(page.tokens.search_units).to be_nil
  end

  it 'refuses domains only on search, and leaves an impossible date unknown' do
    protocol = described_class.new(RubyLLM::Providers::ZAI.new(RubyLLM.config))
    result = response[:search_result].first.merge(publish_date: 'Feb 30, 2026')
    stub_request(:post, 'https://api.z.ai/api/paas/v4/web_search')
      .to_return_json(body: response.merge(search_result: [result]))

    expect(protocol.rejected_options(:upload)).to eq([])
    expect(RubyLLM.search('ruby', provider: :zai).results.first.published_on).to be_nil
  end

  it 'names a page by the requested address when the reader leaves it out' do
    reader_result = { content: 'Wondering why Ruby is so popular?', title: 'About Ruby | Ruby' }
    stub_request(:post, 'https://api.z.ai/api/paas/v4/reader')
      .to_return_json(body: { id: 'task-1', created: 1_797_614_746, request_id: 'r-1', reader_result: })

    page = RubyLLM.fetch('https://www.ruby-lang.org/en/about/', provider: :zai)

    expect(page.url).to eq('https://www.ruby-lang.org/en/about/')
  end
end
