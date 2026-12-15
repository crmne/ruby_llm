# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::GPUStack::Chat do
  let(:context) do
    RubyLLM.context do |config|
      config.gpustack_api_base = 'https://gpu.example.test/v1'
      config.gpustack_api_key = 'isolated-key'
    end
  end
  let(:chat) { context.chat(model: model_for(:gpustack), provider: :gpustack) }

  describe '#with_compaction' do
    it 'leaves the prompt whole, for RubyLLM to summarize' do
      payload = chat.with_max_output_tokens(8).with_compaction(at: 500).ask_later('Hello').render

      expect(payload.keys).not_to include(:truncate_prompt_tokens, :truncation_side)
    end
  end
end
