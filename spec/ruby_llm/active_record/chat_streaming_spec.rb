# frozen_string_literal: true

require 'rails_helper'
require 'ruby_llm/test_helper'
require 'ruby_llm/active_record/chat_streaming'
require_relative '../../support/ui_streams'

RSpec.describe RubyLLM::ActiveRecord::ChatStreaming do
  include_context 'with UI streams'

  let(:chat) { Chat.create!(model: model_for(:anthropic)) }
  let(:refund) do
    Class.new(RubyLLM::Tool) do
      def self.name = 'IssueRefund'

      description 'Refunds an order'
      requires_approval
      parameter :order_id
      define_method(:execute) { |order_id:| "Refunded #{order_id}" }
    end
  end

  let(:controller_class) do
    record = chat
    tool = refund
    stub_const('StreamingMessagesController', Class.new(ActionController::API) do
      define_method(:create) { stream_chat Chat.find(record.id).with_tools(tool), format: :ai_sdk }
      define_method(:summary) do
        found = Chat.find(record.id)
        stream_chat(found, format: :ai_sdk) { |stream| found.ask('Summarize', &stream) }
      end
      define_method(:show) { render json: RubyLLM::UIStream.messages(Chat.find(record.id), format: :ai_sdk) }
      define_method(:run) { stream_chat Chat.find(record.id).with_tools(tool), format: :ag_ui }
      define_method(:runs) { render json: RubyLLM::UIStream.messages(Chat.find(record.id), format: :ag_ui) }
    end)
  end

  def format_name = 'ai_sdk'

  def post(action, body)
    env = Rack::MockRequest.env_for('/chat', method: 'POST', input: JSON.generate(body),
                                             'CONTENT_TYPE' => 'application/json')
    controller_class.action(action).call(env)
  end

  def user_message(text)
    { 'id' => chat.id.to_s, 'messages' => [{ 'id' => 'u1', 'role' => 'user',
                                             'parts' => [{ 'type' => 'text', 'text' => text }] }] }
  end

  it 'streams the reply after the action returns, and saves it on the record' do
    stub_replies 'Hello there'

    status, headers, body = post(:create, user_message('Hi'))

    expect(status).to eq(200)
    expect(headers).to include('content-type' => 'text/event-stream', 'cache-control' => 'no-cache',
                               'x-vercel-ai-ui-message-stream' => 'v1')
    expect(chat.messages.count).to eq(0)

    text = read_stream(body)

    expect(events(text).map { |event| event['type'] }).to include('text-delta', 'finish')
    expect(chat.messages.reload.map(&:content)).to eq(['Hi', 'Hello there'])
  end

  it 'streams the reply to a server that asks for the whole body first, as Puma does' do
    stub_replies 'Hello there'
    body = post(:create, user_message('Hi')).last

    body.to_ary if body.respond_to?(:to_ary)

    expect(events(read_stream(body)).last).to include('type' => 'finish')
    expect(chat.messages.reload.map(&:content)).to eq(['Hi', 'Hello there'])
  end

  it "passes Rails' ETag and conditional GET middleware unread, even when the browser has an earlier stream" do
    stub_replies 'Fine.'
    app = Rack::ConditionalGet.new(Rack::ETag.new(controller_class.action(:summary)))
    earlier = app.call(Rack::MockRequest.env_for('/chat'))[1]
    conditions = { 'HTTP_IF_NONE_MATCH' => earlier['etag'], 'HTTP_IF_MODIFIED_SINCE' => 1.hour.from_now.httpdate }

    responses = conditions.map { |condition| app.call(Rack::MockRequest.env_for('/chat', [condition].to_h)) }

    expect(responses.map(&:first)).to eq([200, 200])
    expect(chat.messages.count).to eq(0)
    expect(events(read_stream(responses.last.last)).last).to include('type' => 'finish')
  end

  it 'carries an approval across requests and reloads' do
    stub_replies tool_call(:issue_refund, order_id: '42'), 'Refunded.'
    read_stream(post(:create, user_message('Refund order 42')).last)

    history = JSON.parse(controller_class.action(:show).call(Rack::MockRequest.env_for('/chat')).last.body)
    record_ui_stream(nil, history)
    approval = history.last['parts'].find { |part| part['state'] == 'approval-requested' }
    approval['state'] = 'approval-responded'
    approval['approval'] = approval['approval'].merge('approved' => true)

    text = read_stream(post(:create, 'id' => chat.id.to_s, 'messages' => history).last, history:)

    expect(events(text)).to include('type' => 'tool-output-available', 'toolCallId' => approval['toolCallId'],
                                    'output' => 'Refunded 42')
    expect(chat.messages.reload.last.content).to eq('Refunded.')
  end

  it 'sends a background call again before the result it ends with in a later request' do
    finished = {}
    run_tests = Class.new(RubyLLM::Tool) do
      def self.name = 'RunTests'

      background
      description 'Runs the test suite'
      define_method(:execute) { RubyLLM::Task.new(status_message: 'Build 12 started', data: { 'build_id' => 12 }) }
      define_method(:resume) { |task, **| finished.fetch(task.data['build_id'], task) }
    end
    stub_replies tool_call(:run_tests), 'Running.', 'Passed.'
    ask = lambda do |text|
      found = Chat.find(chat.id).with_tools(run_tests)
      input = RubyLLM::UIStream.parse(user_message(text), format: :ai_sdk)
      events(read_stream(RubyLLM::UIStream.new(found, input:)))
    end
    ask.call('Run the tests')
    finished[12] = 'All green'

    later = ask.call('How did it go?')

    id = RubyLLM::ActiveRecord::ToolCall.last.tool_call_id
    expect(later.select { |event| event['toolCallId'] }).to eq(
      [{ 'type' => 'tool-input-start', 'toolCallId' => id, 'toolName' => 'run_tests' },
       { 'type' => 'tool-input-available', 'toolCallId' => id, 'toolName' => 'run_tests', 'input' => {} },
       { 'type' => 'tool-output-available', 'toolCallId' => id, 'output' => 'All green' }]
    )
    expect(chat.messages.reload.last.content).to eq('Passed.')
  end

  it 'shows a declined call as denied when the page reloads' do
    stub_replies tool_call(:issue_refund, order_id: '42'), 'Not refunded.'
    read_stream(post(:create, user_message('Refund order 42')).last)
    history = JSON.parse(controller_class.action(:show).call(Rack::MockRequest.env_for('/chat')).last.body)
    approval = history.last['parts'].find { |part| part['state'] == 'approval-requested' }
    approval['state'] = 'approval-responded'
    approval['approval'] = approval['approval'].merge('approved' => false)
    read_stream(post(:create, 'id' => chat.id.to_s, 'messages' => history).last, history:)

    reloaded = JSON.parse(controller_class.action(:show).call(Rack::MockRequest.env_for('/chat')).last.body)
    record_ui_stream(nil, reloaded)

    expect(reloaded.last['parts'].find { |part| part['toolCallId'] == approval['toolCallId'] })
      .to include('state' => 'output-denied', 'approval' => { 'id' => approval['toolCallId'], 'approved' => false })
  end

  it 'reads a decline made on the same record, and a later approval of another call' do
    stub_replies tool_call(:issue_refund, order_id: '42'), 'Not refunded.', tool_call(:issue_refund, order_id: '7')
    found = Chat.find(chat.id).with_tools(refund)
    found.ask('Refund order 42')
    first = found.pending_questions.sole
    found.decline(first)
    found.complete
    found.ask('Refund order 7')
    second = found.pending_questions.sole
    found.answer(second)

    parts = RubyLLM::UIStream.messages(found, format: :ai_sdk).flat_map { |message| message[:parts] }

    expect(parts.find { |part| part[:toolCallId] == first.tool_call.id }).to include(state: 'output-denied')
    expect(parts.find { |part| part[:toolCallId] == second.tool_call.id }).not_to include(state: 'output-denied')
  end

  it 'tells the front end when another request is answering the chat' do
    Chat.where(id: chat.id).update_all(claim_token: 'other', claimed_until: 10.minutes.from_now)
    body = +''

    post(:create, user_message('Hi')).last.each { |text| body << text }

    expect(events(body).map { |event| event['type'] }).to eq(%w[start error])
    expect(events(body).last['errorText']).to eq(RubyLLM::UIStream::BUSY)
  end

  it 'stops only its own run when the front end goes away' do
    stub_replies 'One two three four'
    writes = 0

    post(:create, user_message('Count')).last.each do
      writes += 1
      raise IOError, 'closed stream' if writes == 3
    end

    expect(chat.messages.reload.last).to be_cancelled
    expect(chat.reload[:cancelled]).to be_falsey
  end

  it "stops listening to the record's chat once the stream ends, keeping the callbacks that save its messages" do
    stub_replies 'Hello there'
    callbacks = -> { chat.to_llm.instance_variable_get(:@callbacks).values.flatten }
    saving = callbacks.call
    input = RubyLLM::UIStream.parse(user_message('Hi'), format: :ai_sdk)

    read_stream(RubyLLM::UIStream.new(chat, input:))

    expect(callbacks.call).to eq(saving)
    expect(chat.messages.reload.map(&:content)).to eq(['Hi', 'Hello there'])
  end

  it 'serializes a chat that is not saved yet' do
    expect(RubyLLM::UIStream.messages(Chat.new(model: model_for(:anthropic)), format: :ai_sdk)).to eq([])
  end

  it 'reads no declines from tool call rows without an approval column' do
    names = RubyLLM::ActiveRecord::ToolCall.column_names - ['approval']
    allow(RubyLLM::ActiveRecord::ToolCall).to receive(:column_names).and_return(names)
    allow(RubyLLM::ActiveRecord::ToolCall).to receive(:uncached)

    expect(chat.persisted_denied_tool_call_ids(['call_1'])).to eq([])
    expect(RubyLLM::ActiveRecord::ToolCall).not_to have_received(:uncached)
  end

  it 'runs the chat with a block' do
    stub_replies 'A summary'

    text = read_stream(post(:summary, {}).last)

    expect(events(text).map { |event| event['type'] }).to include('text-delta')
    expect(chat.messages.reload.first.content).to eq('Summarize')
  end

  context 'with AG-UI' do
    def format_name = 'ag_ui'

    def run_input(**fields)
      { 'threadId' => chat.id.to_s, 'runId' => SecureRandom.uuid, 'messages' => [], 'tools' => [], 'context' => [],
        'state' => {}, 'forwardedProps' => {}, **fields }
    end

    it 'carries an approval across runs and reloads' do
      stub_replies tool_call(:issue_refund, order_id: '42'), 'Refunded.'
      user = { 'id' => 'u1', 'role' => 'user', 'content' => 'Refund order 42' }
      first = events(read_stream(post(:run, run_input('messages' => [user])).last))
      interrupt = first.last['outcome']['interrupts'].sole

      history = JSON.parse(controller_class.action(:runs).call(Rack::MockRequest.env_for('/chat')).last.body)
      record_ui_stream(nil, history)
      resume = [{ 'interruptId' => interrupt['id'], 'status' => 'resolved', 'payload' => { 'approved' => true } }]
      later = events(read_stream(post(:run, run_input('messages' => history, 'resume' => resume)).last))

      expect(history.map { |message| message['id'] }).to eq(chat.messages.first(2).map { |message| message.id.to_s })
      expect(history.last['toolCalls'].sole['id']).to eq(interrupt['toolCallId'])
      expect(later).to include('type' => 'TOOL_CALL_RESULT', 'toolCallId' => interrupt['toolCallId'],
                               'content' => 'Refunded 42', 'messageId' => a_kind_of(String), 'role' => 'tool')
      expect(chat.messages.reload.last.content).to eq('Refunded.')
    end
  end

  it 'answers a body the protocol does not describe with a 400' do
    expect { post(:create, {}) }.to raise_error(ActionController::BadRequest, 'The request has no messages.')
  end
end
