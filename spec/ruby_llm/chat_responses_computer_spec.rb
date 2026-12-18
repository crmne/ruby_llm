# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:chat) { RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol: :responses) }
  let(:requests) { [] }
  let(:executed) { [] }
  let(:image) { RubyLLM::Attachment.new(StringIO.new('synthetic image'), filename: 'screen.png') }

  # The batched computer_call from OpenAI's computer use guide.
  let(:batched_call) do
    { type: 'computer_call', id: 'cu_002', call_id: 'call_002', status: 'completed',
      actions: [{ type: 'click', button: 'left', x: 405, y: 157 }, { type: 'type', text: 'penguin' }] }
  end

  def computer_tool(name, approval: false, &action)
    log = executed
    shot = image
    klass = Class.new(RubyLLM::Tool)
    klass.define_singleton_method(:tool_name) { name }
    klass.namespace('computer')
    klass.requires_approval if approval
    klass.define_method(:execute) do |**arguments|
      log << [name, arguments]
      next action.call(arguments) if action

      name == 'screenshot' ? shot : 'OK'
    end
    klass.new
  end

  def members(*names, **overrides)
    names.map { |name| overrides[name.to_sym] || computer_tool(name) }
  end

  def stub_turns(*outputs)
    stub_request(:post, 'https://api.openai.com/v1/responses').to_return do |request|
      requests << JSON.parse(request.body)
      output = outputs.shift or raise 'Unexpected request'
      { body: JSON.generate(id: 'resp_fixture', object: 'response', status: 'completed', model: model_for(:openai),
                            output:, usage: { input_tokens: 10, output_tokens: 2 }),
        headers: { 'Content-Type' => 'application/json' } }
    end
  end

  def finish
    [{ type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'Done' }] }]
  end

  def enable_computer
    chat.with_provider_tools({ type: 'computer' })
  end

  def replayed_input
    requests.last['input']
  end

  it 'runs each action of a computer call in order and returns the screenshot that closes it' do
    stub_turns([batched_call], finish)

    reply = enable_computer.with_tools(*members('click', 'type', 'screenshot')).ask('Search for penguin')

    expect(reply.content).to eq('Done')
    expect(executed).to eq([['click', { button: 'left', x: 405, y: 157 }], ['type', { text: 'penguin' }],
                            ['screenshot', {}]])
    expect(requests.first['tools']).to eq([{ 'type' => 'computer' }])
    expect(replayed_input[1]).to include('type' => 'computer_call', 'call_id' => 'call_002')
    expect(replayed_input[2..]).to eq([{
                                        'type' => 'computer_call_output', 'call_id' => 'call_002',
                                        'output' => { 'type' => 'computer_screenshot',
                                                      'image_url' => image.url_or_data_uri,
                                                      'detail' => 'original' }
                                      }])
  end

  it 'keeps computer actions out of the server tool steps' do
    stub_turns([batched_call])

    reply = enable_computer.with_tools(*members('click', 'type', 'screenshot')).ask_later('Search').generate

    expect(reply.server_tool_calls).to be_empty
    expect(reply.tool_calls.values.map { |call| [call.namespace, call.name, call.remote?] })
      .to eq([%w[computer click] + [false], %w[computer type] + [false], %w[computer screenshot] + [false]])
    expect(reply.finish_reason).to eq(:tool_calls)
  end

  it 'answers a call that only asks for a screenshot with that screenshot' do
    stub_turns([{ type: 'computer_call', id: 'cu_001', call_id: 'call_001', status: 'completed',
                  actions: [{ type: 'screenshot' }] }], finish)

    enable_computer.with_tools(*members('screenshot')).ask('Look')

    expect(executed).to eq([['screenshot', {}]])
    expect(replayed_input.last).to include('type' => 'computer_call_output', 'call_id' => 'call_001')
  end

  it 'reads a single action from the earlier computer call shape' do
    stub_turns([{ type: 'computer_call', id: 'cu_003', call_id: 'call_003', status: 'completed',
                  action: { type: 'keypress', keys: %w[CTRL A] }, pending_safety_checks: [] }], finish)

    enable_computer.with_tools(*members('keypress', 'screenshot')).ask('Select all')

    expect(executed).to eq([['keypress', { keys: %w[CTRL A] }], ['screenshot', {}]])
  end

  it 'skips the actions after a failed one, still takes the screenshot, and reports the failure' do
    failing = computer_tool('click') { { error: 'The display is locked' } }
    stub_turns([batched_call], finish)

    enable_computer.with_tools(*members('click', 'type', 'screenshot', click: failing)).ask('Search')

    expect(executed.map(&:first)).to eq(%w[click screenshot])
    expect(replayed_input[2]).to include('type' => 'computer_call_output', 'call_id' => 'call_002')
    skipped = RubyLLM::Protocols::Responses::Computer::SKIPPED_ACTION
    expect(replayed_input[3]).to eq(
      'role' => 'user',
      'content' => [{ 'type' => 'input_text', 'text' => "click: The display is locked\ntype: #{skipped}" }]
    )
  end

  it 'reports only the actions that failed' do
    failing = computer_tool('type') { { error: 'The field is read-only' } }
    stub_turns([batched_call], finish)

    enable_computer.with_tools(*members('click', 'type', 'screenshot', type: failing)).ask('Search')

    expect(executed.map(&:first)).to eq(%w[click type screenshot])
    expect(replayed_input[3]['content'].first['text']).to eq('type: The field is read-only')
  end

  it 'leaves the screenshot detail to the service where it does not take the original detail' do
    protocol = RubyLLM::Protocols::Responses.allocate
    message = RubyLLM::Message.new(role: :tool, content: '', attachments: [image], provider_call_id: 'call_002')

    expect(protocol.send(:render_computer_screenshot, message))
      .to eq(type: 'computer_screenshot', image_url: image.url_or_data_uri)
  end

  it 'waits for approval of a member that requires it before running the batch' do
    stub_turns([batched_call], finish)
    enable_computer.with_tools(*members('click', 'type', 'screenshot', click: computer_tool('click', approval: true)))

    chat.ask('Search')

    expect(executed).to be_empty
    question = chat.pending_questions.first
    expect(question.tool_call).to have_attributes(name: 'click', namespace: 'computer')

    question.approve
    chat.complete

    expect(executed.map(&:first)).to eq(%w[click type screenshot])
    expect(replayed_input.last).to include('type' => 'computer_call_output', 'call_id' => 'call_002')
  end

  it 'raises when the screenshot member returns no image' do
    stub_turns([batched_call], finish)

    expect do
      enable_computer.with_tools(*members('click', 'type', 'screenshot', screenshot: computer_tool('screenshot') do
        'no image'
      end)).ask('Search')
    end.to raise_error(RubyLLM::Error, /needs a screenshot/)
  end

  it 'parses computer calls from a streamed response' do
    events = [
      { type: 'response.output_item.done', output_index: 0, item: batched_call },
      { type: 'response.completed',
        response: { id: 'resp_fixture', status: 'completed', model: model_for(:openai), output: [batched_call],
                    usage: { input_tokens: 10, output_tokens: 2 } } }
    ]
    body = events.map { |event| "event: #{event[:type]}\ndata: #{JSON.generate(event)}\n\n" }.join
    stub_request(:post, 'https://api.openai.com/v1/responses')
      .to_return(body:, headers: { 'Content-Type' => 'text/event-stream' })

    reply = enable_computer.with_tools(*members('click', 'type', 'screenshot')).ask_later('Search').generate { nil }

    expect(reply.tool_calls.values.map(&:name)).to eq(%w[click type screenshot])
  end
end
