# frozen_string_literal: true

require 'rails_helper'
require_relative '../../support/query_helpers'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  let(:executions) { [] }
  let(:refund_tool) do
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

  def park(chat, call)
    chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }))
    call
  end

  def process(chat)
    Chat.find(chat.id).with_tools(refund_tool).tap do |record|
      allow(record.to_llm.provider).to receive(:complete)
        .and_return(RubyLLM::Message.new(role: :assistant, content: 'Done'))
    end
  end

  def refund_call(name: 'refund', remote: false)
    RubyLLM::ToolCall.new(id: "call_#{SecureRandom.hex(4)}", name:, remote:,
                          arguments: { 'order_id' => '42', 'amount' => 500 })
  end

  def row(call)
    RubyLLM::ActiveRecord::ToolCall.find_by!(tool_call_id: call.id)
  end

  def reviewed_computer
    driver = Struct.new(:width, :height).new(1280, 800)
    reviewed = Class.new(RubyLLM::Computer) { requires_approval }
    reviewed.new(driver)
  end

  def computer_chat
    click_chat(reviewed_computer)
  end

  def click_function
    Class.new(RubyLLM::Tool) do
      namespace 'computer'
      requires_approval

      def self.tool_name = 'left_click'
      def execute(**) = 'OK'
    end
  end

  def click_response(id)
    call = RubyLLM::ToolCall.new(id:, namespace: 'computer', name: 'left_click',
                                 arguments: { 'coordinate' => [20, 30] })
    RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { id => call })
  end

  def click_chat(tool)
    chat = Chat.create!(model: model_for(:anthropic, :client_toolset)).with_tools(tool)
    allow(chat.to_llm.provider).to receive(:complete).and_return(click_response('click_1'))
    chat.ask('Save')
    chat
  end

  it 'rejects computer edits after a reload without requiring the driver to be reconnected' do
    chat = computer_chat
    question = Chat.find(chat.id).pending_questions.first
    expect { question.approve(arguments: { coordinate: [1, 2] }) }.to raise_error(ArgumentError, /Computer actions/)
    expect(row(question.tool_call).approval).to eq('pending')
    question.approve
    expect(row(question.tool_call).approval).to eq('approved')
  end

  it 'still rejects computer edits after a decline with a note and a reload without the driver' do
    chat = computer_chat
    question = chat.pending_questions.sole
    chat.decline(question, 'Wrong button')

    restored = Chat.find(chat.id)
    expect { restored.approve(question.id, arguments: { coordinate: [1, 2] }) }
      .to raise_error(ArgumentError, /Computer actions/)
    expect(row(question.tool_call).approval).to eq('denied')
    expect(restored.persisted_decline_note(question.tool_call)).to eq('Wrong button')

    restored.approve(question.id)
    expect(row(question.tool_call).mcp_result).to eq('computer' => true)
  end

  it 'rejects a remembered computer approval after a reload without the driver' do
    chat = computer_chat
    question = Chat.find(chat.id).pending_questions.sole

    expect { question.approve(remember: true) }.to raise_error(ArgumentError, /cannot be remembered/)
    expect(question).not_to be_answered
    expect(Chat.find(chat.id).pending_questions.sole.id).to eq(question.id)

    question.approve
    expect(row(question.tool_call).approval).to eq('approved')
  end

  context 'when the computer needs no approval' do
    let(:driver) { Struct.new(:width, :height).new(1280, 800) }
    let(:computer) { RubyLLM::Computer.new(driver) }

    def generate_click
      chat = Chat.create!(model: model_for(:anthropic, :client_toolset)).with_tools(computer)
      allow(chat.to_llm.provider).to receive(:complete).and_return(click_response('click_1'))
      call = chat.ask_later('Save').generate.tool_calls.first
      [Chat.find(chat.id), call]
    end

    it 'rejects edits and remembered approvals after a driverless reload without prompting' do
      restored, call = generate_click

      expect(restored.pending_questions).to be_empty
      expect { restored.approve(call.id, arguments: { coordinate: [1, 2] }) }
        .to raise_error(ArgumentError, /Computer actions/)
      expect { restored.approve(call.id, remember: true) }.to raise_error(ArgumentError, /cannot be remembered/)
      expect(row(call).approval).to be_nil

      allow(driver).to receive(:perform)
      restored.with_tools(computer).run_tools
      expect(driver).to have_received(:perform).with(:click, x: 20, y: 30, button: :left, count: 1, keys: [])
    end

    it 'retains the original action without mcp_result and does not prompt' do
      without_tool_call_column(:mcp_result) do
        restored, call = generate_click

        expect(restored.pending_questions).to be_empty
        expect { restored.approve(call.id, remember: true) }.to raise_error(ArgumentError, /cannot be remembered/)
        expect(row(call).to_llm.arguments).to eq(call.arguments)
        expect(row(call).approval).to be_nil
      end
    end

    it 'preserves malformed computer arguments without mcp_result' do
      without_tool_call_column(:mcp_result) do
        chat = Chat.create!(model: model_for(:anthropic, :client_toolset)).with_tools(computer)
        call = RubyLLM::ToolCall.new(id: 'partial', namespace: 'computer', name: 'left_click',
                                     arguments: {}, malformed_arguments: '{"coordinate":')
        park(chat, call)

        expect(row(call).to_llm.malformed_arguments).to eq('{"coordinate":')
        expect(row(call).to_llm.arguments).to eq({})
      end
    end
  end

  it 'approves with arguments in one process and runs them in another' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)

    Chat.find(chat.id).approve(pending.id, arguments: { order_id: '42', amount: 50 })
    process(chat).complete

    expect(executions).to eq([{ order_id: '42', amount: 50 }])
    expect(row(pending).arguments).to eq('order_id' => '42', 'amount' => 500)
    expect(row(pending).result.content).to end_with('changed arguments: {"amount":50,"order_id":"42"}')
    expect(row(pending).mcp_result).to be_nil
  end

  it 'runs the arguments approved through a persisted question' do
    chat = Chat.create!(model: model_for(:openai)).with_tools(refund_tool)
    park(chat, refund_call)

    question = Chat.find(chat.id).pending_questions.first
    question.approve(arguments: question.tool_call.arguments.merge('amount' => 50))
    process(chat).complete

    expect(executions).to eq([{ order_id: '42', amount: 50 }])
  end

  it 'applies arguments approved on a chat whose conversation is loaded' do
    chat = process(Chat.create!(model: model_for(:openai)))
    pending = park(chat, refund_call)

    chat.approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })
    chat.complete

    expect(executions).to eq([{ order_id: '42', amount: 50 }])
  end

  it "runs the model's arguments once approved again without arguments" do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)

    Chat.find(chat.id).approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })
    Chat.find(chat.id).approve(pending.id)
    process(chat).complete

    expect(executions).to eq([{ order_id: '42', amount: 500 }])
  end

  it "runs the model's arguments once a loaded chat is approved again without arguments" do
    chat = process(Chat.create!(model: model_for(:openai)))
    pending = park(chat, refund_call)

    chat.approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })
    chat.approve(pending.id)
    chat.complete

    expect(executions).to eq([{ order_id: '42', amount: 500 }])
  end

  it 'runs the arguments another instance approved last' do
    chat = process(Chat.create!(model: model_for(:openai)))
    pending = park(chat, refund_call)

    chat.approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })
    Chat.find(chat.id).approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 25 })
    chat.complete

    expect(executions).to eq([{ order_id: '42', amount: 25 }])
  end

  it "runs the model's arguments once another instance approves again without arguments" do
    chat = process(Chat.create!(model: model_for(:openai)))
    pending = park(chat, refund_call)

    chat.approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })
    Chat.find(chat.id).approve(pending.id)
    chat.complete

    expect(executions).to eq([{ order_id: '42', amount: 500 }])
  end

  it 'records the decision and its arguments in one update' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)
    record = Chat.find(chat.id)

    updates = QueryHelpers.matching(/UPDATE ["`]ruby_llm_tool_calls["`]/) do
      record.approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })
    end

    expect(updates.size).to eq(1)
    expect(row(pending).attributes.values_at('approval', 'mcp_result'))
      .to eq(['approved', { 'arguments' => { 'order_id' => '42', 'amount' => 50 } }])
  end

  it 'clears arguments another instance stored after this one loaded the call' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)
    record = Chat.find(chat.id)
    allow(record).to receive(:tool_call_record).and_wrap_original do |original, *args|
      original.call(*args).tap do
        Chat.find(chat.id).approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })
      end
    end

    record.approve(pending.id)

    expect(row(pending).mcp_result).to be_nil
  end

  it 'refuses arguments for a call that already started' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)
    RubyLLM::ActiveRecord::ToolCall.where(tool_call_id: pending.id)
                                   .update_all(mcp_state: { 'task' => { 'taskId' => 't1' } })

    expect { Chat.find(chat.id).approve(pending.id, arguments: { 'amount' => 50 }) }
      .to raise_error(ArgumentError, /already started/)
  end

  def start(call)
    RubyLLM::ActiveRecord::ToolCall.where(tool_call_id: call.id)
                                   .update_all(mcp_state: { 'task' => { 'taskId' => 't1' } })
  end

  def starting_after_load(record, call)
    allow(record).to receive(:tool_call_record).and_wrap_original do |original, *args|
      original.call(*args).tap { start(call) }
    end
    record
  end

  it 'keeps the arguments a call started with when it is approved again without arguments' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)
    Chat.find(chat.id).approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })
    start(pending)

    Chat.find(chat.id).approve(pending.id)

    expect(row(pending).mcp_result).to eq('arguments' => { 'order_id' => '42', 'amount' => 50 })
  end

  it 'refuses arguments for a call that started after this instance loaded it' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)
    record = starting_after_load(Chat.find(chat.id), pending)

    expect { record.approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 }) }
      .to raise_error(ArgumentError, /already started/)
    expect(row(pending).mcp_result).to be_nil
  end

  it 'keeps the arguments of a call that started after this instance loaded it' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)
    Chat.find(chat.id).approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })
    record = starting_after_load(Chat.find(chat.id), pending)

    record.approve(pending.id)

    expect(row(pending).mcp_result).to eq('arguments' => { 'order_id' => '42', 'amount' => 50 })
  end

  it 'keeps an approval recorded just before the call started' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)
    record = Chat.find(chat.id)
    record.to_llm
    allow(record).to receive(:record_approval).and_wrap_original do |original, *args|
      original.call(*args).tap { start(pending) }
    end

    expect(record.approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })).to eq(record)
    expect(row(pending).mcp_result).to eq('arguments' => { 'order_id' => '42', 'amount' => 50 })
  end

  it 'refuses false as arguments and records no decision' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)

    expect { Chat.find(chat.id).approve(pending.id, arguments: false) }
      .to raise_error(ArgumentError, /not FalseClass/)
    expect(row(pending).approval).to be_nil
  end

  it 'leaves the arguments of a running call unchanged' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)
    RubyLLM::ActiveRecord::ToolCall.where(tool_call_id: pending.id).update_all(claimed_until: 10.minutes.from_now)

    Chat.find(chat.id).approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })

    expect(row(pending).mcp_result).to be_nil
  end

  it 'leaves a loaded chat unapproved when the approval is not recorded' do
    chat = process(Chat.create!(model: model_for(:openai)))
    pending = park(chat, refund_call)
    RubyLLM::ActiveRecord::ToolCall.where(tool_call_id: pending.id).update_all(claimed_until: 10.minutes.from_now)

    chat.approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })
    RubyLLM::ActiveRecord::ToolCall.where(tool_call_id: pending.id).update_all(claimed_until: nil)
    chat.complete

    expect(executions).to be_empty
    expect(chat.pending_questions.map(&:id)).to eq([pending.id])
  end

  it 'refuses arguments for a remote call and records no decision' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call(name: 'deploy', remote: true))

    expect { Chat.find(chat.id).approve(pending.id, arguments: { 'env' => 'staging' }) }
      .to raise_error(ArgumentError, /deploy runs on the provider/)
    expect(row(pending).approval).to eq('pending')
  end

  it 'reads no arguments for a call it has no record of' do
    chat = Chat.create!(model: model_for(:openai))

    expect(chat.persisted_approved_arguments(refund_call)).to be_nil
  end

  def without_tool_call_column(column)
    ActiveRecord::Base.transaction do
      ActiveRecord::Base.connection.remove_column(:ruby_llm_tool_calls, column)
      RubyLLM::ActiveRecord::ToolCall.reset_column_information
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    RubyLLM::ActiveRecord::ToolCall.reset_column_information
  end

  it 'keeps a computer approval pending without mcp_result or a reconnected driver' do
    without_tool_call_column(:mcp_result) do
      chat = Chat.find(computer_chat.id)
      question = chat.pending_questions.sole

      expect { chat.approve(question.id, remember: true) }.to raise_error(ArgumentError, /cannot be remembered/)
      pending = Chat.find(chat.id).pending_questions.sole
      expect(pending.id).to eq(question.id)
      expect(pending.tool_call.arguments).to eq('coordinate' => [20, 30])

      pending.approve
      expect(row(pending.tool_call).approval).to eq('approved')
    end
  end

  def expect_visible_computer_approval
    chat = click_chat(click_function)
    first = Chat.find(chat.id).pending_questions.sole
    first.approve(remember: true)
    expect(row(first.tool_call).approval).to eq('remembered')

    allow(chat.to_llm.provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'Done'), click_response('click_2'))
    chat.complete
    chat.with_tools(nil).with_tools(reviewed_computer).ask('Save again')

    expect(chat).to be_waiting
    question = chat.pending_questions.sole
    restored = Chat.find(chat.id)
    expect(restored.pending_questions.map(&:id)).to eq([question.id])
    restored.approve(question.id)
    expect(row(question.tool_call).approval).to eq('approved')
    expect(restored.pending_questions).to be_empty
  end

  it 'lists a computer approval after remembering a function with the same namespace and name' do
    expect_visible_computer_approval
  end

  it 'lists a computer approval despite a remembered function even without mcp_result' do
    without_tool_call_column(:mcp_result) { expect_visible_computer_approval }
  end

  it "runs the model's arguments in a table without the mcp_result column, and refuses others" do
    without_tool_call_column(:mcp_result) do
      chat = Chat.create!(model: model_for(:openai))
      pending = park(chat, refund_call)

      expect { Chat.find(chat.id).approve(pending.id, arguments: { 'amount' => 50 }) }
        .to raise_error(ArgumentError, /mcp_result column/)
      Chat.find(chat.id).approve(pending.id)
      process(chat).complete

      expect(executions).to eq([{ order_id: '42', amount: 500 }])
    end
  end

  it 'leaves a loaded chat unapproved when the table cannot keep the arguments' do
    without_tool_call_column(:mcp_result) do
      chat = process(Chat.create!(model: model_for(:openai)))
      pending = park(chat, refund_call)

      expect { chat.approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 }) }
        .to raise_error(ArgumentError, /mcp_result column/)
      chat.complete

      expect(executions).to be_empty
      expect(chat.pending_questions.map(&:id)).to eq([pending.id])
    end
  end

  it 'runs approved arguments in a table without claims' do
    without_tool_call_column(:claimed_until) do
      chat = Chat.create!(model: model_for(:openai))
      pending = park(chat, refund_call)

      Chat.find(chat.id).approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })

      expect(row(pending).mcp_result).to eq('arguments' => { 'order_id' => '42', 'amount' => 50 })
    end
  end
end
