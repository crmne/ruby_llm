# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Ollama::Web do
  include_context 'with configured RubyLLM'

  it 'searches on ollama.com beside the cloud API base' do
    request = stub_request(:post, 'https://ollama.com/api/web_search')
              .with(body: { query: 'what is ollama?', max_results: 3 })
              .to_return_json(body: { results: [{ title: 'Ollama', url: 'https://ollama.com/',
                                                  content: 'Cloud models are now available...' }] })

    search = RubyLLM.search('what is ollama?', provider: :ollama_cloud, limit: 3)

    expect(request).to have_been_requested
    expect(search.results.first).to have_attributes(title: 'Ollama', url: 'https://ollama.com/',
                                                    snippet: 'Cloud models are now available...')
    expect(search.tokens.search_units).to be_nil
  end

  it 'fetches a page on ollama.com' do
    stub_request(:post, 'https://ollama.com/api/web_fetch').with(body: { url: 'ollama.com' }).to_return_json(
      body: { title: 'Ollama', links: ['https://ollama.com/'],
              content: '[Cloud models](https://ollama.com/blog/cloud-models) are now available in Ollama...' }
    )

    page = RubyLLM.fetch('ollama.com', provider: :ollama_cloud)

    expect(page).to have_attributes(url: 'ollama.com', title: 'Ollama', model: 'web_fetch')
    expect(page.raw['links']).to eq(['https://ollama.com/'])
    expect(page.tokens.search_units).to be_nil
  end

  it 'reads the JSON ollama.com labels as HTML' do
    result = { title: 'Ruby Programming Language', url: 'https://www.ruby-lang.org/en/',
               content: "Ruby Programming Language\n\nA Programmer's Best Friend" }
    stub_request(:post, 'https://ollama.com/api/web_search').to_return(
      body: JSON.generate(results: [result]), headers: { 'Content-Type' => 'text/html; charset=utf-8' }
    )

    search = RubyLLM.search('ruby', provider: :ollama_cloud)

    expect(search.results.first).to have_attributes(title: 'Ruby Programming Language',
                                                    url: 'https://www.ruby-lang.org/en/')
    expect(search.raw).to be_a(Hash)
  end

  it 'turns a body that is not JSON into an error' do
    stub_request(:post, 'https://ollama.com/api/web_fetch')
      .to_return(body: '<html>maintenance</html>', headers: { 'Content-Type' => 'text/html' })

    expect { RubyLLM.fetch('https://www.ruby-lang.org/', provider: :ollama_cloud) }
      .to raise_error(RubyLLM::Error, 'OllamaCloud returned a response that is not JSON')
  end

  it 'refuses filters only on search' do
    protocol = described_class.new(RubyLLM::Providers::OllamaCloud.new(RubyLLM.config))

    expect(protocol.rejected_options(:search)).to eq(%i[domains recency])
    expect(protocol.rejected_options(:upload)).to eq([])
  end
end
