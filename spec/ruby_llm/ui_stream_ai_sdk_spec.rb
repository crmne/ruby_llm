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

  def format_name = 'ai_sdk'

  def user_message(text, files: [])
    { 'messages' => [{ 'id' => 'u1', 'role' => 'user',
                       'parts' => [{ 'type' => 'text', 'text' => text }, *files] }] }
  end

  def stream_for(body)
    described_class.new(chat, input: described_class.parse(body, format: :ai_sdk))
  end

  def registered_callbacks
    chat.instance_variable_get(:@callbacks).values.flatten
  end

  def continuation(history, &change)
    message = JSON.parse(JSON.generate(history.last))
    message['parts'].each(&change)
    [history[0...-1] + [message], { 'messages' => history[0...-1] + [message] }]
  end

  it 'streams a reply as one assistant message with its usage' do
    stub_replies 'Hello there'

    stream = stream_for(user_message('Hi'))
    body = read_stream(stream)

    expect(stream.headers).to include('content-type' => 'text/event-stream',
                                      'x-vercel-ai-ui-message-stream' => 'v1')
    expect(body).to end_with("data: [DONE]\n\n")
    expect(events(body).map { |event| event['type'] }).to eq(
      %w[start start-step text-start text-delta text-delta text-end finish-step finish]
    )
    expect(events(body).select { |event| event['type'] == 'text-delta' }.sum('') { |event| event['delta'] })
      .to eq('Hello there')
    expect(events(body).last).to eq('type' => 'finish', 'finishReason' => 'stop',
                                    'messageMetadata' => { 'model' => chat.model.id,
                                                           'usage' => { 'inputTokens' => 1, 'outputTokens' => 1 } })
  end

  it 'returns an Enumerator without a block, and runs the chat only once it is read' do
    stub_replies 'Hello there'
    stream = stream_for(user_message('Hi'))

    unread = stream.each

    expect(unread).to be_a(Enumerator)
    expect(chat.messages).to be_empty
    expect(events(read_stream(stream)).last).to include('type' => 'finish')
    expect(chat.messages.last.content).to eq('Hello there')
  end

  it "carries an entity tag of its own, which keeps Rack's ETag middleware from reading the reply first" do
    tags = Array.new(2) { stream_for(user_message('Hi')).headers['etag'] }

    expect(tags).to all(match(/\A"[\h-]+"\z/))
    expect(tags.uniq.size).to eq(2)
  end

  it 'gives each model response its own step, with the tool call and its result between them' do
    stub_replies tool_call(:weather, city: 'Berlin'), 'It is sunny.'
    chat.with_tools(weather)

    body = read_stream(stream_for(user_message('Weather in Berlin?')))
    call = chat.messages.find(&:tool_call?).tool_calls.first

    expect(events(body).map { |event| event['type'] }).to eq(
      %w[start start-step tool-input-start tool-input-available tool-output-available finish-step
         start-step text-start text-delta text-delta text-delta text-end finish-step finish]
    )
    expect(events(body)).to include(
      { 'type' => 'tool-input-available', 'toolCallId' => call.id, 'toolName' => 'weather',
        'input' => { 'city' => 'Berlin' } },
      { 'type' => 'tool-output-available', 'toolCallId' => call.id, 'output' => 'Sunny in Berlin' }
    )
  end

  it 'shows a call that waits inside a program, and asks for its approval' do
    RubyLLM.config.sandbox = UnsandboxedRunner.new
    stub_replies tool_call(:run_code, code: "tools.issue_refund(order_id: '42')")
    chat.with_tools(refund).with_code_execution(tools: [refund], languages: [:ruby])

    body = read_stream(stream_for(user_message('Refund order 42')))
    question = chat.pending_questions.sole

    expect(events(body)).to include(
      { 'type' => 'tool-input-available', 'toolCallId' => question.id, 'toolName' => 'issue_refund',
        'input' => { 'order_id' => '42' } },
      { 'type' => 'tool-approval-request', 'approvalId' => question.id, 'toolCallId' => question.id }
    )
  end

  it 'ends no call that was decided elsewhere first' do
    input = described_class.parse(user_message('Hi'), format: :ai_sdk)
    question = instance_double(RubyLLM::Question, id: 'call_1/1', approval?: true, response: nil)
    allow(input).to receive(:answers).and_return([['call_1/1', :approve, nil]])
    waiting = instance_double(RubyLLM::Chat, pending_questions: [question], answer: nil)

    expect(input.apply(waiting).decided).to be_empty
  end

  { true => 'tool-output-available', false => 'tool-output-denied' }.each do |approved, type|
    it "ends a call inside a program with #{type}" do
      RubyLLM.config.sandbox = UnsandboxedRunner.new
      stub_replies tool_call(:run_code, code: "tools.issue_refund(order_id: '42')"), 'Done.'
      chat.with_tools(refund).with_code_execution(tools: [refund], languages: [:ruby])
      read_stream(stream_for(user_message('Refund order 42')))
      id = chat.pending_questions.sole.id
      history, request = continuation(described_class.messages(chat, format: :ai_sdk)) do |part|
        next unless part['approval']

        part.merge!('state' => 'approval-responded', 'approval' => part['approval'].merge('approved' => approved))
      end

      settled = events(read_stream(stream_for(request), history:))

      expect(settled).to include(a_hash_including('type' => type, 'toolCallId' => id))
      expect(runs).to eq(approved ? ['42'] : [])
    end
  end

  it 'asks for approval, then runs the tool once the person approves' do
    stub_replies tool_call(:issue_refund, order_id: '42'), 'Refunded.'
    chat.with_tools(refund)

    body = read_stream(stream_for(user_message('Refund order 42')))
    question = chat.pending_questions.sole

    expect(events(body).last(2)).to eq(
      [{ 'type' => 'tool-approval-request', 'approvalId' => question.id, 'toolCallId' => question.tool_call.id },
       { 'type' => 'finish', 'finishReason' => 'tool-calls',
         'messageMetadata' => { 'model' => chat.model.id,
                                'usage' => { 'inputTokens' => 1, 'outputTokens' => 1 } } }]
    )

    history, request = continuation(described_class.messages(chat, format: :ai_sdk)) do |part|
      if part['approval']
        part.merge!('state' => 'approval-responded', 'approval' => part['approval'].merge('approved' => true))
      end
    end
    body = read_stream(stream_for(request), history:)

    expect(runs).to eq(['42'])
    expect(events(body)).to include('type' => 'tool-output-available', 'toolCallId' => question.tool_call.id,
                                    'output' => 'Refunded 42')
    expect(chat.messages.last.content).to eq('Refunded.')
  end

  it 'tells the front end a declined call was denied' do
    stub_replies tool_call(:issue_refund, order_id: '42'), 'Not refunded.'
    chat.with_tools(refund)
    read_stream(stream_for(user_message('Refund order 42')))
    call_id = chat.pending_questions.sole.tool_call.id

    history, request = continuation(described_class.messages(chat, format: :ai_sdk)) do |part|
      if part['approval']
        part.merge!('state' => 'approval-responded',
                    'approval' => part['approval'].merge('approved' => false, 'reason' => 'Shipped already'))
      end
    end
    body = read_stream(stream_for(request), history:)

    expect(runs).to be_empty
    expect(events(body)).to include('type' => 'tool-output-denied', 'toolCallId' => call_id)
    expect(chat.messages.find(&:tool_result?).content).to eq('{"error":"Shipped already"}')

    reloaded = JSON.parse(JSON.generate(described_class.messages(RubyLLM::Agent.new(chat:), format: :ai_sdk)))
    record_ui_stream(nil, reloaded)
    expect(reloaded.last['parts']).to include(
      'type' => 'tool-issue_refund', 'toolCallId' => call_id, 'input' => { 'order_id' => '42' },
      'state' => 'output-denied', 'approval' => { 'id' => call_id, 'approved' => false }
    )
  end

  def decide(first, second)
    _, request = continuation(described_class.messages(chat, format: :ai_sdk)) do |part|
      if part['approval']
        part.merge!('state' => 'approval-responded', 'approval' => part['approval'].merge('approved' => first))
      end
    end
    decided = request['messages'].last['parts'].find { |part| part['approval'] }
    request['messages'].last['parts'] << decided.merge('approval' => decided['approval'].merge('approved' => second))
    body = +''
    stream_for(request).each { |text| body << text }
    body
  end

  it 'tells a page that approved a call another page declined first that the call failed' do
    stub_replies tool_call(:issue_refund, order_id: '42'), 'Not refunded.'
    chat.with_tools(refund)
    read_stream(stream_for(user_message('Refund order 42')))
    question = chat.pending_questions.sole
    history, request = continuation(described_class.messages(chat, format: :ai_sdk)) do |part|
      if part['approval']
        part.merge!('state' => 'approval-responded', 'approval' => part['approval'].merge('approved' => true))
      end
    end
    chat.decline(question)

    body = read_stream(stream_for(request), history:)

    expect(runs).to be_empty
    expect(events(body)).to include('type' => 'tool-output-error', 'toolCallId' => question.tool_call.id,
                                    'errorText' => chat.messages.find(&:tool_result?).content)
  end

  it 'tells the front end a call declined on the server was denied, in a run the app starts itself' do
    stub_replies tool_call(:issue_refund, order_id: '42'), 'Not refunded.'
    chat.with_tools(refund)
    read_stream(stream_for(user_message('Refund order 42')))
    question = chat.pending_questions.sole
    chat.decline(question)

    body = +''
    described_class.new(chat, format: :ai_sdk) { |stream| chat.complete(&stream) }.each { |text| body << text }

    expect(events(body)).to include('type' => 'tool-output-denied', 'toolCallId' => question.tool_call.id)
  end

  it 'keeps the first of two decisions on one approval' do
    stub_replies tool_call(:issue_refund, order_id: '42'), 'Not refunded.'
    chat.with_tools(refund)
    read_stream(stream_for(user_message('Refund order 42')))

    decide(false, true)

    expect(runs).to be_empty
    expect(chat.messages.find(&:tool_result?).content).to include('error')
  end

  it 'runs an approved call whose result a later decline in the request does not hide' do
    stub_replies tool_call(:issue_refund, order_id: '42'), 'Refunded.'
    chat.with_tools(refund)
    read_stream(stream_for(user_message('Refund order 42')))

    body = decide(true, false)

    expect(runs).to eq(['42'])
    expect(events(body)).to include(a_hash_including('type' => 'tool-output-available', 'output' => 'Refunded 42'))
  end

  it "sends a tool's question as a question tool call, and answers it with the front end's output" do
    stub_replies tool_call(:pick_seat), 'You have a window seat.'
    chat.with_tools(seat)

    body = read_stream(stream_for(user_message('Book me a seat')))
    question = chat.pending_questions.sole

    expect(events(body)).to include(
      'type' => 'tool-input-available', 'toolCallId' => question.id, 'toolName' => 'question', 'dynamic' => true,
      'input' => { 'message' => 'Window or aisle?', 'toolCallId' => question.tool_call.id, 'toolName' => 'pick_seat',
                   'fields' => [{ 'name' => 'answer', 'type' => 'string', 'required' => true,
                                  'choices' => %w[window aisle],
                                  'choice_titles' => { 'window' => 'window', 'aisle' => 'aisle' } }] }
    )

    history, request = continuation(described_class.messages(chat, format: :ai_sdk)) do |part|
      part.merge!('state' => 'output-available', 'output' => 'window') if part['toolName'] == 'question'
    end
    body = read_stream(stream_for(request), history:)

    expect(events(body)).to include('type' => 'tool-output-available', 'toolCallId' => question.tool_call.id,
                                    'output' => 'Seat window')
  end

  it 'answers a question with several fields by name, as a tool that needs the browser asks' do
    location = Class.new(RubyLLM::Tool) do
      def self.name = 'UserLocation'

      description "Gets the person's location from their browser"
      define_method(:execute) do
        ask('Share your location?') do
          number :latitude
          number :longitude
        end.to_json
      end
    end
    stub_replies tool_call(:user_location), 'You are in Berlin.'
    chat.with_tools(location)
    read_stream(stream_for(user_message('Where am I?')))
    call_id = chat.pending_questions.sole.tool_call.id

    history, request = continuation(described_class.messages(chat, format: :ai_sdk)) do |part|
      if part['toolName'] == 'question'
        part.merge!('state' => 'output-available', 'output' => { 'latitude' => 52.52, 'longitude' => 13.4 })
      end
    end
    body = read_stream(stream_for(request), history:)

    expect(events(body)).to include('type' => 'tool-output-available', 'toolCallId' => call_id,
                                    'output' => { 'latitude' => 52.52, 'longitude' => 13.4 })
  end

  it "declines a question with the front end's error text as the note" do
    stub_replies tool_call(:pick_seat), 'No seat then.'
    chat.with_tools(seat)
    read_stream(stream_for(user_message('Book me a seat')))

    history, request = continuation(described_class.messages(chat, format: :ai_sdk)) do |part|
      part.merge!('state' => 'output-error', 'errorText' => 'No preference') if part['toolName'] == 'question'
    end
    read_stream(stream_for(request), history:)

    expect(chat.messages.select(&:tool_result?).map(&:content).join).to include('No preference')
  end

  it 'ends the stream with an error for an answer the question cannot take' do
    stub_replies tool_call(:pick_seat)
    chat.with_tools(seat)
    read_stream(stream_for(user_message('Book me a seat')))
    question = chat.pending_questions.sole
    request = { 'messages' => [{ 'id' => 'a1', 'role' => 'assistant', 'parts' => [
      { 'type' => 'dynamic-tool', 'toolName' => 'question', 'toolCallId' => question.id,
        'state' => 'output-available', 'input' => {}, 'output' => 'middle' }
    ] }] }

    body = +''
    expect { stream_for(request).each { |text| body << text } }.to raise_error(ArgumentError, /not one of the choices/)
    expect(events(body).last['errorText']).to include('not one of the choices')
  end

  describe 'the result of a call an earlier reply made' do
    def run_tests(finished)
      Class.new(RubyLLM::Tool) do
        def self.name = 'RunTests'

        background
        description 'Runs the test suite'
        define_method(:execute) { RubyLLM::Task.new(status_message: 'Build 12 started', data: { 'build_id' => 12 }) }
        define_method(:resume) { |task, **| finished.fetch(task.data['build_id'], task) }
      end
    end

    def start_tests
      finished = {}
      chat.with_tools(run_tests(finished), refund)
      read_stream(stream_for(user_message('Run the tests')))
      finished
    end

    def types(events) = events.map { |event| event['type'] }

    def types_for(name, events)
      call = chat.messages.flat_map { |message| message.tool_calls.to_a }.find { |found| found.name == name }
      types(events.select { |event| event['toolCallId'] == call.id })
    end

    def approved_turn
      continuation(described_class.messages(chat, format: :ai_sdk)) do |part|
        if part['approval']
          part.merge!('state' => 'approval-responded', 'approval' => part['approval'].merge('approved' => true))
        end
      end
    end

    def continue_turn
      history, request = approved_turn
      events(read_stream(stream_for(request), history:))
    end

    it 'follows the call, sent again in a step of its own, once a background call finishes' do
      stub_replies tool_call(:run_tests), 'Running.', 'Passed.'
      start_tests[12] = 'All green'

      sent = events(read_stream(stream_for(user_message('How did it go?'))))

      expect(types(sent)).to eq(
        %w[start start-step tool-input-start tool-input-available tool-output-available finish-step
           start-step text-start text-delta text-end finish-step finish]
      )
      expect(sent[3..4]).to match(
        [{ 'type' => 'tool-input-available', 'toolCallId' => a_kind_of(String), 'toolName' => 'run_tests',
           'input' => {} },
         { 'type' => 'tool-output-available', 'toolCallId' => sent[3]['toolCallId'], 'output' => 'All green' }]
      )
    end

    it "follows the call when the person's message ends a wait" do
      stub_replies tool_call(:run_tests), tool_call(:wait), 'Still running.'
      start_tests

      sent = events(read_stream(stream_for(user_message('Are you there?'))))

      expect(types_for('wait', sent)).to eq(%w[tool-input-start tool-input-available tool-output-available])
    end

    it 'stays when a fallback model takes over the reply after it' do
      stub_replies tool_call(:run_tests), 'Running.'
      start_tests[12] = 'All green'

      expect(fail_once(streamed: true)).to eq(
        %w[start start-step tool-input-start tool-input-available tool-output-available finish-step
           start-step text-start text-delta reset-step text-start text-delta text-end finish-step finish]
      )
    end

    it 'follows its call again only when the turn the page continues did not make it' do
      stub_replies tool_call(:run_tests), 'Running.', tool_call(:issue_refund, order_id: '42'), 'Refunded.'
      finished = start_tests
      read_stream(stream_for(user_message('Refund order 42')))
      finished[12] = 'All green'

      sent = continue_turn

      expect(types_for('issue_refund', sent)).to eq(%w[tool-output-available])
      expect(types_for('run_tests', sent)).to eq(%w[tool-input-start tool-input-available tool-output-available])
    end

    def queue_after(*replies)
      finished = {}
      check = Class.new(RubyLLM::Tool) do
        def self.name = 'Check'

        description 'Checks on the build'
        define_method(:execute) { finished[12] = 'All green' }
      end
      stub_replies tool_call(:run_tests), *replies, tool_call(:check), 'Done.'
      chat.with_tools(run_tests(finished), refund, check)
      read_stream(stream_for(user_message('Run the tests')))
    ensure
      chat.queue('Be quick')
    end

    it 'comes alone when a queued message joins the turn the page continues after an approval' do
      queue_after tool_call(:issue_refund, order_id: '42')

      expect(types_for('run_tests', continue_turn)).to eq(%w[tool-output-available])
      expect(chat.messages.map(&:content)).to include('Be quick', 'All green')
    end

    it 'comes alone when a queued message joins the turn the page continues after an error' do
      expect { queue_after RubyLLM::ServerError.new('Overloaded') }.to raise_error(RubyLLM::ServerError)

      expect(types_for('run_tests', continue_turn)).to eq(%w[tool-output-available])
      expect(chat.messages.map(&:content)).to include('Be quick', 'All green')
    end

    it 'comes alone when a queued message joins the turn a block continues' do
      queue_after tool_call(:issue_refund, order_id: '42')
      history, = approved_turn
      chat.pending_questions.sole.approve
      stream = described_class.new(chat, format: :ai_sdk) { |block| chat.complete(&block) }

      expect(types_for('run_tests', events(read_stream(stream, history:)))).to eq(%w[tool-output-available])
      expect(chat.messages.map(&:content)).to include('Be quick', 'All green')
    end

    it 'follows the call when a block asks the next question' do
      stub_replies tool_call(:run_tests), 'Running.', 'Passed.'
      start_tests[12] = 'All green'
      stream = described_class.new(chat, format: :ai_sdk) { |block| chat.ask('How did it go?', &block) }

      expect(types_for('run_tests', events(read_stream(stream)))).to eq(
        %w[tool-input-start tool-input-available tool-output-available]
      )
    end

    it 'comes alone for a call the same stream sent, though a queued message joined since' do
      finished = {}
      steps = { 'queue' => -> { chat.queue('Lint it too') }, 'finish' => -> { finished[12] = 'All green' } }
      check = Class.new(RubyLLM::Tool) do
        def self.name = 'Check'

        description 'Checks on the build'
        parameter :step
        define_method(:execute) { |step:| steps.fetch(step).call && 'Checked' }
      end
      stub_replies tool_call(:run_tests), tool_call(:check, step: 'queue'), tool_call(:check, step: 'finish'), 'Done.'
      chat.with_tools(run_tests(finished), check)

      sent = events(read_stream(stream_for(user_message('Run the tests'))))

      expect(chat.messages.map(&:content)).to include('Lint it too', 'All green')
      expect(types_for('run_tests', sent)).to eq(%w[tool-input-start tool-input-available tool-output-available
                                                    tool-output-available])
    end
  end

  def refund_and_seat
    calls = [tool_call(:issue_refund, order_id: '42'), tool_call(:pick_seat)]
    allow(chat.provider).to receive(:complete).and_return(
      RubyLLM::Message.new(role: :assistant, content: '', model_id: chat.model.id,
                           tool_calls: calls.to_h { |call| [call.id, call] }, input_tokens: 1, output_tokens: 1)
    )
    chat.with_tools(refund, seat)
    read_stream(stream_for(user_message('Refund and seat')))
    chat.pending_questions.partition(&:approval?).map(&:sole)
  end

  def respond(*parts) = stream_for('messages' => [{ 'id' => 'a1', 'role' => 'assistant', 'parts' => parts }])

  def approval_part(question, approved)
    { 'type' => "tool-#{question.tool_call.name}", 'toolCallId' => question.tool_call.id, 'input' => {},
      'state' => 'approval-responded', 'approval' => { 'id' => question.id, 'approved' => approved } }
  end

  def question_part(question, state, value)
    { 'type' => 'dynamic-tool', 'toolName' => 'question', 'toolCallId' => question.id, 'input' => {},
      'state' => state, (state == 'output-error' ? 'errorText' : 'output') => value }
  end

  it 'records none of the decisions in a request when one answer is refused' do
    approval, question = refund_and_seat

    request = respond(approval_part(approval, true), question_part(question, 'output-available', 'middle'))

    expect { request.each { nil } }.to raise_error(ArgumentError)

    expect(runs).to be_empty
    expect(chat.pending_questions.map(&:id)).to contain_exactly(approval.id, question.id)
  end

  it 'tells the browser why an answer is refused' do
    approval, question = refund_and_seat
    body = +''
    request = respond(approval_part(approval, true), question_part(question, 'output-available', 'middle'))

    expect { request.each { |text| body << text } }.to raise_error(ArgumentError)
    expect(events(body).last['errorText']).to include('middle')
  end

  it "hides an ArgumentError the app's approval resolver raises" do
    broken = false
    guarded = Class.new(refund) do
      def self.name = 'IssueRefund'

      requires_approval { |_call| raise ArgumentError, 'approvals table missing' if broken }
    end
    stub_replies tool_call(:issue_refund, order_id: '42')
    chat.with_tools(guarded)
    read_stream(stream_for(user_message('Refund order 42')))
    approval = chat.pending_questions.sole
    broken = true
    body = +''

    expect { respond(approval_part(approval, true)).each { |text| body << text } }.to raise_error(ArgumentError)
    expect(events(body).last).to eq('type' => 'error', 'errorText' => 'An error occurred.')
  end

  it 'keeps a decline to the kind of question it answers' do
    approval, question = refund_and_seat

    respond(approval_part(question, false), question_part(approval, 'output-error', 'No')).each { nil }

    expect(chat.pending_questions.map(&:id)).to contain_exactly(approval.id, question.id)
  end

  it 'refuses an approval that is neither true nor false' do
    approval, = refund_and_seat

    expect { respond(approval_part(approval, 'false')).each { nil } }
      .to raise_error(ArgumentError, 'An approval takes approved: true or false.')
    expect(runs).to be_empty
  end

  it 'sends the files a reply returns' do
    image = RubyLLM::Attachment.new(StringIO.new('PNG'), filename: 'chart.png', mime_type: 'image/png')
    allow(chat.provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'Here.', attachments: [image]))

    body = read_stream(stream_for(user_message('Draw a chart')))

    expect(events(body)).to include('type' => 'file', 'mediaType' => 'image/png', 'filename' => 'chart.png',
                                    'url' => "data:image/png;base64,#{['PNG'].pack('m0')}")
    expect(events(body)).to include('type' => 'text-delta', 'id' => 'text-1', 'delta' => 'Here.')
  end

  it 'leaves out files the provider keeps, live and on reload' do
    kept = RubyLLM::UploadedFile.new(id: 'file-123', filename: 'receipt.png', mime_type: 'image/png')
    chat.add_message(role: :user, content: 'Read it', attachments: [kept])
    allow(chat.provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'Done.', attachments: [kept]))

    body = read_stream(stream_for(user_message('Again')))
    reloaded = JSON.parse(JSON.generate(described_class.messages(chat, format: :ai_sdk)))

    expect(events(body).map { |event| event['type'] }).not_to include('file')
    expect(reloaded.first['parts']).to eq([{ 'type' => 'text', 'text' => 'Read it' }])
    expect(reloaded.last['parts'].map { |part| part['type'] }).to eq(%w[step-start text])
  end

  it 'leaves out answers to questions the chat no longer waits on' do
    stub_replies 'Hi'
    read_stream(stream_for(user_message('Hello')))
    request = { 'messages' => [{ 'id' => 'a1', 'role' => 'assistant', 'parts' => [
      { 'type' => 'tool-issue_refund', 'toolCallId' => 'forged', 'state' => 'approval-responded',
        'input' => {}, 'approval' => { 'id' => 'forged', 'approved' => true } }
    ] }] }

    expect { read_stream(stream_for(request)) }.not_to(change { chat.messages.size })
  end

  it "leaves out an approval's id sent as an answer, and a question's id sent as an approval" do
    stub_replies tool_call(:issue_refund, order_id: '42'), tool_call(:pick_seat)
    chat.with_tools(refund, seat)
    read_stream(stream_for(user_message('Refund order 42')))
    approval = chat.pending_questions.sole
    request = { 'messages' => [{ 'id' => 'a1', 'role' => 'assistant', 'parts' => [
      { 'type' => 'dynamic-tool', 'toolName' => 'question', 'toolCallId' => approval.id,
        'state' => 'output-available', 'input' => {}, 'output' => 'yes' },
      { 'type' => 'dynamic-tool', 'toolName' => 'question', 'toolCallId' => 'other', 'state' => 'input-available',
        'input' => {} }
    ] }] }

    read_stream(stream_for(request), history: described_class.messages(chat, format: :ai_sdk))

    expect(chat.pending_questions.map(&:id)).to eq([approval.id])
    expect(runs).to be_empty
  end

  it "leaves out a question's id sent as an approval" do
    stub_replies tool_call(:pick_seat)
    chat.with_tools(seat)
    read_stream(stream_for(user_message('Book me a seat')))
    question = chat.pending_questions.sole
    request = { 'messages' => [{ 'id' => 'a1', 'role' => 'assistant', 'parts' => [
      { 'type' => 'tool-pick_seat', 'toolCallId' => 'x', 'state' => 'approval-responded', 'input' => {},
        'approval' => { 'id' => question.id, 'approved' => true } }
    ] }] }

    read_stream(stream_for(request), history: described_class.messages(chat, format: :ai_sdk))

    expect(chat.pending_questions.map(&:id)).to eq([question.id])
  end

  it 'streams thinking as reasoning before the text' do
    allow(chat.provider).to receive(:complete) do |*, &block|
      block.call(RubyLLM::Chunk.new(role: :assistant, thinking: RubyLLM::Thinking.build(text: 'Hmm'), index: 0))
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Yes', index: 1))
      RubyLLM::Message.new(role: :assistant, content: 'Yes', thinking: RubyLLM::Thinking.build(text: 'Hmm'))
    end

    body = read_stream(stream_for(user_message('Sure?')))

    expect(events(body).map { |event| event['type'] }).to eq(
      %w[start start-step reasoning-start reasoning-delta reasoning-end text-start text-delta text-end
         finish-step finish]
    )
    expect(events(body).filter_map { |event| event['id'] }.uniq).to eq(%w[reasoning-1 text-2])
  end

  it 'stops listening to the chat once the stream ends' do
    stub_replies 'Hello', 'Again'
    body = read_stream(stream_for(user_message('Hi')))

    expect(registered_callbacks).to be_empty
    expect { chat.ask('More') }.not_to(change(body, :size))
  end

  it 'sends each of two streams on one chat its own reply only' do
    stub_replies 'Hello', 'Again'
    first = read_stream(stream_for(user_message('Hi')))
    second = nil

    expect { second = read_stream(stream_for(user_message('More'))) }.not_to(change(first, :size))
    expect(events(second).map { |event| event['type'] }.tally).to include('start-step' => 1, 'text-start' => 1,
                                                                          'finish-step' => 1)
    expect(registered_callbacks).to be_empty
  end

  it "keeps the app's own callbacks on the chat" do
    stub_replies 'Hello', 'Again'
    replies = []
    fallbacks = ->(_fallback) {}
    chat.after_message { |message| replies << message.content }.before_fallback(&fallbacks)

    read_stream(stream_for(user_message('Hi')))
    chat.ask('More')

    expect(replies).to eq(%w[Hello Again])
    expect(registered_callbacks.size).to eq(2)
    expect(registered_callbacks).to include(fallbacks)
  end

  it 'listens to nothing before it is read' do
    stream_for(user_message('Hi'))

    expect(registered_callbacks).to be_empty
  end

  it 'stops listening when the run raises, and when the front end goes away' do
    stub_replies RubyLLM::RateLimitError.new('Slow down'), 'One two three'

    expect { read_stream(stream_for(user_message('Hi'))) }.to raise_error(RubyLLM::RateLimitError)
    expect(registered_callbacks).to be_empty

    stream_for(user_message('Count')).each { |text| raise IOError, 'closed stream' if text.include?('text-delta') }
    expect(chat.messages.last).to be_cancelled
    expect(registered_callbacks).to be_empty
  end

  it 'sends nothing for a copy of the chat made during the run, once the stream ends' do
    stub_replies 'Hello', 'Again'
    copy = nil
    stream = described_class.new(chat, format: :ai_sdk) do |chunks|
      chat.ask('Hi', &chunks)
      copy = chat.dup
    end
    body = read_stream(stream)

    expect { copy.ask('More') }.not_to(change(body, :size))
  end

  it 'sends nothing for a copy of the chat that runs while the stream does' do
    stub_replies 'Hello', 'Again', 'Bye'
    copy = nil
    stream = described_class.new(chat, format: :ai_sdk) do |chunks|
      chat.ask('Hi', &chunks)
      copy = chat.dup
      copy.ask('More')
      chat.ask('Last', &chunks)
    end
    body = read_stream(stream)

    expect(copy.messages.last.content).to eq('Again')
    expect(events(body).filter_map { |event| event['delta'] }.join).to eq('HelloBye')
    expect(copy.instance_variable_get(:@callbacks).values.flatten).to be_empty
    expect(registered_callbacks).to be_empty
  end

  it 'leaves a compaction summary out, live and on reload' do
    stub_replies 'Hello', 'Hi again', 'A summary of the talk'
    chat.ask('Hi')
    stream = described_class.new(chat, format: :ai_sdk) do |chunks|
      chat.ask('Again', &chunks)
      chat.compact
    end
    body = read_stream(stream)

    expect(chat.messages.count(&:compaction?)).to eq(1)
    expect(events(body).filter_map { |event| event['delta'] }.join).to eq('Hi again')
    expect(events(body).count { |event| event['type'] == 'start-step' }).to eq(1)
    expect(JSON.generate(described_class.messages(chat, format: :ai_sdk))).not_to include('A summary')
  end

  it 'tells a page that approved a declined call that it failed, in a run the app answers itself' do
    stub_replies tool_call(:issue_refund, order_id: '42'), 'Not refunded.'
    chat.with_tools(refund)
    read_stream(stream_for(user_message('Refund order 42')))
    question = chat.pending_questions.sole
    history, request = continuation(described_class.messages(chat, format: :ai_sdk)) do |part|
      if part['approval']
        part.merge!('state' => 'approval-responded', 'approval' => part['approval'].merge('approved' => true))
      end
    end
    chat.decline(question)
    input = described_class.parse(request, format: :ai_sdk)
    stream = described_class.new(chat, input:) do |chunks|
      input.apply(chat)
      chat.complete(&chunks)
    end

    body = read_stream(stream, history:)

    expect(events(body))
      .to include(hash_including('type' => 'tool-output-error', 'toolCallId' => question.tool_call.id))
  end

  it 'lists the web pages the reply cites as sources' do
    citation = RubyLLM::Citation.new(url: 'https://ruby-lang.org', title: 'Ruby')
    allow(chat.provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'Ruby.', citations: [citation, citation],
                                       model: model_for(:anthropic), finish_reason: :max_tokens))

    body = read_stream(stream_for(user_message('What is Ruby?')))

    expect(events(body).last).to include('finishReason' => 'length',
                                         'messageMetadata' => { 'model' => model_for(:anthropic) })

    expect(events(body).select { |event| event['type'] == 'source-url' })
      .to eq([{ 'type' => 'source-url', 'sourceId' => 'source-1', 'url' => 'https://ruby-lang.org',
                'title' => 'Ruby' }])
  end

  it "ends with the error's message and raises it again" do
    stub_replies RubyLLM::RateLimitError.new('Slow down')
    body = +''

    expect { stream_for(user_message('Hi')).each { |text| body << text } }.to raise_error(RubyLLM::RateLimitError)
    expect(events(body).last).to eq('type' => 'error', 'errorText' => 'Slow down')
    expect(body).to end_with("data: [DONE]\n\n")
  end

  it 'hides the message of an error that is not RubyLLM\'s' do
    body = +''
    stream = described_class.new(chat, format: :ai_sdk) { raise 'secret table missing' }

    expect { stream.each { |text| body << text } }.to raise_error(RuntimeError)
    expect(events(body).last).to eq('type' => 'error', 'errorText' => 'An error occurred.')
  end

  it 'aborts when the chat is cancelled' do
    stream = described_class.new(chat, format: :ai_sdk) { raise RubyLLM::CancelledError }

    expect(events(read_stream(stream)).map { |event| event['type'] }).to eq(%w[start abort])
  end

  it 'cancels the chat when the front end goes away' do
    stub_replies 'One two three four'
    writes = 0
    stream = stream_for(user_message('Count'))

    stream.each do
      writes += 1
      raise IOError, 'closed stream' if writes == 3
    end

    expect(writes).to eq(3)
    expect(chat.messages.last).to be_cancelled
  end

  it 'leaves the chat alone when the front end is gone before it starts' do
    stream = stream_for(user_message('Hi'))

    closed = ->(_text) { raise IOError, 'closed stream' }
    stream.each(&closed)

    expect(chat.messages).to be_empty
  end

  it 'leaves the next question unanswered by nothing when only the last frame fails' do
    stub_replies 'Hello', 'Again'
    stream = stream_for(user_message('Hi'))

    stream.each { |text| raise IOError, 'closed stream' if text.include?('[DONE]') }

    expect(chat.ask('More').content).to eq('Again')
  end

  it 'runs the chat with a block, which streams through the block it receives' do
    stub_replies tool_call(:weather, city: 'Berlin'), 'Sunny.'
    chat.with_tools(weather)
    stream = described_class.new(chat, format: :ai_sdk) { |chunks| chat.ask('Weather?', &chunks) }

    expect(events(read_stream(stream)).map { |event| event['type'] }).to include('tool-output-available', 'text-delta')
  end

  it 'finishes a run that asked the model nothing without usage' do
    stream = described_class.new(chat, format: :ai_sdk) { nil }

    expect(events(read_stream(stream)).last).to eq('type' => 'finish', 'finishReason' => 'other')
  end

  it 'leaves the messages a queue adds to the turn out of the reply' do
    stub_replies 'Both done.'
    chat.queue('Also check Paris')

    body = read_stream(stream_for(user_message('Check Berlin')))

    expect(chat.messages.map(&:content)).to eq(['Also check Paris', 'Check Berlin', 'Both done.'])
    expect(events(body).map { |event| event['type'] }.count('start-step')).to eq(1)
  end

  def fail_once(streamed:)
    attempts = 0
    allow(chat.provider.class).to receive(:new).and_return(chat.provider)
    allow(chat.provider).to receive(:complete) do |*, &block|
      attempts += 1
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Hel', index: 0)) if streamed || attempts > 1
      raise RubyLLM::ServerError, 'Overloaded' if attempts == 1

      RubyLLM::Message.new(role: :assistant, content: 'Hel')
    end
    chat.with_fallbacks(model_for(:anthropic))
    events(read_stream(stream_for(user_message('Hi')))).map { |event| event['type'] }
  end

  it "sends a reply's thinking when its model streamed none" do
    allow(chat.provider).to receive(:complete).and_return(
      RubyLLM::Message.new(role: :assistant, content: 'Yes', thinking: RubyLLM::Thinking.build(text: 'Hmm'))
    )

    found = events(read_stream(stream_for(user_message('Sure?'))))

    expect(found.filter_map { |event| [event['type'], event['delta']] if event['delta'] })
      .to eq([%w[reasoning-delta Hmm], %w[text-delta Yes]])
  end

  it 'starts the step again when a fallback model takes over a reply that streamed' do
    expect(fail_once(streamed: true)).to eq(%w[start start-step text-start text-delta reset-step text-start
                                               text-delta text-end finish-step finish])
  end

  it "sends a reply's text when its model streamed none, after a fallback and after a tool round" do
    attempts = 0
    call = tool_call(:weather, city: 'Berlin')
    chat.with_tools(weather)
    allow(chat.provider.class).to receive(:new).and_return(chat.provider)
    allow(chat.provider).to receive(:complete) do |*, &block|
      attempts += 1
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Checking', index: 0)) if attempts == 1
      raise RubyLLM::ServerError, 'Overloaded' if attempts == 1
      next RubyLLM::Message.new(role: :assistant, content: 'Checking', tool_calls: { call.id => call }) if attempts == 2

      RubyLLM::Message.new(role: :assistant, content: 'Sunny.')
    end
    chat.with_fallbacks(model_for(:anthropic))

    found = events(read_stream(stream_for(user_message('Weather?'))))

    expect(found.select { |event| event['type'] == 'text-delta' }.map { |event| event['delta'] })
      .to eq(%w[Checking Checking Sunny.])
  end

  it 'keeps the step when the failed model streamed nothing' do
    expect(fail_once(streamed: false)).to eq(%w[start start-step text-start text-delta text-end finish-step finish])
  end

  describe 'reading the request' do
    it 'reads the text and the files of the newest user message' do
      file = { 'type' => 'file', 'mediaType' => 'text/plain', 'filename' => 'notes.txt',
               'url' => "data:text/plain;base64,#{['Buy milk'].pack('m0')}" }
      input = described_class.parse(JSON.generate(user_message('Read this', files: [file])), format: :ai_sdk)

      expect(input).to have_attributes(format: :ai_sdk, message: 'Read this')
      expect(input.attachments.sole).to have_attributes(filename: 'notes.txt', mime_type: 'text/plain',
                                                        content: 'Buy milk')
    end

    it 'reads the one message a front end that sends only the newest one sends' do
      body = StringIO.new(JSON.generate('message' => user_message('Hi')['messages'].first))

      expect(described_class.parse(body, format: :ai_sdk).message).to eq('Hi')
    end

    it 'reads a data URL that is not Base64, and a message with no text as none' do
      file = { 'type' => 'file', 'mediaType' => 'text/plain', 'url' => 'data:text/plain,Buy%20milk' }

      expect(described_class.parse(user_message('', files: [file]), format: :ai_sdk).attachments.sole.content)
        .to eq('Buy milk')
      expect(described_class.parse(user_message('', files: [file.merge('url' => 'data:text/plain,C++%20guide')]),
                                   format: :ai_sdk).attachments.sole.content).to eq('C++ guide')
      with_charset = file.merge('url' => 'data:text/plain;charset=UTF-8,Buy%20milk')
      expect(described_class.parse(user_message('', files: [with_charset]), format: :ai_sdk).attachments.sole.content)
        .to eq('Buy milk')
      encoded = file.merge('url' => "data:text/plain;charset=UTF-8;base64,#{['Buy milk'].pack('m0')}")
      expect(described_class.parse(user_message('', files: [encoded]), format: :ai_sdk).attachments.sole.content)
        .to eq('Buy milk')
      malformed = file.merge('url' => 'data:text/plain;base64,!')
      expect { described_class.parse(user_message('', files: [malformed]), format: :ai_sdk) }
        .to raise_error(ArgumentError)
      expect(described_class.parse(user_message('', files: [file.except('mediaType')]), format: :ai_sdk)
        .attachments.sole.mime_type).to eq('text/plain')
      expect(described_class.parse(user_message(''), format: :ai_sdk).message).to be_nil
      expect(described_class.parse(user_message(''), format: :ai_sdk).inspect).to include('format: :ai_sdk')
    end

    it 'refuses files at an address, which RubyLLM would fetch' do
      file = { 'type' => 'file', 'mediaType' => 'image/png', 'url' => 'http://169.254.169.254/latest' }

      expect { described_class.parse(user_message('Look', files: [file]), format: :ai_sdk) }
        .to raise_error(ArgumentError, 'Files must arrive as data: URLs.')
    end

    it 'refuses a body that is not a conversation' do
      expect { described_class.parse('nope', format: :ai_sdk) }.to raise_error(ArgumentError, /not JSON/)
      expect { described_class.parse({}, format: :ai_sdk) }.to raise_error(ArgumentError, /no messages/)
      expect { described_class.parse('[]', format: :ai_sdk) }.to raise_error(ArgumentError, /not a JSON object/)
      expect { described_class.parse('null', format: :ai_sdk) }.to raise_error(ArgumentError, /not a JSON object/)
      broken = { 'messages' => [{ 'role' => 'user', 'parts' => [nil] }] }
      expect { described_class.parse(broken, format: :ai_sdk) }
        .to raise_error(ArgumentError, /must be an object/)
      expect { described_class.parse({ 'messages' => [{ 'role' => 'system' }] }, format: :ai_sdk) }
        .to raise_error(ArgumentError, /"system" message/)
      expect { described_class.parse({}, format: :ag_wire) }.to raise_error(ArgumentError, /Unknown UI stream/)
      expect { described_class.parse({}, format: nil) }.to raise_error(ArgumentError, /Unknown UI stream/)
    end

    it 'needs input or a block' do
      expect { described_class.new(chat, format: :ai_sdk) }.to raise_error(ArgumentError, /input: or a block/)
    end
  end

  describe 'messages for a page that reloads' do
    it 'ignores parts that answer nothing' do
      request = { 'messages' => [{ 'id' => 'a1', 'role' => 'assistant', 'parts' => [
        { 'type' => 'tool-issue_refund', 'toolCallId' => 'c1', 'state' => 'approval-responded', 'input' => {} },
        { 'type' => 'dynamic-tool', 'toolName' => 'lookup', 'toolCallId' => 'c2', 'state' => 'output-available',
          'input' => {}, 'output' => 'yes' },
        { 'type' => 'tool-lookup', 'toolCallId' => 'c3', 'state' => 'output-available', 'input' => {},
          'output' => 'no' }
      ] }] }

      expect(described_class.parse(request, format: :ai_sdk).answers).to be_empty
    end

    it 'keeps the files a reply returned and the pages it searched' do
      image = RubyLLM::Attachment.new(StringIO.new('PNG'), filename: 'chart.png', mime_type: 'image/png')
      chat.add_message(role: :user, content: 'Chart it')
      reply = chat.add_message(role: :assistant, content: 'Here.', attachments: [image])
      allow(reply).to receive(:web_sources).and_return([RubyLLM::WebSource.new(url: 'https://ruby-lang.org')])

      parts = JSON.parse(JSON.generate(described_class.messages(chat, format: :ai_sdk))).last['parts']

      expect(parts.map { |part| part['type'] }).to eq(%w[step-start text source-url file])
      expect(parts[2]['url']).to eq('https://ruby-lang.org')
    end

    it 'keeps files, thinking, and cited pages' do
      file = RubyLLM::Attachment.new(StringIO.new('Buy milk'), filename: 'notes.txt', mime_type: 'text/plain')
      chat.add_message(role: :user, content: nil, attachments: [file])
      chat.add_message(role: :assistant, content: 'Noted.', thinking: RubyLLM::Thinking.build(text: 'A list'),
                       citations: [RubyLLM::Citation.new(title: 'notes.txt'),
                                   RubyLLM::Citation.new(url: 'https://ruby-lang.org')])

      messages = JSON.parse(JSON.generate(described_class.messages(chat, format: :ai_sdk)))

      expect(messages.first['parts']).to eq([{ 'type' => 'file', 'mediaType' => 'text/plain',
                                               'url' => "data:text/plain;base64,#{['Buy milk'].pack('m0')}",
                                               'filename' => 'notes.txt' }])
      expect(messages.last['parts'].map { |part| part['type'] }).to eq(%w[step-start reasoning text source-url])
      expect(RubyLLM::UIStream::AISDK.output('42')).to eq('42')
      record_ui_stream(nil, messages)
    end

    it 'groups a turn into one assistant message, with a step for each response' do
      stub_replies tool_call(:weather, city: 'Berlin'), 'It is sunny.'
      chat.with_tools(weather).ask('Weather in Berlin?')
      call = chat.messages.find(&:tool_call?).tool_calls.first

      messages = JSON.parse(JSON.generate(described_class.messages(chat, format: :ai_sdk)))

      expect(messages.map { |message| message['role'] }).to eq(%w[user assistant])
      expect(messages.last['parts']).to eq(
        [{ 'type' => 'step-start' },
         { 'type' => 'tool-weather', 'toolCallId' => call.id, 'input' => { 'city' => 'Berlin' },
           'state' => 'output-available', 'output' => 'Sunny in Berlin' },
         { 'type' => 'step-start' },
         { 'type' => 'text', 'text' => 'It is sunny.', 'state' => 'done' }]
      )
      record_ui_stream(nil, messages)
    end

    def form_question
      schema = { 'type' => 'object', 'properties' => { 'date' => { 'type' => 'string' } } }
      RubyLLM::Question.from_h(
        { 'id' => 'q1', 'params' => { 'mode' => 'form', 'message' => 'Pick a date', 'requestedSchema' => schema } },
        tool_call: RubyLLM::ToolCall.new(id: 'call_1', name: 'ask_user', arguments: {})
      )
    end

    it 'shows a question the chat waits on when there are no messages' do
      question = form_question

      turns = RubyLLM::UIStream::AISDK.messages([], [question], denied: ->(_) { [] })

      expect(turns.map { |turn| turn[:role] }).to eq(['assistant'])
      expect(turns.first[:parts].map { |part| part[:type] }).to eq(['dynamic-tool'])
      expect(turns.first[:parts].first[:toolCallId]).to eq(question.id)
    end

    it 'gives a question the chat waits on its own assistant message after a user message' do
      question = form_question
      messages = [
        RubyLLM::Message.new(role: :user, content: 'Book my trip'),
        RubyLLM::Message.new(role: :assistant, content: 'Checking dates'),
        RubyLLM::Message.new(role: :assistant, content: 'Which one suits you?'),
        RubyLLM::Message.new(role: :user, content: 'Actually prefer next week')
      ]

      turns = RubyLLM::UIStream::AISDK.messages(messages, [question], denied: ->(_) { [] })

      expect(turns.map { |turn| turn[:role] }).to eq(%w[user assistant user assistant])
      expect(turns.map { |turn| turn[:id] }.uniq.size).to eq(turns.size)
      expect(turns[2][:parts].map { |part| part[:type] }).to eq(['text'])
      expect(turns.last[:parts].map { |part| part[:toolCallId] }).to eq([question.id])
    end

    it 'gives that message an ID no record has' do
      record = Struct.new(:id, :to_llm)
      messages = %w[message-2 message-3].map do |id|
        record.new(id, RubyLLM::Message.new(role: :user, content: 'Book my trip'))
      end

      turns = RubyLLM::UIStream::AISDK.messages(messages, [form_question], denied: ->(_) { [] })

      expect(turns.map { |turn| turn[:id] }).to eq(%w[message-2 message-3 message-4])
    end

    it 'adds no assistant message after a user message when the chat waits on nothing' do
      messages = [RubyLLM::Message.new(role: :user, content: 'Book my trip')]

      turns = RubyLLM::UIStream::AISDK.messages(messages, [], denied: ->(_) { [] })

      expect(turns.map { |turn| turn[:role] }).to eq(['user'])
    end

    it 'keeps an approval and a question the chat waits on' do
      stub_replies tool_call(:issue_refund, order_id: '42')
      chat.with_tools(refund, seat).ask('Refund order 42')
      approval = chat.pending_questions.sole

      parts = described_class.messages(chat, format: :ai_sdk).last[:parts]

      expect(parts.last).to include(state: 'approval-requested', approval: { id: approval.id })
    end
  end
end
