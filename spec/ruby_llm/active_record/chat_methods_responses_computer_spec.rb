# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  let(:model) { model_for(:openai) }
  let(:chat) { Chat.create!(model:, provider: :openai) }
  let(:executed) { [] }
  let(:requests) { [] }
  let(:computer_call) do
    { type: 'computer_call', id: 'cu_002', call_id: 'call_002', status: 'completed',
      actions: [{ type: 'click', button: 'left', x: 405, y: 157 }, { type: 'type', text: 'penguin' }] }
  end

  def tool(name, approval: false)
    calls = executed
    klass = Class.new(RubyLLM::Tool)
    klass.define_singleton_method(:tool_name) { name }
    klass.namespace('computer')
    klass.requires_approval if approval
    klass.define_method(:execute) do |**|
      calls << name
      next 'OK' unless name == 'screenshot'

      RubyLLM::Attachment.new(StringIO.new('synthetic image'), filename: 'screen.png')
    end
    klass.new
  end

  def stub_turns(*outputs)
    stub_request(:post, 'https://api.openai.com/v1/responses').to_return do |request|
      requests << JSON.parse(request.body)
      output = outputs.shift or raise 'Unexpected request'
      { body: JSON.generate(id: 'resp_fixture', object: 'response', status: 'completed', model:, output:,
                            usage: { input_tokens: 10, output_tokens: 2 }),
        headers: { 'Content-Type' => 'application/json' } }
    end
  end

  def configured(record)
    record.with_tools(tool('click', approval: true), tool('type'), tool('screenshot'))
          .with_provider_tools({ type: 'computer' })
  end

  it 'resumes an approved computer call from the records and answers it with the screenshot' do
    stub_turns([computer_call],
               [{ type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'Done' }] }])
    configured(chat).ask('Search for penguin')
    expect(executed).to be_empty

    reloaded = configured(Chat.find(chat.id))
    reloaded.pending_questions.first.approve
    reloaded.complete

    expect(executed).to eq(%w[click type screenshot])
    input = requests.last['input']
    expect(input.find { |item| item['type'] == 'computer_call' }).to include('call_id' => 'call_002')
    output = input.find { |item| item['type'] == 'computer_call_output' }
    expect(output).to include('call_id' => 'call_002')
    expect(output.dig('output', 'image_url')).to start_with('data:image/png;base64,')
  end
end
