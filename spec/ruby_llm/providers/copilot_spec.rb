# frozen_string_literal: true

require 'spec_helper'

class CopilotWeather < RubyLLM::Tool
  description 'Get the weather'
  parameter :city, description: 'City name'

  def execute(city:)
    "Sunny in #{city}"
  end
end

RSpec.describe RubyLLM::Providers::Copilot do
  let(:context) { RubyLLM.context { |config| config.copilot_token = 'user-authorization' } }
  let(:chat) { context.chat(model: 'gpt-5.4', provider: :copilot) }

  it 'streams a reply without exposing the token to request hooks or shared configuration' do
    chunks = []
    allow(chat.provider).to receive(:run_step) do |payload, &stream|
      expect(payload[:model]).to eq('gpt-5.4')
      expect(payload[:instructions]).to eq('Be brief.')
      expect(payload.to_json).not_to include('user-authorization')
      expect(payload[:stream]).to be(true)
      stream.call('Two')
      stream.call('.')
      { 'text' => 'Two.' }
    end
    answer = chat.with_instructions('Be brief.').ask('One plus one?') { |chunk| chunks << chunk.content }
    expect(answer.content).to eq('Two.')
    expect(chunks).to eq(['Two', '.'])
    expect(RubyLLM.config.copilot_token).not_to eq('user-authorization')
    expect(context.config.inspect).not_to include('user-authorization')
  end

  it 'returns tool requests to the ordinary Ruby loop and includes the result on the next step' do
    requests = []
    allow(chat.provider).to receive(:run_step) do |payload, &stream|
      requests << payload
      if requests.size == 1
        stream.call('Checking ')
        stream.call('Berlin.')
        { 'call' => payload[:tools].first[:name], 'arguments' => { 'city' => 'Berlin' } }
      else
        { 'text' => 'Sunny.' }
      end
    end
    chunks = []
    answer = chat.with_tools(CopilotWeather).ask('Weather?') { |chunk| chunks << chunk.content }
    expect(answer.content).to eq('Sunny.')
    expect(chunks.join).to eq('Checking Berlin.')
    expect(requests.first[:tools].first[:input_schema].to_json).to include('city')
    history = JSON.parse(requests.last[:transcript])
    expect(history[-2]['content']).to eq('Checking Berlin.')
    expect(history.first).not_to have_key('tool_calls')
    expect(history.last.fetch('content')).to include('Sunny in Berlin')
    expect(history.last['tool_call_id']).to eq(history[-2]['tool_calls'].first['id'])
  end

  it 'waits for normal RubyLLM approval before running a protected tool' do
    protected_tool = Class.new(CopilotWeather) do
      def self.name = 'ProtectedWeather'

      requires_approval

      def execute(**) = raise('unexpected execution')
    end
    allow(chat.provider).to receive(:run_step) do |payload|
      { 'call' => payload[:tools].first[:name], 'arguments' => { 'city' => 'Berlin' } }
    end
    chat.with_tools(protected_tool).ask('Weather?')
    expect(chat.messages.last.content).to be_empty
    expect(chat.pending_questions.sole).to be_approval
  end

  it 'does not accept an unoffered tool' do
    allow(chat.provider).to receive(:run_step).and_return({ 'call' => 'shell', 'arguments' => {} })
    expect { chat.ask('Hello') }.to raise_error(RubyLLM::Error, /Invalid response/)
  end

  it 'rejects unsupported options explicitly' do
    expect { chat.with_temperature(0.1).ask('Hello') }.to raise_error(ArgumentError, /temperature/)
  end

  it 'runs a non-streaming request through the CLI runtime without authorization headers' do
    runtime = instance_double(described_class::Runtime)
    allow(described_class::Runtime).to receive(:new).with(context.config).and_return(runtime)
    allow(runtime).to receive(:call) do |payload, &stream|
      expect(payload[:stream]).to be(false)
      stream.call('ignored')
      { 'text' => 'Hello' }
    end
    expect(chat.provider.headers).to eq({})
    expect(chat.ask('Hello').content).to eq('Hello')
  end

  it 'rejects HTTP headers, tool choices and attachments before invoking the CLI' do
    allow(chat.provider).to receive(:run_step)
    expect { chat.with_headers('Example' => 'value').ask('Hello') }.to raise_error(ArgumentError, /HTTP headers/)
    another = context.chat(model: 'gpt-5.4', provider: :copilot)
    expect { another.with_tools(CopilotWeather).with_tool_options(choice: :required).ask('Weather?') }
      .to raise_error(ArgumentError, /tool_choice/)
    image_chat = context.chat(model: 'gpt-5.4', provider: :copilot)
    expect do
      image_chat.ask('Describe', with: 'spec/fixtures/ruby.png')
    end.to raise_error(ArgumentError, /only accepts text/)
    expect(chat.provider).not_to have_received(:run_step)
  end

  it 'requires an explicit user token' do
    context.config.copilot_token = nil
    expect { chat }.to raise_error(RubyLLM::ConfigurationError, /copilot_token/)
  end
end
