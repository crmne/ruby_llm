# frozen_string_literal: true

require 'spec_helper'
require 'ruby_llm/test_helper'

RSpec.describe RubyLLM::Chat do
  include RubyLLM::TestHelper

  let(:schema) do
    { type: 'object', properties: { name: { type: 'string' }, hobbies: { type: 'array', items: { type: 'string' } } } }
  end
  let(:chat) { RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_schema(schema) }

  around do |example|
    key = RubyLLM.config.anthropic_api_key
    RubyLLM.config.anthropic_api_key = nil
    example.run
  ensure
    RubyLLM.config.anthropic_api_key = key
  end

  it 'gives each chunk the answer parsed so far' do
    stub_replies '{"name": "Alice", "hobbies": ["chess", "rock climbing"]}'
    parsed = []

    reply = chat.ask('Generate a person') { |chunk| parsed << chunk.parsed }

    expect(parsed).to eq([
                           {},
                           { 'name' => 'Alice' },
                           { 'name' => 'Alice' },
                           { 'name' => 'Alice', 'hobbies' => ['chess'] },
                           { 'name' => 'Alice', 'hobbies' => ['chess', 'rock '] },
                           { 'name' => 'Alice', 'hobbies' => ['chess', 'rock climbing'] }
                         ])
    expect(parsed.last).to eq(reply.parsed)
  end

  it 'starts again with each response' do
    tool = Class.new(RubyLLM::Tool) do
      def self.name = 'Lookup'
      description 'Looks up a person'
      def execute = 'Alice plays chess'
    end
    stub_replies tool_call(:lookup), '{"name": "Alice"}'
    parsed = []

    chat.with_tools(tool).ask('Look up Alice') { |chunk| parsed << chunk.parsed if chunk.content.present? }

    expect(parsed).to eq([{}, { 'name' => 'Alice' }])
  end

  it 'returns nil for an answer that is not JSON' do
    stub_replies 'Sure, here is a person'
    parsed = []

    chat.with_schema(nil).ask('Describe a person') { |chunk| parsed << chunk.parsed }

    expect(parsed).to all(be_nil)
  end
end
