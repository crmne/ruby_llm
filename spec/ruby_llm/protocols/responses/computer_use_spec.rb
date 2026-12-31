# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Responses::ComputerUse do
  include_context 'with configured RubyLLM'

  let(:model) { model_for(:openai) }
  let(:requests) { [] }
  let(:driver) do
    Class.new do
      def width = 1280
      def height = 800
      def events = @events ||= []

      def perform(action, **options)
        events << [action, options]
      end

      def screenshot
        events << :screenshot
        RubyLLM::Attachment.new(StringIO.new('screen'), filename: 'screen.png')
      end
    end.new
  end
  let(:computer) { RubyLLM::Computer.new(driver) }
  let(:chat) { RubyLLM.chat(model:, provider: :openai, protocol: :responses).with_tools(computer) }

  def checks
    [{ 'id' => 'check_1', 'code' => 'unusual_activity', 'message' => 'Continue?' }]
  end

  def answer
    [{ type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'Done' }] }]
  end

  def computer_call(actions = [{ type: 'screenshot' }], **fields)
    { type: 'computer_call', id: 'cu_item', call_id: 'call_1', actions:, status: 'completed',
      pending_safety_checks: [], **fields }
  end

  def stub_turns(*outputs)
    stub_request(:post, 'https://api.openai.com/v1/responses').to_return do |request|
      requests << JSON.parse(request.body)
      output = outputs.shift or raise 'Unexpected request'
      { body: JSON.generate(id: 'resp_fixture', model:, status: 'completed', output:),
        headers: { 'Content-Type' => 'application/json' } }
    end
  end

  def stub_stream(*events)
    stub_request(:post, 'https://api.openai.com/v1/responses')
      .to_return(body: events.map { |event| "data: #{JSON.generate(event)}\n\n" }.join,
                 headers: { 'Content-Type' => 'text/event-stream' })
  end

  def function(name)
    klass = Class.new(RubyLLM::Tool)
    klass.define_singleton_method(:tool_name) { name }
    klass.define_method(:execute) { 'Function result' }
    klass.new
  end

  def stub_computer_batch(*ids)
    stub_request(:get, 'https://api.openai.com/v1/batches/batch_1')
      .to_return_json(body: { id: 'batch_1', status: 'completed', endpoint: '/v1/responses', output_file_id: 'output' })
    body = { model:, status: 'completed', output: [computer_call] }
    lines = ids.map { |id| JSON.generate(custom_id: id, response: { status_code: 200, body: }) }
    stub_request(:get, 'https://api.openai.com/v1/files/output/content').to_return(body: lines.join("\n"))
  end

  it 'routes out-of-order batch results to the computer registered on each chat' do
    screenshot = Class.new(RubyLLM::Tool) do
      namespace 'computer'
      def self.tool_name = 'screenshot'
      def execute = 'Captured'
    end
    legacy = RubyLLM.chat(model:, provider: :openai, protocol: :responses)
                    .with_provider_tools({ type: 'computer' }).with_tools(screenshot)
    allow(legacy.provider).to receive(:upload_file).and_return(instance_double(RubyLLM::UploadedFile, id: 'input'))
    stub_request(:post, 'https://api.openai.com/v1/batches')
      .to_return_json(body: { id: 'batch_1', status: 'validating' })
    stub_computer_batch('1', '0')

    batch = RubyLLM.batch([legacy.ask_later('Inspect'), chat.ask_later('Inspect')])
    individual, native = batch.refresh.messages

    expect(native.tool_calls.first).to have_attributes(namespace: 'computer', name: 'actions')
    expect(individual.tool_calls.first).to have_attributes(namespace: 'computer', name: 'screenshot')
    expect(driver.events).to be_empty
    chat.run_tools
    expect(driver.events).to eq([:screenshot])
    legacy.run_tools
    expect(legacy.messages.last.content).to eq('Captured')
  end

  it 'keeps individual actions when a batch is loaded by ID without its chats' do
    stub_computer_batch('0')
    message = RubyLLM::Batch.find('batch_1', provider: :openai).messages.first

    expect(message.tool_calls.first).to have_attributes(namespace: 'computer', name: 'screenshot')
  end

  it 'runs an ordered batch and replays the native items with one screenshot and no remote state' do
    actions = [
      { type: 'click', x: 1, y: 2, button: 'left' }, { type: 'type', text: 'penguin' },
      { type: 'double_click', x: 3, y: 4, keys: ['SHIFT'] }, { type: 'move', x: 5, y: 6 },
      { type: 'drag', path: [{ x: 5, y: 6 }, { x: 7, y: 8 }], keys: ['ALT'] },
      { type: 'scroll', x: 7, y: 8, scroll_x: 0, scroll_y: -20 }, { type: 'keypress', keys: %w[CTRL A] },
      { type: 'wait' }, { type: 'screenshot' }
    ]
    output = [{ type: 'reasoning', id: 'rs_1', summary: [], encrypted_content: 'signature' }, computer_call(actions)]
    stub_turns(output, answer)

    expect(chat.ask('Inspect').content).to eq('Done')

    expected = [
      [:click, { x: 1, y: 2, button: :left, count: 1, keys: [] }],
      [:type, { text: 'penguin' }],
      [:click, { x: 3, y: 4, button: :left, count: 2, keys: ['SHIFT'] }],
      [:move, { x: 5, y: 6, keys: [] }],
      [:drag, { path: [[5, 6], [7, 8]], keys: ['ALT'] }],
      [:scroll, { x: 7, y: 8, delta_x: 0, delta_y: -20, keys: [] }],
      [:keypress, { keys: %w[CTRL A] }], [:wait, { seconds: 0.5 }], :screenshot
    ]
    expect(driver.events).to eq(expected)
    reply = chat.messages[1]
    expect(reply.finish_reason).to eq(:tool_calls)
    expect(reply.server_tool_calls).to be_empty
    call = reply.tool_calls.first
    expect(call).to have_attributes(namespace: 'computer', name: 'actions', provider_call_id: 'call_1', remote?: false)
    expect(chat.messages[2].tool_call_id).to eq(call.id)
    expect(requests.first['tools']).to eq([{ 'type' => 'computer' }])
    expect(requests.last['store']).to be(false)
    expect(requests.last).not_to have_key('previous_response_id')
    result = { 'type' => 'computer_call_output', 'call_id' => 'call_1',
               'output' => { 'type' => 'computer_screenshot', 'image_url' => 'data:image/png;base64,c2NyZWVu',
                             'detail' => 'original' } }
    expect(requests.last['input'].drop(1)).to eq([*JSON.parse(JSON.generate(output)), result])
  end

  it 'waits for explicit approval before acting and acknowledges the checks alongside the screenshot' do
    item = computer_call([{ type: 'click', button: 'wheel', x: 1, y: 2 }], pending_safety_checks: checks)
    stub_turns([item], answer)

    chat.ask('Inspect')

    expect(driver.events).to be_empty
    expect(requests.size).to eq(1)
    expect(chat.render[:input]).to contain_exactly(a_hash_including(role: 'user'))
    question = chat.pending_questions.find(&:approval?)
    expect(question.tool_call.arguments['pending_safety_checks']).to eq(checks)
    chat.approve(question).complete
    expect(driver.events).to eq([[:click, { x: 1, y: 2, button: :middle, count: 1, keys: [] }], :screenshot])
    expect(requests.last['input'].last)
      .to include('type' => 'computer_call_output', 'acknowledged_safety_checks' => checks)
  end

  it 'requires provider confirmation even when a custom resolver approves every call' do
    reviewed = Class.new(RubyLLM::Computer) do
      requires_approval
      def approval_resolver = ->(_call) { true }
    end
    stub_turns([computer_call(pending_safety_checks: checks)], answer)

    chat.with_tools(reviewed.new(driver)).ask('Inspect')
    expect(chat).to be_waiting
    expect(driver.events).to be_empty
    expect(requests.size).to eq(1)

    chat.approve(chat.pending_questions.first).complete
    expect(driver.events).to eq([:screenshot])
    expect(requests.last['input'].last['acknowledged_safety_checks']).to eq(checks)
  end

  it 'rejects edits before approving a batch or acknowledging its safety checks' do
    stub_turns([computer_call([{ type: 'type', text: 'draft' }], pending_safety_checks: checks)], answer)
    chat.ask('Fill the form')
    question = chat.pending_questions.find(&:approval?)
    edited = question.tool_call.arguments.merge('actions' => [{ 'type' => 'type', 'text' => 'Luna' }])

    expect { chat.approve(question, arguments: edited) }.to raise_error(ArgumentError, /Computer actions/)
    expect(chat).to be_waiting
    expect(driver.events).to be_empty
    expect(requests.size).to eq(1)

    chat.approve(question).complete
    expect(driver.events).to eq([[:type, { text: 'draft' }], :screenshot])
  end

  it 'stops the batch before taking a screenshot when the driver refuses an action' do
    allow(driver).to receive(:perform).with(:type, text: 'Luna').and_return(error: 'Input refused')
    stub_turns([computer_call([{ type: 'type', text: 'Luna' }, { type: 'keypress', keys: ['Enter'] }])])
    expect { chat.ask('Save') }.to raise_error(RubyLLM::Error, /requires a screenshot/)
    expect(driver.events).to be_empty
    expect(requests.size).to eq(1)
  end

  it 'never reports a denial as a successful computer action' do
    stub_turns([computer_call(pending_safety_checks: checks)])
    chat.ask('Inspect')
    chat.decline(chat.pending_questions.find(&:approval?))

    expect { chat.complete }.to raise_error(RubyLLM::Error, /requires a screenshot/)
    expect(driver.events).to be_empty
    expect(requests.size).to eq(1)
  end

  it 'rejects malformed safety checks before a driver can run' do
    stub_turns([computer_call(pending_safety_checks: false)])

    expect { chat.ask('Inspect') }.to raise_error(RubyLLM::Error, /safety checks/)
    expect(driver.events).to be_empty
  end

  it 'does not acknowledge a safety check when the tool produces text instead of a screenshot' do
    stub_turns([computer_call(pending_safety_checks: checks)])
    reply = chat.ask_later('Inspect').generate
    chat.add_message(role: :tool, content: 'No screenshot', tool_call_id: reply.tool_calls.first.id)

    expect { chat.render }.to raise_error(RubyLLM::Error, /requires a screenshot/)
    expect(requests.size).to eq(1)
  end

  it 'keeps an ordinary function named computer separate, even when forced' do
    stub_turns([{ type: 'function_call', name: 'computer', call_id: 'fn', arguments: '{}' }], answer)
    chat.with_tools(nil).with_tools(function('computer')).with_tool_options(choice: :computer).ask('Inspect')

    expect(requests.first['tools'].first).to include('type' => 'function', 'name' => 'computer')
    expect(requests.first['tool_choice']).to eq('type' => 'function', 'name' => 'computer')
    expect(requests.last['input'].last).to include('type' => 'function_call_output', 'output' => 'Function result')
    expect(driver.events).to be_empty
  end

  it 'never dispatches a function named computer to the native driver' do
    args = JSON.generate(actions: [{ type: 'screenshot' }])
    stub_turns([{ type: 'function_call', name: 'computer', call_id: 'fn', arguments: args }], answer)

    chat.ask('Inspect')

    expect(requests.last['input'].last).to include('type' => 'function_call_output', 'call_id' => 'fn')
    expect(driver.events).to be_empty
  end

  it 'routes a computer call and a function named computer_actions to separate tools' do
    ordinary = { type: 'function_call', name: 'computer_actions', call_id: 'fn', arguments: '{}' }
    stub_turns([computer_call, ordinary], answer)

    chat.with_tools(function('computer_actions')).ask('Inspect')

    expect(driver.events).to eq([:screenshot])
    screenshot, result = requests.last['input'].last(2)
    expect(screenshot).to include('type' => 'computer_call_output', 'call_id' => 'call_1')
    expect(result).to include('type' => 'function_call_output', 'call_id' => 'fn', 'output' => 'Function result')
  end

  it 'does not bind a function posing as the reserved computer member' do
    stub_turns([{ type: 'function_call', name: 'actions', namespace: 'computer', call_id: 'fn', arguments: '{}' }])

    expect { chat.ask('Inspect') }.to raise_error(RubyLLM::Error, /function call cannot invoke/)
    expect(driver.events).to be_empty
  end

  it 'forces the native computer tool by its type' do
    expect(chat.with_tool_options(choice: computer).render[:tool_choice]).to eq(type: 'computer')
  end

  it 'does not infer a native tool choice from the name alone' do
    choice = RubyLLM::Protocols::Responses::Tools.build_tool_choice(:computer)
    expect(choice).to eq(type: 'function', name: :computer)
  end

  it 'waits for the complete stream and preserves the order of mixed calls and their results' do
    item = computer_call
    other = { type: 'function_call', name: 'lookup', call_id: 'call_2', arguments: '{}' }
    stub_stream(
      { type: 'response.output_item.added', output_index: 0, item: item.merge(actions: [], status: 'in_progress') },
      { type: 'response.output_item.done', output_index: 0, item: },
      { type: 'response.output_item.added', output_index: 1, item: other.merge(arguments: '') },
      { type: 'response.function_call_arguments.delta', output_index: 1, delta: '{}' },
      { type: 'response.output_item.done', output_index: 1, item: other },
      { type: 'response.completed', response: { model:, status: 'completed', output: [item, other] } }
    )
    chunks = []
    reply = chat.with_tools(function('lookup')).ask_later('Inspect').generate { |chunk| chunks << chunk }

    expect(reply.finish_reason).to eq(:tool_calls)
    expect(reply.server_tool_calls).to be_empty
    expect(reply.tool_calls.map(&:name)).to eq(%w[actions lookup])
    native = chunks.flat_map { |chunk| chunk.tool_calls.select(&:namespace) }
    expect(native.map(&:id)).to eq([reply.tool_calls.first.id])
    chat.run_tools
    expect(driver.events).to eq([:screenshot])
    input = JSON.parse(JSON.generate(chat.render[:input]))
    expect(input.drop(1).map { |entry| entry['type'] })
      .to eq(%w[computer_call function_call computer_call_output function_call_output])
    expect(input.last(2).map { |entry| entry['call_id'] }).to eq(%w[call_1 call_2])
  end

  it 'neither executes nor replays a computer call from an incomplete stream after an item done event' do
    item = computer_call([{ type: 'type', text: 'partial' }])
    reasoning = { type: 'reasoning', id: 'rs_1', summary: [], encrypted_content: 'signature' }
    stub_stream({ type: 'response.output_item.done', output_index: 0, item: reasoning },
                { type: 'response.output_item.done', output_index: 1, item: },
                { type: 'response.incomplete', response: { model:, status: 'incomplete', output: [reasoning, item],
                                                           incomplete_details: { reason: 'max_output_tokens' } } })

    reply = chat.ask_later('Inspect').generate { |_chunk| nil }

    expect(reply.finish_reason).to eq(:max_tokens)
    expect(reply.tool_calls).to be_empty
    stub_turns(answer)
    chat.ask('Continue')
    expect(requests.last['input'].map { |entry| entry['role'] }).to eq(%w[user user])
    expect(reply.raw_content.map { |entry| entry['type'] }).to eq(%w[reasoning computer_call])
    expect(driver.events).to be_empty
  end

  it 'keeps an earlier screenshot pair when an incomplete response reuses its call ID' do
    stub_turns([computer_call], answer)
    chat.ask('Inspect')
    partial = computer_call([{ type: 'type', text: 'partial' }], id: 'cu_partial')
    stub_request(:post, 'https://api.openai.com/v1/responses')
      .to_return_json(body: { model:, status: 'incomplete', output: [partial],
                              incomplete_details: { reason: 'max_output_tokens' } })
    expect(chat.ask('Type').finish_reason).to eq(:max_tokens)

    stub_turns(answer)
    chat.ask('Continue')
    pair = requests.last['input'].select { |entry| entry['call_id'] == 'call_1' }
    expect(pair.map { |entry| entry['type'] }).to eq(%w[computer_call computer_call_output])
    expect(pair.first['id']).to eq('cu_item')
    expect(driver.events).to eq([:screenshot])
  end

  it 'does not turn an unfinished item into a tool call' do
    stub_turns([computer_call(status: 'in_progress')])

    expect(chat.ask('Inspect').tool_calls).to be_empty
    expect(driver.events).to be_empty
  end

  it 'keeps shared reasoning when an unfinished computer call precedes a function call' do
    reasoning = { type: 'reasoning', id: 'rs_1', summary: [], encrypted_content: 'signature' }
    lookup = { type: 'function_call', name: 'lookup', call_id: 'call_2', arguments: '{}' }
    stub_turns([reasoning, computer_call(status: 'in_progress'), lookup], answer)

    chat.with_tools(function('lookup')).ask('Inspect')

    input = requests.last['input'].drop(1)
    expect(input.map { |entry| entry['type'] }).to eq(%w[reasoning function_call function_call_output])
    expect(input.first).to eq(reasoning.transform_keys(&:to_s))
    expect(driver.events).to be_empty
  end

  it 'keeps shared reasoning for a completed computer call after an unfinished one' do
    reasoning = { type: 'reasoning', id: 'rs_1', summary: [], encrypted_content: 'signature' }
    screenshot = computer_call(id: 'cu_done', call_id: 'call_2')
    stub_turns([reasoning, computer_call(status: 'in_progress'), screenshot], answer)

    chat.ask('Inspect')

    input = requests.last['input'].drop(1)
    expect(input.map { |entry| entry['type'] }).to eq(%w[reasoning computer_call computer_call_output])
    expect(input.drop(1).map { |entry| entry['call_id'] }).to eq(%w[call_2 call_2])
    expect(driver.events).to eq([:screenshot])
  end

  it 'drops all reasoning used only by an unfinished call before the next reasoning block' do
    reasoning = { type: 'reasoning', id: 'rs_1', summary: [], encrypted_content: 'signature' }
    lookup = { type: 'function_call', name: 'lookup', call_id: 'call_2', arguments: '{}' }
    stub_turns([reasoning, reasoning.merge(id: 'rs_2'), computer_call(status: 'in_progress'),
                reasoning.merge(id: 'rs_3'), lookup], answer)

    chat.with_tools(function('lookup')).ask('Inspect')

    input = requests.last['input'].drop(1)
    expect(input.map { |entry| entry['type'] }).to eq(%w[reasoning function_call function_call_output])
    expect(input.first['id']).to eq('rs_3')
  end

  it 'ignores an unfinished computer call even when a function call is ready' do
    lookup = { type: 'function_call', name: 'lookup', call_id: 'call_2', arguments: '{}' }
    reasoning = { type: 'reasoning', id: 'rs_1', summary: [], encrypted_content: 'signature' }
    stub_turns([reasoning, lookup, reasoning.merge(id: 'rs_2'), computer_call(status: 'in_progress')], answer)

    reply = chat.with_tools(function('lookup')).ask_later('Inspect').generate

    expect(reply.finish_reason).to eq(:tool_calls)
    expect(reply.tool_calls.map(&:name)).to eq(['lookup'])
    chat.complete
    input = requests.last['input'].drop(1)
    expect(input.map { |entry| entry['type'] }).to eq(%w[reasoning function_call function_call_output])
    expect(input.first['id']).to eq('rs_1')
  end

  it 'rejects a missing call ID instead of using the output item ID' do
    stub_turns([computer_call.except(:call_id)])

    expect { chat.ask('Inspect') }.to raise_error(RubyLLM::Error, /call_id/)
    expect(driver.events).to be_empty
  end

  it 'replays a restored call without raw content using the original call ID' do
    stub_turns([computer_call])
    reply = chat.ask_later('Inspect').generate
    chat.messages = [chat.messages.first, reply.with(content: 'Checking.')]
    chat.run_tools

    item, result = chat.render[:input].last(2)
    expect(item).to include(type: 'computer_call', call_id: 'call_1', actions: [{ 'type' => 'screenshot' }])
    expect(result).to include(type: 'computer_call_output', call_id: 'call_1')
  end

  it 'keeps computer calls but drops model-specific reasoning when changing models' do
    reasoning = { 'type' => 'reasoning', 'encrypted_content' => 'signature' }
    item = computer_call.stringify_keys
    message = RubyLLM::Message.new(role: :assistant, raw_content: [reasoning, item])
    plain = RubyLLM::Message.new(role: :assistant, raw_content: [reasoning])
    protocol = RubyLLM::Protocols::Responses::Chat
    expect(protocol.portable_raw_content(message)).to eq([item])
    expect(protocol.portable_raw_content(plain)).to be_nil
  end

  it 'requires an actions array, not a legacy single action' do
    stub_turns([computer_call.except(:actions).merge(action: { type: 'screenshot' })])

    expect { chat.ask('Inspect') }.to raise_error(RubyLLM::Error, /batch of computer actions/)
    expect(driver.events).to be_empty
  end

  [nil, { type: 'close' }, { type: 'move', x: 3 }, { type: 'drag', path: [] },
   { type: 'drag', path: [{ x: 1, y: 2 }, nil] }, { type: 'keypress', keys: [] },
   { type: 'type' }, { type: 'click', button: 'unknown', x: 1, y: 1 }, { type: 'move', keys: 'ALT' }].each do |action|
    it "rejects #{action.inspect} before executing the valid prefix of the batch" do
      stub_turns([computer_call([{ type: 'type', text: 'prefix' }, action])])

      expect { chat.ask('Inspect') }.to raise_error(RubyLLM::Error, /computer/)
      expect(driver.events).to be_empty
    end
  end
end
