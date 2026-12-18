# frozen_string_literal: true

require 'spec_helper'

class ChatGPTForecast < RubyLLM::Tool
  description 'Get the forecast'

  def execute
    'Sunny'
  end
end

RSpec.describe RubyLLM::Providers::ChatGPT do
  let(:context) do
    RubyLLM.context do |config|
      config.chatgpt_token = 'user-plan'
      config.openai_api_key = 'separate-api-key'
      config.openai_api_base = 'https://other.example/v1'
      config.max_retries = 0
    end
  end
  let(:chat) { context.chat(provider: :chatgpt, model: 'account-model') }
  let(:delta) { { type: 'response.output_text.delta', delta: 'Hello', output_index: 0, content_index: 0 } }
  let(:done) { { type: 'response.completed', response: { status: 'completed', model: 'account-model', output: [] } } }

  def stream(*events)
    stub_request(:post, 'https://api.openai.com/v1/responses')
      .with(headers: { 'Authorization' => 'Bearer user-plan' }) do |request|
        JSON.parse(request.body).values_at('model', 'stream', 'store') == ['account-model', true, false]
      end.to_return(headers: { 'Content-Type' => 'text/event-stream' },
                    body: events.map { |event| "data: #{event.to_json}\n\n" }.join)
  end

  it 'requires its own grant even when the application has an OpenAI API key' do
    context.config.chatgpt_token = nil
    expect { described_class.new(context.config) }.to raise_error(RubyLLM::ConfigurationError, /chatgpt_token/)
  end

  it 'keeps the grant in its own context and out of inspection output' do
    expect(context.config.inspect).not_to include('user-plan')
    expect(RubyLLM.config.chatgpt_token).to be_nil
    expect(described_class.new(context.config).headers).to eq('Authorization' => 'Bearer user-plan')
  end

  it 'collects a stateless stream without requiring an application block' do
    stream(delta, done)
    expect(chat.ask('Hello').content).to eq('Hello')
  end

  it 'keeps the stream stateless even with conflicting provider options' do
    stream(delta, done)
    expect(chat.with_provider_options(store: true, stream: false).ask('Hi').content).to eq('Hello')
  end

  it 'passes a local tool result back through the same plan' do
    tool = ChatGPTForecast.new
    item = { type: 'function_call', call_id: 'call_1', name: tool.name, arguments: '{}' }
    added = { type: 'response.output_item.added', output_index: 0, item: item.merge(arguments: '') }
    completed = { type: 'response.output_item.done', output_index: 0, item: item }
    request = stream(added, completed, done)
    request.then.to_return(headers: { 'Content-Type' => 'text/event-stream' },
                           body: [delta, done].map { |event| "data: #{event.to_json}\n\n" }.join)
    expect(chat.with_tools(tool).ask('Forecast?').content).to eq('Hello')
    expect(request).to have_been_requested.twice
    expect(chat.messages.find { |message| message.role == :tool }.content).to eq('Sunny')
  end

  it 'delivers chunks when requested' do
    stream(delta, done)
    chunks = []
    chat.ask('Hello') { |chunk| chunks << chunk.content }
    expect(chunks.join).to eq('Hello')
  end

  it 'refuses a partial answer when the plan limit arrives after text' do
    failure = { code: 'subscription_sharing_usage_limit_exceeded', message: 'Plan limit reached' }
    request = stream(delta, { type: 'response.failed', response: { error: failure } })
    expect { chat.ask('Hello') }.to raise_error(RubyLLM::Error, /Plan limit reached/)
    expect(request).to have_been_requested.once
  end

  it 'rejects incomplete responses and records the usage they report' do
    usages = []
    context.config.instrumenter = Class.new do
      define_method(:instrument) do |name, payload = {}, &block|
        usages << payload if name == 'usage.ruby_llm'
        block&.call(payload)
      end
    end.new
    usage = { input_tokens: 12, output_tokens: 3 }
    stream(delta, { type: 'response.incomplete', response: { status: 'incomplete', output: [], usage: usage } })
    expect { chat.ask('Hello') }.to raise_error(RubyLLM::Error, /incomplete/)
    expect(usages.sole).to include(status: :failed)
    expect(usages.sole[:tokens]).to have_attributes(input: 12, output: 3)
  end

  it 'rejects an interrupted stream' do
    stream(delta)
    expect { chat.ask('Hello') }.to raise_error(RubyLLM::ConnectionError)
  end

  it 'lists only visible models in account order' do
    entries = %w[z hidden a].map do |id|
      { slug: id, display_name: id.upcase, visibility: id == 'hidden' ? 'hide' : 'list' }
    end
    stub_request(:get, 'https://api.openai.com/v1/models')
      .with(headers: { 'Authorization' => 'Bearer user-plan' })
      .to_return(headers: { 'Content-Type' => 'application/json' }, body: { models: entries }.to_json)
    models = described_class.new(context.config).list_models
    expect(models.map { |model| [model.id, model.name] }).to eq([%w[z Z], %w[a A]])
  end
end
