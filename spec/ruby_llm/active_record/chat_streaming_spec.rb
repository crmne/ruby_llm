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
