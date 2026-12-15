# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::VertexAI::Meta do
  include_context 'with configured RubyLLM'

  it 'is the Meta Responses protocol Vertex AI registers' do
    expect(RubyLLM::Providers::VertexAI.protocols[:meta]).to eq(described_class)
  end

  TEST_MODELS.fetch(:vertexai_meta).each do |model_info|
    model = model_info.fetch(:model)

    context "with #{model}" do
      let(:chat) { RubyLLM.chat(model:, provider: :vertexai, assume_model_exists: true) }

      it 'answers a chat through Vertex AI', :live do
        response = chat.ask('What is the capital of France? Answer in one word.')

        expect(response.content).to match(/paris/i)
        expect(response.tokens.output).to be_positive
      end
    end
  end

  it 'streams a Muse chat through Vertex AI', :live do
    chat = RubyLLM.chat(model: model_for(:vertexai, :vertexai_meta), provider: :vertexai, assume_model_exists: true)
    chunks = []
    response = chat.ask('Count from 1 to 3, separated by commas.') { |chunk| chunks << chunk }

    expect(chunks.filter_map(&:content).join).to include('1')
    expect(response.content).to include('3')
  end
end
