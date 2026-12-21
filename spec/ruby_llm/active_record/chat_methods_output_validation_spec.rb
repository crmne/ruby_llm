# frozen_string_literal: true

require 'rails_helper'
require 'ruby_llm/test_helper'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include RubyLLM::TestHelper

  around do |example|
    key = RubyLLM.config.anthropic_api_key
    RubyLLM.config.anthropic_api_key = nil
    example.run
  ensure
    RubyLLM.config.anthropic_api_key = key
  end

  it 'stores every attempt of a validated answer' do
    stub_replies '{"age":12}', '{"age":30}'
    record = Chat.create!(model: model_for(:anthropic))
    schema = { type: 'object', properties: { age: { type: 'integer' } } }

    record.with_schema(schema, validate: ->(person) { 'Too young' if person['age'] < 18 }).ask('Generate an adult')

    expect(record.messages.reload.map(&:role)).to eq(%w[user assistant user assistant])
    expect(record.messages.third.content).to include('- Too young')
    expect(Chat.find(record.id).to_llm.messages.last.parsed['age']).to eq(30)
  end
end
