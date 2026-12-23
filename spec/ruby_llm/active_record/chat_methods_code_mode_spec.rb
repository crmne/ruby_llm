# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  around do |example|
    original = RubyLLM.config.sandbox
    RubyLLM.config.sandbox = UnsandboxedRunner.new
    example.run
  ensure
    RubyLLM.config.sandbox = original
  end

  let(:ran) { [] }
  let(:call_id) { "call_#{SecureRandom.hex(6)}" }
  let(:code) { "puts tools.stock(sku: 'a')\nputs tools.refund(order: '1')" }

  let(:tools) do
    log = ran
    stock = Class.new(RubyLLM::Tool) do
      define_method(:name) { 'stock' }
      description 'Stock'
      parameter :sku
      define_method(:execute) { |sku:| "stock #{sku}".tap { |text| log << text } }
    end
    refund = Class.new(RubyLLM::Tool) do
      define_method(:name) { 'refund' }
      description 'Refund'
      parameter :order
      requires_approval
      define_method(:execute) { |order:| "refund #{order}".tap { |text| log << text } }
    end
    [stock, refund]
  end

  def equipped(chat) = chat.with_tools(*tools).with_code_execution(tools: %w[stock refund], languages: [:ruby])

  def paused_chat
    chat = equipped(Chat.create!(model: model_for(:gemini)))
    chat.add_message(role: :user, content: 'Go')
    call = RubyLLM::ToolCall.new(id: call_id, name: 'run_code', arguments: { 'code' => code })
    chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call_id => call }))
    chat.run_tools
    Chat.find(chat.id)
  end

  def result(chat) = JSON.parse(chat.messages_association.reload.order(:id).last.content)

  it 'approves a call its code made from another process, and runs nothing twice' do
    question = paused_chat.pending_questions.first
    expect([question.id, question.tool_call.name, question.approval?]).to eq(["#{call_id}/2", 'refund', true])

    Chat.find(paused = question.instance_variable_get(:@chat).id).approve(question.id)
    chat = equipped(Chat.find(paused))
    chat.run_tools

    expect(ran).to eq(['stock a', 'refund 1'])
    expect(result(chat)).to include('exit_code' => 0, 'stdout' => "stock a\nrefund 1\n")
    expect(chat.pending_questions).to be_empty
    expect(RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: call_id).mcp_state).to be_nil
  end

  it 'declines it with a note, by the first decision' do
    chat = paused_chat
    chat.decline("#{call_id}/2", 'Shipped already')
    chat.approve("#{call_id}/2")
    equipped(chat).run_tools

    expect(ran).to eq(['stock a'])
    expect(result(chat)['stderr']).to include('Shipped already')
  end

  it 'leaves a question as another process decided it' do
    chat = paused_chat
    question = chat.pending_questions.first
    Chat.find(chat.id).decline(question.id)
    question.approve

    expect(question.response).not_to eq(RubyLLM::Question::ACCEPTED)
  end

  it 'approves it with other arguments, one call at a time' do
    chat = paused_chat
    question = chat.pending_questions.first

    expect { question.approve(remember: true) }.to raise_error(ArgumentError, /one at a time/)
    chat.approve(question, arguments: { 'order' => '9' })
    equipped(chat).run_tools

    expect(ran).to eq(['stock a', 'refund 9'])
  end

  it 'shows the call to an AI SDK front end that reloads the chat, and to an AG-UI one' do
    chat = paused_chat
    part = RubyLLM::UIStream.messages(chat, format: :ai_sdk).last[:parts].last
    interrupt = RubyLLM::UIStream::AGUI.interrupt(chat.pending_questions.first)

    expect(part).to include(type: 'tool-refund', state: 'approval-requested', input: { 'order' => '1' },
                            approval: { id: "#{call_id}/2" })
    expect(interrupt).to include(toolCallId: call_id, message: 'Approve refund({"order":"1"})?')
  end
end
