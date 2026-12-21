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

  it 'reports only the failures of the turn a reused call ID closes' do
    attempts = 0
    flaky = computer_tool('click') { (attempts += 1) == 1 ? { error: 'The display is locked' } : 'OK' }
    stub_turns([batched_call], [batched_call], finish)

    enable_computer.with_tools(*members('click', 'type', 'screenshot', click: flaky)).ask('Search')

    outputs = replayed_input.each_index.select { |index| replayed_input[index]['type'] == 'computer_call_output' }
    expect(outputs.size).to eq(2)
    expect(replayed_input[outputs.first + 1]['content'].first['text']).to start_with('click: The display is locked')
    expect(replayed_input[outputs.last + 1]).to be_nil
  end

  it 'keeps an earlier function result that shares its call ID with a later computer call' do
    search = Class.new(RubyLLM::Tool) do
      def name = 'search'
      def execute = 'Penguins live in the south'
    end
    stub_turns([{ type: 'function_call', id: 'fc_001', call_id: 'call_002', name: 'search', arguments: '{}' }],
               [batched_call], finish)

    enable_computer.with_tools(search, *members('click', 'type', 'screenshot')).ask('Search')

    expect(replayed_input.select { |item| item['call_id'] == 'call_002' }.map { |item| item['type'] })
      .to eq(%w[function_call function_call_output computer_call computer_call_output])
  end

  it 'passes on the text the screenshot member returns with its image' do
    shot = computer_tool('screenshot') { ['Captured monitor 2 only', image] }
    stub_turns([batched_call], finish)

    enable_computer.with_tools(*members('click', 'type', 'screenshot', screenshot: shot)).ask('Search')

    expect(replayed_input[2].dig('output', 'image_url')).to eq(image.url_or_data_uri)
    expect(replayed_input[3]['content'].first['text']).to eq('screenshot: Captured monitor 2 only')
  end

  it 'names the screenshot a file store kept instead of saying none was taken' do
    stub_turns([batched_call], finish)

    enable_computer.with_file_store(:memory).with_tools(*members('click', 'type', 'screenshot')).ask('Search')

    output = replayed_input.index { |item| item['type'] == 'computer_call_output' }
    note = replayed_input[output + 1]['content'].first['text']
    expect(replayed_input[output].dig('output', 'image_url'))
      .to eq(RubyLLM::Protocols::Responses::Computer::BLANK_SCREENSHOT)
    expect(note).to start_with('screenshot: ').and include("is in this chat's files")
    expect(note).not_to include('No screenshot was taken')
  end

  it 'treats only the closing screenshot as the end of a batch' do
    protocol = RubyLLM::Protocols::Responses.allocate
    closer = RubyLLM::ToolCall.new(provider_call_id: 'call_002', name: 'screenshot', namespace: 'computer')
    click = RubyLLM::ToolCall.new(provider_call_id: 'call_003', name: 'click', namespace: 'computer')
    response = RubyLLM::Message.new(role: :assistant, content: '', tool_calls: [closer, click],
                                    raw_content: %w[call_002 call_003].map do |id|
                                      { 'type' => 'computer_call', 'call_id' => id }
                                    end)

    expect([closer, click].map { |call| protocol.closes_tool_sequence?(call, response) }).to eq([true, false])
  end

  it "caps another provider's pending screenshot call like any other call" do
    calls = %w[left_click key screenshot].map.with_index do |name, index|
      RubyLLM::ToolCall.new(id: "toolu_#{index}", name:, namespace: 'computer', arguments: {})
    end
    chat.add_message(role: :user, content: 'Search')
    chat.add_message(role: :assistant, content: '', tool_calls: calls)
    stub_turns(finish)

    enable_computer.with_tool_options(calls: 2).with_tools(*members('left_click', 'key', 'screenshot')).complete

    expect(executed.map(&:first)).to eq(%w[left_click key])
  end

  it 'skips the actions after a failed one whose long error a file store keeps as a file' do
    failing = computer_tool('click') { { error: 'The click missed. ' * 20 } }
    stub_turns([batched_call], finish)

    enable_computer.with_file_store(:memory, inline_limit: 50)
                   .with_tools(*members('click', 'type', 'screenshot', click: failing)).ask('Search')

    expect(executed.map(&:first)).to eq(%w[click screenshot])
  end

  it 'leaves the screenshot detail to the service where it does not take the original detail' do
    protocol = RubyLLM::Protocols::Responses.allocate
    message = RubyLLM::Message.new(role: :tool, content: '', attachments: [image], provider_call_id: 'call_002')

    expect(protocol.send(:render_computer_screenshot, message.attachments.first))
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

  it 'takes the closing screenshot when the batch reaches the call cap' do
    keypress = { type: 'keypress', keys: ['ENTER'] }
    stub_turns([batched_call.merge(actions: batched_call[:actions] + [keypress])], finish)

    enable_computer.with_tool_options(calls: 2)
                   .with_tools(*members('click', 'type', 'keypress', 'screenshot')).ask('Search')

    expect(executed.map(&:first)).to eq(%w[click type screenshot])
    expect(replayed_input[-2]).to include('type' => 'computer_call_output', 'call_id' => 'call_002')
    expect(replayed_input.last['content'].first['text']).to start_with("keypress: This call didn't run")
  end

  it 'answers with a blank image and the reason when the screenshot fails' do
    failing = computer_tool('screenshot') { { error: 'The display is off' } }
    stub_turns([batched_call], finish)

    enable_computer.with_tools(*members('click', 'type', 'screenshot', screenshot: failing)).ask('Search')

    blank = RubyLLM::Protocols::Responses::Computer::BLANK_SCREENSHOT
    expect(replayed_input[2]['output']).to eq('type' => 'computer_screenshot', 'image_url' => blank)
    expect(replayed_input[3]['content'].first['text']).to eq('screenshot: The display is off No screenshot was taken.')
  end

  it 'answers with a blank image when a person declines the screenshot, with the failures that follow' do
    stub_turns([batched_call], finish)
    enable_computer.with_tools(*members('click', 'type', 'screenshot',
                                        click: computer_tool('click') { { error: 'The display is locked' } },
                                        screenshot: computer_tool('screenshot', approval: true)))

    chat.ask('Search')
    chat.pending_questions.first.decline
    chat.complete

    blank = RubyLLM::Protocols::Responses::Computer::BLANK_SCREENSHOT
    note = replayed_input.find { |item| item['content'].is_a?(Array) && item['content'].to_s.include?('screenshot:') }
    expect(replayed_input).to include(a_hash_including('type' => 'computer_call_output',
                                                       'output' => { 'type' => 'computer_screenshot',
                                                                     'image_url' => blank }))
    expect(note['content'].first['text']).to include('click: The display is locked', 'screenshot: The user denied')
  end

  it 'answers with a blank image when a person declines the screenshot with a note of their own' do
    stub_turns([batched_call], finish)
    enable_computer.with_tools(*members('click', 'type', 'screenshot',
                                        screenshot: computer_tool('screenshot', approval: true)))

    chat.ask('Search')
    chat.pending_questions.first.decline(reason: 'Screen capture is disabled')
    chat.complete

    note = replayed_input.find { |item| item['content'].is_a?(Array) && item['content'].to_s.include?('screenshot:') }
    expect(note['content'].first['text']).to include('Screen capture is disabled', 'No screenshot was taken.')
  end

  it 'replays the computer call to another model of the same provider' do
    stub_turns([batched_call], finish, finish)
    enable_computer.with_tools(*members('click', 'type', 'screenshot')).ask('Search')

    chat.with_model('gpt-5.4').ask('And now?')

    expect(replayed_input.map { |item| item['type'] }).to include('computer_call', 'computer_call_output')
    expect(replayed_input.map { |item| item['type'] }).not_to include('function_call')
  end

  it 'leaves raw output with no computer call out of the replay to another model' do
    protocol = RubyLLM::Protocols::Responses.allocate
    message = RubyLLM::Message.new(role: :assistant, content: 'Hi',
                                   raw_content: [{ 'type' => 'message', 'content' => [] }])

    expect(protocol.send(:portable_raw_content, message)).to be_nil
  end

  it 'keeps a computer call or a tool search for another model, each on its own' do
    protocol = RubyLLM::Protocols::Responses.allocate
    [{ 'type' => 'computer_call', 'call_id' => 'call_002' }, { 'type' => 'tool_search_call', 'id' => 'ts_1' }]
      .each do |item|
        message = RubyLLM::Message.new(role: :assistant, content: '', raw_content: [item])

        expect(protocol.send(:portable_raw_content, message)).to eq([item])
      end
  end

  it 'answers with a blank image and what the screenshot member returned when it returns no image' do
    stub_turns([batched_call], finish)

    enable_computer.with_tools(*members('click', 'type', 'screenshot', screenshot: computer_tool('screenshot') do
      'no image'
    end)).ask('Search')

    blank = RubyLLM::Protocols::Responses::Computer::BLANK_SCREENSHOT
    expect(replayed_input[2]['output']).to eq('type' => 'computer_screenshot', 'image_url' => blank)
    expect(replayed_input[3]['content'].first['text']).to eq('screenshot: no image No screenshot was taken.')
  end

  it 'renders a computer toolset turn of another provider as function calls' do
    click = RubyLLM::ToolCall.new(id: 'id_1', provider_call_id: 'toolu_1', name: 'left_click', namespace: 'computer',
                                  arguments: { 'coordinate' => [1, 2] })
    messages = [RubyLLM::Message.new(role: :user, content: 'Click'),
                RubyLLM::Message.new(role: :assistant, content: '', tool_calls: [click]),
                RubyLLM::Message.new(role: :tool, content: 'OK', tool_call_id: 'id_1', provider_call_id: 'toolu_1')]

    input = RubyLLM::Protocols::Responses.allocate.send(:render_conversation, messages)

    expect(input.map { |item| item[:type] }).to include('function_call', 'function_call_output')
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
