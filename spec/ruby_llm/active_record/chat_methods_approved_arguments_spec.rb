# frozen_string_literal: true

require 'rails_helper'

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

  it 'approves with arguments in one process and runs them in another' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)

    Chat.find(chat.id).approve(pending.id, arguments: { order_id: '42', amount: 50 })
    process(chat).complete

    expect(executions).to eq([{ order_id: '42', amount: 50 }])
    expect(row(pending).arguments).to eq('order_id' => '42', 'amount' => 500)
    expect(row(pending).result.content).to end_with('It ran with: {"amount":50,"order_id":"42"}')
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

  it 'leaves the arguments of a running call unchanged' do
    chat = Chat.create!(model: model_for(:openai))
    pending = park(chat, refund_call)
    RubyLLM::ActiveRecord::ToolCall.where(tool_call_id: pending.id).update_all(claimed_until: 10.minutes.from_now)

    Chat.find(chat.id).approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })

    expect(row(pending).mcp_result).to be_nil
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

  it 'runs approved arguments in a table without claims' do
    without_tool_call_column(:claimed_until) do
      chat = Chat.create!(model: model_for(:openai))
      pending = park(chat, refund_call)

      Chat.find(chat.id).approve(pending.id, arguments: { 'order_id' => '42', 'amount' => 50 })

      expect(row(pending).mcp_result).to eq('arguments' => { 'order_id' => '42', 'amount' => 50 })
    end
  end
end
