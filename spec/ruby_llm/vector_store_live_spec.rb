# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::VectorStore, :live do
  let(:facts) do
    RubyLLM::Attachment.new(
      StringIO.new('The fictional test project is codenamed saffron and has seven paper robots.'),
      filename: 'facts.txt'
    )
  end

  {
    openai: -> { RubyLLM.chat(model: model_for(:openai), provider: :openai) },
    azure: lambda {
      RubyLLM.chat(model: DOCUMENT_URL_MODELS.find { |row| row[:provider] == :azure }.fetch(:model),
                   provider: :azure, protocol: :responses)
    },
    gemini: -> { RubyLLM.chat(model: model_for(:gemini, :provider_tools), provider: :gemini) },
    mistral: -> { RubyLLM.chat(model: model_for(:mistral), provider: :mistral, protocol: :conversations) }
  }.each do |provider, chat|
    context "with #{provider}" do
      it 'indexes a document and searches it through the file search tool' do
        store = described_class.create('RubyLLM vector store integration test', provider:)
        document = store.add(facts, attributes: { project: 'saffron' })
        expect(document.attributes).to include('project' => 'saffron') unless provider == :azure

        expect(store.wait(timeout: 300, interval: VCR.current_cassette.recording? ? 2 : 0)).to be(store)
        expect(store.documents).to contain_exactly(have_attributes(id: document.id, status: :ready))
        expect(described_class.find(store.id, provider:).name).to eq('RubyLLM vector store integration test')

        response = instance_exec(&chat).with_provider_tools(file_search: store).ask(
          'Search the documents. What is the fictional project codename and how many paper robots does it have?'
        )
        expect(response.content).to match(/saffron/i)
        expect(response.content).to match(/seven|7/i)

        expect(store.remove(document)).to be(store)
      ensure
        store&.delete
      end
    end
  end
end
