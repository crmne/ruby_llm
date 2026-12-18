# frozen_string_literal: true

require 'rails_helper'
require 'ruby_llm/test_helper'

RSpec.describe RubyLLM::TestHelper do
  include described_class

  around do |example|
    keys = RubyLLM.config.anthropic_api_key
    RubyLLM.config.anthropic_api_key = nil
    example.run
  ensure
    RubyLLM.config.anthropic_api_key = keys
  end

  it 'works on a persisted chat, across threads, and writes the ledger' do
    stub_replies 'Saved', cost: 0.5
    record = Chat.create!(model: model_for(:anthropic))

    Thread.new { record.ask('Hi') }.join

    expect(record.messages.last.content).to eq('Saved')
    expect(record.ruby_llm_usages.sum(:total_cost)).to eq(0.5)
  end
end
