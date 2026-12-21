# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:executions) { [] }
  let(:refund) do
    runs = executions
    Class.new(RubyLLM::Tool) do
      requires_approval
      define_singleton_method(:tool_name) { 'refund' }
      parameter :order_id
      parameter :amount, type: :integer
      define_method(:execute) do |order_id:, amount:|
        runs << { order_id:, amount: }
        "refunded #{amount}"
      end
    end
  end

  def calls(*ids, name: 'refund', remote: false, arguments: { 'order_id' => '42', 'amount' => 500 })
    tool_calls = ids.to_h { |id| [id, RubyLLM::ToolCall.new(id:, name:, arguments:, remote:)] }
    RubyLLM::Message.new(role: :assistant, content: '', tool_calls:)
  end

  def stubbed_chat(*responses)
    chat = RubyLLM.chat.with_tools(refund)
    allow(chat.provider).to receive(:complete)
      .and_return(*responses, RubyLLM::Message.new(role: :assistant, content: 'All done'))
    chat
  end

  def result_for(chat, id)
    chat.messages.find { |message| message.tool_call_id == id }
  end

  def pending_id(chat)
    chat.pending_questions.first.id
  end

  it 'runs an approved call with the arguments given in place of the model' do
    chat = stubbed_chat(calls('call_1'))
    chat.ask('Refund order 42')

    chat.approve(pending_id(chat), arguments: { order_id: '42', amount: 50 }).complete

    expect(executions).to eq([{ order_id: '42', amount: 50 }])
  end

  it 'keeps the model call and tells the model the arguments that ran' do
    chat = stubbed_chat(calls('call_1'))
    chat.ask('Refund order 42')
    id = pending_id(chat)

    chat.approve(id, arguments: { 'order_id' => '42', 'amount' => 50 }).complete

    expect(chat.messages.find(&:tool_call?).tool_calls[id].arguments).to eq('order_id' => '42', 'amount' => 500)
    expect(result_for(chat, id).content).to eq(
      "refunded 50\n\nThe user approved this call with changed arguments: {\"amount\":50,\"order_id\":\"42\"}"
    )
  end

  it 'shows the arguments that ran to the tool call callbacks and event' do
    instrumenter = CaptureInstrumenter.new
    previous = RubyLLM.config.instrumenter
    RubyLLM.config.instrumenter = instrumenter
    seen = []
    begin
      chat = stubbed_chat(calls('call_1'))
      chat.before_tool_call { |tool_call| seen << tool_call.arguments }
      chat.ask('Refund order 42')
      chat.approve(pending_id(chat), arguments: { 'order_id' => '42', 'amount' => 50 }).complete
    ensure
      RubyLLM.config.instrumenter = previous
    end

    ran = instrumenter.events.filter_map { |name, payload| payload[:tool_arguments] if name == 'tool_call.ruby_llm' }
    expect(seen).to eq([{ 'amount' => 50, 'order_id' => '42' }])
    expect(ran).to eq([{ 'amount' => 50, 'order_id' => '42' }])
  end

  it 'approves through the question with arguments' do
    chat = stubbed_chat(calls('call_1'))
    chat.ask('Refund order 42')
    question = chat.pending_questions.first

    question.approve(arguments: question.tool_call.arguments.merge('amount' => 50))
    chat.complete

    expect(executions).to eq([{ order_id: '42', amount: 50 }])
  end

  it "runs the model's arguments when approved again without arguments" do
    chat = stubbed_chat(calls('call_1'))
    chat.ask('Refund order 42')

    id = pending_id(chat)

    chat.approve(id, arguments: { 'order_id' => '42', 'amount' => 50 })
    chat.approve(id).complete

    expect(executions).to eq([{ order_id: '42', amount: 500 }])
    expect(result_for(chat, id).content).to eq('refunded 500')
  end

  it 'applies the arguments to the approved call only' do
    chat = stubbed_chat(calls('call_1'), calls('call_2'))
    chat.ask('Refund order 42')

    chat.approve(pending_id(chat), remember: true, arguments: { 'order_id' => '42', 'amount' => 50 }).complete

    expect(executions).to eq([{ order_id: '42', amount: 50 }, { order_id: '42', amount: 500 }])
  end

  it 'refuses arguments for a remote call, which the provider runs' do
    chat = RubyLLM.chat
    chat.add_message(calls('call_1', name: 'deploy', remote: true))

    expect { chat.approve('call_1', arguments: { 'env' => 'staging' }) }
      .to raise_error(ArgumentError, /deploy runs on the provider/)
    expect(chat.pending_questions.map(&:id)).to eq(['call_1'])
  end

  it 'refuses arguments that are not a Hash' do
    chat = RubyLLM.chat.with_tools(refund)
    chat.add_message(calls('call_1'))

    expect { chat.approve('call_1', arguments: ['50']) }.to raise_error(ArgumentError, /must be a Hash, not Array/)
  end

  it 'refuses arguments for an unknown call' do
    expect { RubyLLM.chat.approve('missing', arguments: {}) }.to raise_error(ArgumentError, /Unknown tool call/)
  end

  it 'refuses arguments on an approval no chat asked' do
    question = RubyLLM::Question.approval(RubyLLM::ToolCall.new(id: 'call_1', name: 'refund'), chat: nil)

    expect { question.approve(arguments: {}) }.to raise_error(ArgumentError, /Only a chat/)
  end

  it 'accepts an approval no chat asked without arguments' do
    question = RubyLLM::Question.approval(RubyLLM::ToolCall.new(id: 'call_1', name: 'refund'), chat: nil)

    expect(question.approve.response).to eq(RubyLLM::Question::ACCEPTED)
  end

  it 'keeps arguments approved on a copy of the chat to the copy' do
    chat = stubbed_chat(calls('call_1'))
    chat.ask('Refund order 42')
    id = pending_id(chat)
    chat.approve(id)
    branch = chat.dup

    branch.approve(id, arguments: { 'order_id' => '42', 'amount' => 50 })
    chat.complete

    expect(executions).to eq([{ order_id: '42', amount: 500 }])
  end

  def tool_returning(&body)
    Class.new(RubyLLM::Tool) do
      requires_approval
      define_singleton_method(:tool_name) { 'refund' }
      parameter :order_id
      parameter :amount, type: :integer
      define_method(:execute, &body)
    end
  end

  def approved_with(tool, arguments = { 'order_id' => '42', 'amount' => 50 })
    chat = RubyLLM.chat.with_tools(tool)
    allow(chat.provider).to receive(:complete)
      .and_return(calls('call_1'), RubyLLM::Message.new(role: :assistant, content: 'All done'))
    chat.ask('Refund order 42')
    id = pending_id(chat)
    yield chat if block_given?
    chat.approve(id, arguments:).complete
    result_for(chat, id)
  end

  it 'refuses false as arguments instead of running the model arguments' do
    chat = stubbed_chat(calls('call_1'))
    chat.ask('Refund order 42')
    question = chat.pending_questions.first

    expect { chat.approve(question.id, arguments: false) }.to raise_error(ArgumentError, /not FalseClass/)
    expect { question.approve(arguments: false) }.to raise_error(ArgumentError, /not FalseClass/)
    expect(executions).to be_empty
  end

  it 'keeps an error result a JSON object with the note in a field of its own' do
    result = approved_with(tool_returning { |**| { error: 'Card declined' } })

    expect(result.tool_error_message).to eq('Card declined')
    expect(JSON.parse(result.content)['arguments_note']).to include('"amount":50')
  end

  it 'keeps search results parseable when it adds the note' do
    tool = tool_returning { |**| RubyLLM::SearchResults.new(title: 'Policy', text: 'Refunds within 30 days') }

    result = approved_with(tool)

    results = RubyLLM::SearchResults.from_content(result.content).results
    expect(results.map { |entry| entry[:title] }).to eq(['Policy', 'Approved arguments'])
    expect(results.last[:text]).to include('"amount":50')
  end

  it 'notes the approved arguments as they were before the tool changed them' do
    tool = tool_returning do |order_id:, amount:|
      order_id << '-mutated'
      "refunded #{amount}"
    end

    result = approved_with(tool)

    expect(result.content).to end_with('{"amount":50,"order_id":"42"}')
  end

  it 'does not claim a call ran when a callback skipped it' do
    result = approved_with(refund) { |chat| chat.around_tool_call { |_tool_call, &_run| nil } }

    expect(executions).to be_empty
    expect(result.content).to include('approved this call with changed arguments')
    expect(result.content).not_to include('ran with')
  end

  it 'asks the approval resolver about the arguments the person approved' do
    runs = executions
    tool = Class.new(RubyLLM::Tool) do
      requires_approval { |tool_call| true if tool_call.arguments['amount'] <= 100 }
      define_singleton_method(:tool_name) { 'refund' }
      parameter :order_id
      parameter :amount, type: :integer
      define_method(:execute) do |order_id:, amount:|
        runs << { order_id:, amount: }
        'refunded'
      end
    end

    approved_with(tool)

    expect(executions).to eq([{ order_id: '42', amount: 50 }])
  end

  it 'keeps the approval resolver in charge of the arguments the person approved' do
    runs = executions
    tool = Class.new(RubyLLM::Tool) do
      requires_approval { |tool_call| true if tool_call.arguments['amount'] <= 100 }
      define_singleton_method(:tool_name) { 'refund' }
      parameter :order_id
      parameter :amount, type: :integer
      define_method(:execute) { |**arguments| runs << arguments }
    end

    approved_with(tool, { 'order_id' => '42', 'amount' => 5000 })

    expect(executions).to be_empty
  end

  it 'adds the note to the result a tool halts with' do
    tool = tool_returning { |amount:, **| halt("refunded #{amount}") }

    result = approved_with(tool)

    expect(result.content).to start_with('refunded 50').and end_with('{"amount":50,"order_id":"42"}')
    expect(result.finish_reason).to eq(:halted)
  end

  it "keeps a Hash result's own arguments_note and its error beside the note" do
    result = approved_with(tool_returning { |**| { error: 'Card declined', arguments_note: 'from the tool' } })

    expect(result.tool_error_message).to eq('Card declined')
    expect(JSON.parse(result.content)).to include(
      'arguments_note' => 'from the tool',
      'approved_arguments_note' => end_with('changed arguments: {"amount":50,"order_id":"42"}')
    )
  end

  def conditional_refund(runs)
    Class.new(RubyLLM::Tool) do
      requires_approval { |tool_call| false if tool_call.arguments['amount'] > 100 }
      define_singleton_method(:tool_name) { 'refund' }
      parameter :order_id
      parameter :amount, type: :integer
      define_method(:requires_approval?) { |tool_call = nil| tool_call.arguments['amount'] > 100 }
      define_method(:execute) { |**arguments| runs << arguments }
    end
  end

  it 'asks whether the approved arguments need approval, not the model arguments' do
    chat = RubyLLM.chat.with_tools(conditional_refund(executions))
    chat.add_message(calls('call_1', arguments: { 'order_id' => '42', 'amount' => 50 }))

    chat.approve('call_1', arguments: { 'order_id' => '42', 'amount' => 5000 })
    chat.run_tools

    expect(executions).to be_empty
    expect(result_for(chat, 'call_1').content).to include('denied')
  end

  it 'checks the approval again when the arguments change before the call runs' do
    chat = RubyLLM.chat.with_tools(conditional_refund(executions))
    state = RubyLLM::Chat::ToolCallState.new
    chat.tool_call_state = state
    chat.add_message(calls('call_1', arguments: { 'order_id' => '42', 'amount' => 50 }))
    allow(state).to receive(:started) do |tool_call|
      state.record_approved_arguments(tool_call.id, { 'order_id' => '42', 'amount' => 5000 })
    end

    chat.run_tools

    expect(executions).to be_empty
    expect(result_for(chat, 'call_1').tool_error_message).to include('not approved with the arguments')
  end

  it 'checks the approval again when the approved arguments are cleared before the call runs' do
    runs = executions
    tool = Class.new(RubyLLM::Tool) do
      requires_approval { |tool_call| tool_call.arguments['amount'] <= 100 }
      define_singleton_method(:tool_name) { 'refund' }
      parameter :order_id
      parameter :amount, type: :integer
      define_method(:execute) { |**arguments| runs << arguments }
    end
    chat = RubyLLM.chat.with_tools(tool)
    state = RubyLLM::Chat::ToolCallState.new
    chat.tool_call_state = state
    chat.add_message(calls('call_1', arguments: { 'order_id' => '42', 'amount' => 5000 }))
    chat.approve('call_1', arguments: { 'order_id' => '42', 'amount' => 50 })
    allow(state).to receive(:started) { |tool_call| state.record_approved_arguments(tool_call.id, nil) }

    chat.run_tools

    expect(executions).to be_empty
    expect(result_for(chat, 'call_1').tool_error_message).to include('not approved with the arguments')
  end

  it 'keeps the arguments a call started with when it is approved again without arguments' do
    chat = RubyLLM.chat.with_tools(refund)
    state = RubyLLM::Chat::ToolCallState.new
    chat.tool_call_state = state
    chat.add_message(calls('call_1'))
    call = chat.messages.last.tool_calls['call_1']
    chat.approve('call_1', arguments: { 'order_id' => '42', 'amount' => 50 })
    state.record_input(call, { 'task' => { 'taskId' => 't1' } })

    chat.approve('call_1')

    expect(state.approved_arguments(call)).to eq('order_id' => '42', 'amount' => 50)
  end

  it 'refuses arguments for a call that already started' do
    chat = RubyLLM.chat.with_tools(refund)
    state = RubyLLM::Chat::ToolCallState.new
    chat.tool_call_state = state
    chat.add_message(calls('call_1'))
    state.record_input(chat.messages.last.tool_calls['call_1'], { 'task' => { 'taskId' => 't1' } })

    expect { chat.approve('call_1', arguments: { 'order_id' => '42', 'amount' => 50 }) }
      .to raise_error(ArgumentError, /already started/)
  end

  def running_chat(state)
    chat = RubyLLM.chat.with_tools(refund)
    chat.tool_call_state = state
    chat.add_message(calls('call_1'))
    chat.approve('call_1', arguments: { 'order_id' => '42', 'amount' => 50 })
    chat
  end

  it 'keeps the arguments of a running call when it is approved again without arguments' do
    state = RubyLLM::Chat::ToolCallState.new
    chat = running_chat(state)
    kept = nil
    chat.before_tool_call do |tool_call|
      chat.approve(tool_call.id)
      kept = state.approved_arguments(tool_call)
    end

    chat.run_tools

    expect(kept).to eq('order_id' => '42', 'amount' => 50)
  end

  it 'refuses arguments for a running call' do
    chat = running_chat(RubyLLM::Chat::ToolCallState.new)
    chat.before_tool_call { |tool_call| chat.approve(tool_call.id, arguments: { 'order_id' => '42', 'amount' => 5 }) }

    expect { chat.run_tools }.to raise_error(ArgumentError, /already started/)
    expect(executions).to be_empty
  end

  it 'accepts arguments again once the round a call started in has stopped' do
    chat = running_chat(RubyLLM::Chat::ToolCallState.new)
    stop = true
    chat.before_tool_call { raise 'stopped' if stop }
    expect { chat.run_tools }.to raise_error('stopped')
    stop = false

    chat.approve('call_1', arguments: { 'order_id' => '42', 'amount' => 5 })
    chat.run_tools

    expect(executions).to eq([{ order_id: '42', amount: 5 }])
  end

  it 'leaves a copy made while a call runs free to approve it with arguments' do
    chat = running_chat(RubyLLM::Chat::ToolCallState.new)
    branch = nil
    chat.before_tool_call { branch = chat.dup }
    chat.run_tools

    branch.approve('call_1', arguments: { 'order_id' => '42', 'amount' => 5 })
    branch.run_tools

    expect(executions).to eq([{ order_id: '42', amount: 50 }, { order_id: '42', amount: 5 }])
  end

  it 'reports an unavailable tool when the approved call has lost its tool' do
    chat = RubyLLM.chat.with_tools(refund)
    chat.add_message(calls('call_1'))
    chat.approve('call_1', arguments: { 'order_id' => '42', 'amount' => 50 })
    chat.with_tools(nil)

    chat.run_tools

    expect(executions).to be_empty
    expect(result_for(chat, 'call_1').tool_error_message).to include('refund')
  end
end
