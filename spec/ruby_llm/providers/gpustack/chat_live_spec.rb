# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::GPUStack::Chat, :live do
  let(:context) do
    RubyLLM.context { |config| config.gpustack_api_base = 'http://localhost:11444/model/proxy/4/v1' }
  end
  let(:chat) do
    context.chat(model: 'smollm2-135m', provider: :gpustack, assume_model_exists: true).with_max_output_tokens(8)
  end

  it 'counts the tokens the next request uses' do
    chat.with_instructions('Be terse.')

    count = chat.count_tokens('Name one colour.')
    response = chat.ask('Name one colour.')

    # The server's prefix cache may serve part of the prompt, which RubyLLM
    # reports as cache_read rather than input; the count covers both.
    expect(count).to eq(response.tokens.input + response.tokens.cache_read.to_i)
    expect(count).to be_positive
  end
end
