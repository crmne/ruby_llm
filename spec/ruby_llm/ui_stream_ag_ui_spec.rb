# frozen_string_literal: true

require 'spec_helper'
require 'ruby_llm/test_helper'
require_relative '../support/ui_streams'

RSpec.describe RubyLLM::UIStream do
  include_context 'with UI streams'

  let(:runs) { [] }
  let(:chat) { RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic) }

  let(:weather) do
    Class.new(RubyLLM::Tool) do
      def self.name = 'Weather'

      description 'Gets the weather'
      parameter :city
      define_method(:execute) { |city:| "Sunny in #{city}" }
    end
  end

  let(:refund) do
    done = runs
    Class.new(RubyLLM::Tool) do
      def self.name = 'IssueRefund'

      description 'Refunds an order'
      requires_approval
      parameter :order_id
      define_method(:execute) do |order_id:|
        done << order_id
        "Refunded #{order_id}"
      end
    end
  end

  let(:seat) do
    Class.new(RubyLLM::Tool) do
      def self.name = 'PickSeat'

      description 'Asks for a seat'
      define_method(:execute) { "Seat #{ask('Window or aisle?', choices: %w[window aisle])}" }
    end
  end

  def format_name = 'ag_ui'

  def run_input(content = nil, resume: nil)
    messages = content ? [{ 'id' => 'u1', 'role' => 'user', 'content' => content }] : []
    { 'threadId' => 'thread-1', 'runId' => "run-#{SecureRandom.hex(2)}", 'messages' => messages,
      'tools' => [], 'context' => [], 'state' => {}, 'forwardedProps' => {}, 'resume' => resume }.compact
  end

  def stream_for(body)
    described_class.new(chat, input: described_class.parse(body, format: :ag_ui))
  end

  def types(body) = events(body).map { |event| event['type'] }

  def resolve(question, payload) = [{ 'interruptId' => question.id, 'status' => 'resolved', 'payload' => payload }]

  def ask_for_refund
    stub_replies tool_call(:issue_refund, order_id: '42'), 'Refunded.'
    chat.with_tools(refund)
    events(read_stream(stream_for(run_input('Refund order 42'))))
  end

  it 'streams a reply as one run with a text message and its usage' do
    stub_replies 'Hello there'

    request = run_input('Hi')
    stream_input_run_id = request['runId']
    stream = stream_for(request)
    body = read_stream(stream)

    expect(stream.headers).to include('content-type' => 'text/event-stream')
    expect(types(body)).to eq(%w[RUN_STARTED TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_CONTENT
                                 TEXT_MESSAGE_END RUN_FINISHED])
    expect(events(body).first).to include('threadId' => 'thread-1', 'runId' => stream_input_run_id)
    expect(events(body).last).to include('outcome' => { 'type' => 'success' },
                                         'usage' => [{ 'model' => chat.model.id, 'inputTokens' => 1,
                                                       'outputTokens' => 1 }])
  end

  it 'streams tool calls under the text that made them, with their results' do
    stub_replies tool_call(:weather, city: 'Berlin'), 'Sunny.'
    chat.with_tools(weather)

    found = events(read_stream(stream_for(run_input([{ 'type' => 'text', 'text' => 'Weather?' }]))))

    expect(found.map { |event| event['type'] }).to eq(
      %w[RUN_STARTED TOOL_CALL_START TOOL_CALL_ARGS TOOL_CALL_END TOOL_CALL_RESULT TEXT_MESSAGE_START
         TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED]
    )
    expect(found.find { |event| event['type'] == 'TOOL_CALL_ARGS' }['delta']).to eq('{"city":"Berlin"}')
    expect(found.find { |event| event['type'] == 'TOOL_CALL_RESULT' }['content']).to eq('Sunny in Berlin')
  end

  it 'puts each tool call under the text message of its response' do
    berlin = tool_call(:weather, city: 'Berlin')
    paris = tool_call(:weather, city: 'Paris')
    replies = [RubyLLM::Message.new(role: :assistant, content: 'Checking.', tool_calls: { berlin.id => berlin }),
               RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { paris.id => paris }),
               RubyLLM::Message.new(role: :assistant, content: 'Sunny in both.')]
    allow(chat.provider).to receive(:complete) do |*, &block|
      reply = replies.shift
      block.call(RubyLLM::Chunk.new(role: :assistant, thinking: RubyLLM::Thinking.build(text: 'Hmm'), index: 0))
      block.call(RubyLLM::Chunk.new(role: :assistant, content: reply.content, index: 1)) unless reply.content.empty?
      reply
    end
    chat.with_tools(weather)

    found = events(read_stream(stream_for(run_input('Weather in Berlin and Paris?'))))
    text = found.find { |event| event['type'] == 'TEXT_MESSAGE_START' }['messageId']
    reasoning = found.filter_map { |event| event['messageId'] if event['type'] == 'REASONING_START' }
    parents = found.filter_map { |event| event['parentMessageId'] }

    expect(parents.first).to eq(text)
    expect(parents.last).not_to eq(text)
    expect(reasoning).not_to include(parents.last)
  end

  it 'ends the run with an approval as an interrupt, after a snapshot of the messages' do
    found = ask_for_refund
    approval = chat.pending_questions.sole

    expect(found.last(2).map { |event| event['type'] }).to eq(%w[MESSAGES_SNAPSHOT RUN_FINISHED])
    expect(found[-2]['messages'].map { |message| message['role'] }).to eq(%w[user assistant])
    expect(found.last['outcome']).to eq(
      'type' => 'interrupt',
      'interrupts' => [{ 'id' => approval.id, 'reason' => 'tool_call', 'toolCallId' => approval.tool_call.id,
                         'message' => 'Approve issue_refund?',
                         'responseSchema' => JSON.parse(JSON.generate(RubyLLM::UIStream::AGUI::APPROVAL_SCHEMA)),
                         'metadata' => { 'ag-ui:tool-execution' => 'server' } }]
    )
  end

  it 'leaves out files the provider keeps, live and on reload' do
    kept = RubyLLM::UploadedFile.new(id: 'file-123', filename: 'receipt.png', mime_type: 'image/png')
    chat.add_message(role: :user, content: 'Read it', attachments: [kept])

    found = ask_for_refund

    expect(found.last(2).map { |event| event['type'] }).to eq(%w[MESSAGES_SNAPSHOT RUN_FINISHED])
    expect(found[-2]['messages'].first).to include('role' => 'user', 'content' => 'Read it')
    expect(described_class.messages(chat, format: :ag_ui).first)
      .to eq(id: 'message-0', role: 'user', content: 'Read it')
  end

  it 'runs an approved call when the next run resumes, with only its result' do
    ask_for_refund
    approval = chat.pending_questions.sole

    found = events(read_stream(stream_for(run_input(resume: resolve(approval, 'approved' => true)))))

    expect(runs).to eq(['42'])
    expect(found.map { |event| event['type'] }).to eq(
      %w[RUN_STARTED TOOL_CALL_RESULT TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED]
    )
    expect(found[1]).to include('toolCallId' => approval.tool_call.id, 'content' => 'Refunded 42')
  end

  it 'declines a call the person refuses, with their reason' do
    ask_for_refund
    approval = chat.pending_questions.sole

    decision = { 'approved' => false, 'reason' => 'Shipped already' }
    found = events(read_stream(stream_for(run_input(resume: resolve(approval, decision)))))

    expect(runs).to be_empty
    expect(found[1]).to include('type' => 'TOOL_CALL_RESULT', 'content' => '{"error":"Shipped already"}')
  end

  it 'declines a call whose interrupt the person cancels' do
    ask_for_refund
    approval = chat.pending_questions.sole

    read_stream(stream_for(run_input(resume: [{ 'interruptId' => approval.id, 'status' => 'cancelled' }])))

    expect(runs).to be_empty
    expect(chat.pending_questions).to be_empty
  end

  it 'ends the run with an error for an approval without a decision' do
    ask_for_refund
    approval = chat.pending_questions.sole
    body = +''

    stream = stream_for(run_input(resume: resolve(approval, {})))

    expect { stream.each { |text| body << text } }.to raise_error(ArgumentError)
    expect(events(body).last).to eq('type' => 'RUN_ERROR', 'message' => 'An approval takes approved: true or false.')
    record_ui_stream(body, nil)
  end

  it 'records none of a resume when one of its answers is refused' do
    calls = [tool_call(:issue_refund, order_id: '42'), tool_call(:issue_refund, order_id: '43')]
    replies = [RubyLLM::Message.new(role: :assistant, content: '', tool_calls: calls.to_h { |call| [call.id, call] }),
               RubyLLM::Message.new(role: :assistant, content: 'Refunded both.')]
    allow(chat.provider).to receive(:complete) { replies.shift }
    chat.with_tools(refund)
    read_stream(stream_for(run_input('Refund orders 42 and 43')))
    first, second = chat.pending_questions

    expect { stream_for(run_input(resume: resolve(first, 'approved' => true) + resolve(second, {}))).each { nil } }
      .to raise_error(ArgumentError, 'An approval takes approved: true or false.')
    expect(chat.pending_questions.map(&:id)).to eq([first.id, second.id])

    read_stream(stream_for(run_input(resume: resolve(first, 'approved' => true) + resolve(second, 'approved' => true))))

    expect(runs).to eq(%w[42 43])
  end

  it 'asks a question as an interrupt and answers it from the resume' do
    stub_replies tool_call(:pick_seat), 'Booked.'
    chat.with_tools(seat)
    found = events(read_stream(stream_for(run_input('Book me a seat'))))
    question = chat.pending_questions.sole

    expect(found.last['outcome']['interrupts'].sole).to include(
      'id' => question.id, 'reason' => 'input_required', 'message' => 'Window or aisle?',
      'toolCallId' => question.tool_call.id,
      'responseSchema' => { 'type' => 'object', 'required' => ['answer'],
                            'properties' => { 'answer' => { 'type' => 'string', 'enum' => %w[window aisle] } } }
    )

    later = events(read_stream(stream_for(run_input(resume: resolve(question, 'answer' => 'aisle')))))

    expect(later.find { |event| event['type'] == 'TOOL_CALL_RESULT' }['content']).to eq('Seat aisle')
  end

  it 'declines a question whose interrupt the person cancels' do
    stub_replies tool_call(:pick_seat), 'No seat.'
    chat.with_tools(seat)
    read_stream(stream_for(run_input('Book me a seat')))
    question = chat.pending_questions.sole

    read_stream(stream_for(run_input(resume: [{ 'interruptId' => question.id, 'status' => 'cancelled' }])))

    expect(chat.pending_questions).to be_empty
    expect(chat.messages.find(&:tool_result?).content).not_to include('aisle')
  end

  it 'sends the page a question asks the person to visit' do
    visit = Class.new(RubyLLM::Tool) do
      def self.name = 'Connect'

      description 'Connects an account'
      define_method(:execute) { ask('Connect your calendar', url: 'https://example.com/connect') ? 'Connected' : 'No' }
    end
    stub_replies tool_call(:connect), 'Done.'
    chat.with_tools(visit)

    interrupt = events(read_stream(stream_for(run_input('Connect')))).last['outcome']['interrupts'].sole
    read_stream(stream_for(run_input(resume: resolve(chat.pending_questions.sole, 'ok' => true))))

    expect(interrupt).to include('metadata' => { 'url' => 'https://example.com/connect' })
    expect(interrupt).not_to have_key('responseSchema')
    expect(chat.messages.find(&:tool_result?).content).to eq('Connected')
  end

  it 'refuses a run that leaves out a question the chat waits on, or names another' do
    ask_for_refund
    approval = chat.pending_questions.sole
    other = [{ 'interruptId' => 'call_other', 'status' => 'resolved', 'payload' => { 'approved' => true } }]

    partial = +''
    expect { stream_for(run_input(resume: other)).each { |text| partial << text } }.to raise_error(ArgumentError)
    expect { stream_for(run_input(resume: resolve(approval, 'approved' => true) + other)).each { nil } }
      .to raise_error(ArgumentError)
    expect { stream_for(run_input(resume: resolve(approval, 'approved' => true) * 2)).each { nil } }
      .to raise_error(ArgumentError)

    expect(types(partial)).to eq(%w[RUN_STARTED RUN_ERROR])
    expect(events(partial).last['message']).to eq('Answer every question the chat waits on, and only those, once each.')
    expect(runs).to be_empty
    record_ui_stream(partial, nil)
  end

  it 'refuses a message while the chat waits on its questions' do
    ask_for_refund
    body = +''

    expect { stream_for(run_input('Never mind')).each { |text| body << text } }.to raise_error(ArgumentError)

    expect(events(body).last['message']).to start_with('The chat waits on answers to its questions')
    expect(chat.messages.size).to eq(2)
  end

  it 'announces the questions again to a run with no new input' do
    ask_for_refund

    found = events(read_stream(stream_for(run_input)))

    expect(found.map { |event| event['type'] }).to eq(%w[RUN_STARTED MESSAGES_SNAPSHOT RUN_FINISHED])
    expect(found.last['outcome']['type']).to eq('interrupt')
  end

  it 'streams thinking as a reasoning message before the text' do
    allow(chat.provider).to receive(:complete) do |*, &block|
      block.call(RubyLLM::Chunk.new(role: :assistant, thinking: RubyLLM::Thinking.build(text: 'Hmm'), index: 0))
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Yes', index: 1))
      RubyLLM::Message.new(role: :assistant, content: 'Yes', thinking: RubyLLM::Thinking.build(text: 'Hmm'))
    end

    expect(types(read_stream(stream_for(run_input('Sure?'))))).to eq(
      %w[RUN_STARTED REASONING_START REASONING_MESSAGE_START REASONING_MESSAGE_CONTENT REASONING_MESSAGE_END
         REASONING_END TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED]
    )
  end

  it "sends a reply's thinking and text when its model streamed none" do
    allow(chat.provider).to receive(:complete).and_return(
      RubyLLM::Message.new(role: :assistant, content: 'Yes', thinking: RubyLLM::Thinking.build(text: 'Hmm'))
    )

    found = events(read_stream(stream_for(run_input('Sure?'))))

    expect(found.filter_map { |event| [event['type'], event['delta']] if event['delta'] })
      .to eq([%w[REASONING_MESSAGE_CONTENT Hmm], %w[TEXT_MESSAGE_CONTENT Yes]])
    expect(found.map { |event| event['type'] }).to eq(
      %w[RUN_STARTED REASONING_START REASONING_MESSAGE_START REASONING_MESSAGE_CONTENT REASONING_MESSAGE_END
         REASONING_END TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED]
    )
  end

  it 'sends unstreamed text after a fallback and in later tool rounds, whatever streamed before' do
    call = tool_call(:weather, city: 'Berlin')
    replies = [
      RubyLLM::Message.new(role: :assistant, content: 'Let me look.', tool_calls: { call.id => call }),
      RubyLLM::Message.new(role: :assistant, content: 'It is sunny.')
    ]
    attempts = 0
    allow(chat.provider.class).to receive(:new).and_return(chat.provider)
    allow(chat.provider).to receive(:complete) do |*, &block|
      attempts += 1
      next replies.shift if attempts > 1

      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Hel', index: 0))
      raise RubyLLM::ServerError, 'Overloaded'
    end
    chat.with_tools(weather).with_fallbacks(model_for(:anthropic))

    found = events(read_stream(stream_for(run_input('Weather in Berlin?'))))

    expect(found.filter_map { |event| event['delta'] if event['type'] == 'TEXT_MESSAGE_CONTENT' })
      .to eq(['Hel', 'Let me look.', 'It is sunny.'])
  end

  it 'lists the web pages the reply cites in a sources event, with the model in the usage' do
    citation = RubyLLM::Citation.new(url: 'https://ruby-lang.org', title: 'Ruby')
    reply = RubyLLM::Message.new(role: :assistant, content: 'Ruby.', citations: [citation, citation],
                                 model: model_for(:anthropic))
    allow(reply).to receive(:web_sources)
      .and_return(%w[https://ruby-lang.org https://rubygems.org].map { |url| RubyLLM::WebSource.new(url:) })
    allow(chat.provider).to receive(:complete).and_return(reply)

    found = events(read_stream(stream_for(run_input('What is Ruby?'))))

    expect(found.find { |event| event['type'] == 'CUSTOM' })
      .to eq('type' => 'CUSTOM', 'name' => 'sources',
             'value' => [{ 'url' => 'https://ruby-lang.org', 'title' => 'Ruby' }, { 'url' => 'https://rubygems.org' }])
    expect(found.last['usage']).to eq([{ 'model' => model_for(:anthropic) }])
  end

  it "ends with a RubyLLM error's message and raises it again" do
    stub_replies RubyLLM::RateLimitError.new('Slow down')
    body = +''

    expect { stream_for(run_input('Hi')).each { |text| body << text } }.to raise_error(RubyLLM::RateLimitError)

    expect(events(body).last).to eq('type' => 'RUN_ERROR', 'message' => 'Slow down')
    record_ui_stream(body, nil)
  end

  it 'ends a cancelled run as cancelled' do
    stream = described_class.new(chat, format: :ag_ui) do |chunks|
      chunks.call(RubyLLM::Chunk.new(role: :assistant, content: 'Hel', index: 0))
      raise RubyLLM::CancelledError
    end

    found = events(read_stream(stream))

    expect(found.map { |event| event['type'] })
      .to eq(%w[RUN_STARTED TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED])
    expect(found.last['outcome']).to eq('type' => 'cancelled')
  end

  it 'replaces the messages when a fallback model takes over a reply that streamed' do
    attempts = 0
    allow(chat.provider.class).to receive(:new).and_return(chat.provider)
    allow(chat.provider).to receive(:complete) do |*, &block|
      attempts += 1
      block.call(RubyLLM::Chunk.new(role: :assistant, content: attempts == 1 ? 'Sor' : 'Hello', index: 0))
      raise RubyLLM::ServerError, 'Overloaded' if attempts == 1

      RubyLLM::Message.new(role: :assistant, content: 'Hello')
    end
    chat.with_fallbacks(model_for(:anthropic))

    found = events(read_stream(stream_for(run_input('Hi'))))
    snapshot = found.find { |event| event['type'] == 'MESSAGES_SNAPSHOT' }

    expect(found.map { |event| event['type'] })
      .to eq(%w[RUN_STARTED TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END MESSAGES_SNAPSHOT
                TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED])
    expect(snapshot['messages']).to eq([{ 'id' => 'message-0', 'role' => 'user', 'content' => 'Hi' }])
  end

  it 'puts the tool calls of a fallback reply under a message of their own' do
    call = tool_call(:weather, city: 'Berlin')
    replies = [RubyLLM::ServerError.new('Overloaded'),
               RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }),
               RubyLLM::Message.new(role: :assistant, content: 'Sunny.')]
    allow(chat.provider.class).to receive(:new).and_return(chat.provider)
    allow(chat.provider).to receive(:complete) do |*, &block|
      reply = replies.shift
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Sor', index: 0)) if reply.is_a?(RubyLLM::Error)
      raise reply if reply.is_a?(RubyLLM::Error)

      reply
    end
    chat.with_tools(weather).with_fallbacks(model_for(:anthropic))

    found = events(read_stream(stream_for(run_input('Weather in Berlin?'))))
    failed = found.find { |event| event['type'] == 'TEXT_MESSAGE_START' }['messageId']

    expect(found.find { |event| event['type'] == 'TOOL_CALL_START' }['parentMessageId']).not_to eq(failed)
  end

  it 'makes up ids for a run the app starts itself' do
    stub_replies 'Hello'

    found = events(read_stream(described_class.new(chat, format: :ag_ui) { |stream| chat.ask('Hi', &stream) }))

    expect(found.first['threadId']).to match(/\A\h{8}-/)
    expect(found.last['runId']).to eq(found.first['runId'])
  end

  describe 'reading a run' do
    it 'reads the text and files of the last user message' do
      content = [{ 'type' => 'text', 'text' => 'Read this' },
                 { 'type' => 'document', 'source' => { 'type' => 'data', 'value' => ['Buy milk'].pack('m0'),
                                                       'mimeType' => 'text/plain' },
                   'metadata' => { 'filename' => 'notes.txt' } }]

      input = described_class.parse(run_input(content), format: :ag_ui)

      expect(input).to have_attributes(message: 'Read this', format: :ag_ui)
      expect(input.attachments.sole).to have_attributes(filename: 'notes.txt', content: 'Buy milk')
    end

    it 'reads a run that ends without a user message as one with no message' do
      body = run_input.merge('messages' => [{ 'id' => 'a1', 'role' => 'assistant', 'content' => 'Hi' }])

      expect(described_class.parse(body, format: :ag_ui).message).to be_nil
      expect(described_class.parse(run_input([]), format: :ag_ui).message).to be_nil
    end

    it 'refuses files at an address, and a body that is no run' do
      image = { 'type' => 'image', 'source' => { 'type' => 'url', 'value' => 'http://169.254.169.254/' } }

      expect { described_class.parse(run_input([image]), format: :ag_ui) }
        .to raise_error(ArgumentError, 'Files must arrive as data sources.')
      expect { described_class.parse(run_input(resume: [nil]), format: :ag_ui) }
        .to raise_error(ArgumentError, 'Each resumed interrupt is an object with an interruptId.')
      expect { described_class.parse({ 'messages' => [] }, format: :ag_ui) }
        .to raise_error(ArgumentError, 'The request is not an AG-UI run.')
      expect { described_class.parse({ 'threadId' => 'thread-1' }, format: :ag_ui) }
        .to raise_error(ArgumentError, 'The request is not an AG-UI run.')
    end
  end

  describe 'messages for a page that reloads' do
    it 'lists the transcript as AG-UI messages' do
      file = RubyLLM::Attachment.new(StringIO.new('Buy milk'), filename: 'notes.txt', mime_type: 'text/plain')
      picture = RubyLLM::Attachment.new('https://example.com/cat.png')
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'weather', arguments: { city: 'Berlin' })
      chat.add_message(role: :user, content: 'Hi')
      chat.add_message(role: :user, content: 'Read these', attachments: [file, picture])
      chat.add_message(role: :user, content: nil, attachments: [file])
      chat.add_message(role: :assistant, content: nil, thinking: RubyLLM::Thinking.build(text: 'Check'),
                       tool_calls: { 'call_1' => call })
      chat.add_message(role: :tool, content: 'Sunny', tool_call_id: 'call_1')
      chat.add_message(role: :assistant, content: 'Sunny.')
      chat.add_message(role: :system, content: 'Be brief')

      messages = JSON.parse(JSON.generate(described_class.messages(chat, format: :ag_ui)))
      notes = { 'type' => 'document', 'metadata' => { 'filename' => 'notes.txt' },
                'source' => { 'type' => 'data', 'value' => ['Buy milk'].pack('m0'), 'mimeType' => 'text/plain' } }

      expect(messages).to eq(
        [{ 'id' => 'message-0', 'role' => 'user', 'content' => 'Hi' },
         { 'id' => 'message-1', 'role' => 'user', 'content' => [
           { 'type' => 'text', 'text' => 'Read these' }, notes,
           { 'type' => 'image', 'source' => { 'type' => 'url', 'value' => 'https://example.com/cat.png',
                                              'mimeType' => 'image/png' }, 'metadata' => { 'filename' => 'cat.png' } }
         ] },
         { 'id' => 'message-2', 'role' => 'user', 'content' => [notes] },
         { 'id' => 'message-3-reasoning', 'role' => 'reasoning', 'content' => 'Check' },
         { 'id' => 'message-3', 'role' => 'assistant',
           'toolCalls' => [{ 'id' => 'call_1', 'type' => 'function',
                             'function' => { 'name' => 'weather', 'arguments' => '{"city":"Berlin"}' } }] },
         { 'id' => 'message-4', 'role' => 'tool', 'toolCallId' => 'call_1', 'content' => 'Sunny' },
         { 'id' => 'message-5', 'role' => 'assistant', 'content' => 'Sunny.' }]
      )
      record_ui_stream(nil, messages)
    end

    it 'lists a response that only thought as its reasoning' do
      chat.add_message(role: :assistant, content: nil, thinking: RubyLLM::Thinking.build(text: 'Check'))

      expect(described_class.messages(chat, format: :ag_ui))
        .to eq([{ id: 'message-0-reasoning', role: 'reasoning', content: 'Check' }])
    end

    it 'leaves a compaction summary out of the messages' do
      chat.add_message(role: :user, content: 'Hi')
      chat.add_message(role: :assistant, content: 'A summary of the talk',
                       raw_content: { RubyLLM::Message::COMPACTION => { 'kept' => 0 } })

      expect(chat.messages.count(&:compaction?)).to eq(1)
      expect(described_class.messages(chat, format: :ag_ui)).to eq([{ id: 'message-0', role: 'user', content: 'Hi' }])
    end
  end
end
