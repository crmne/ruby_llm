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

  def run_code_record = RubyLLM::ActiveRecord::ToolCall.find_by!(tool_call_id: call_id)

  def program_as_text = match('program' => a_kind_of(String))

  it 'approves a call its code made from another process, and runs nothing twice' do
    question = paused_chat.pending_questions.first
    expect([question.id, question.tool_call.name, question.approval?]).to eq(["#{call_id}/2", 'refund', true])

    Chat.find(paused = question.instance_variable_get(:@chat).id).approve(question.id)
    chat = equipped(Chat.find(paused))
    chat.run_tools

    expect(ran).to eq(['stock a', 'refund 1'])
    expect(result(chat)).to include('exit_code' => 0, 'stdout' => "stock a\nrefund 1\n")
    expect(chat.pending_questions).to be_empty
    expect(run_code_record.mcp_state).to be_nil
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

  context 'when a program passes a NUL to a tool' do
    let(:code) do
      <<~'RUBY'
        text = tools.stock(sku: "a\0")
        puts tools.refund(order: text.size.to_s)
        puts text.bytes.last
      RUBY
    end

    it 'preserves the argument and result when it pauses and runs again' do
      chat = paused_chat
      question = chat.pending_questions.sole
      expect(question.tool_call.arguments).to eq('order' => '8')
      expect(run_code_record[:mcp_state]).to program_as_text

      chat.approve(question)
      equipped(Chat.find(chat.id)).run_tools

      expect(ran).to eq(["stock a\0", 'refund 8'])
      expect(result(chat)).to include('exit_code' => 0, 'stdout' => "refund 8\n0\n")
      expect(run_code_record.mcp_state).to be_nil
    end
  end

  context 'when a tool returns a NUL in a key' do
    let(:tools) do
      stock, refund = super()
      log = ran
      lookup = Class.new(stock) do
        define_method(:execute) { |sku:| [{ "a\0" => 1, 'a\u0000' => 2 }].tap { log << "stock #{sku}" } }
      end
      [lookup, refund]
    end

    let(:code) do
      <<~'RUBY'
        row = tools.stock(sku: 'a').first
        puts tools.refund(order: row["a\0"].to_s)
        puts row['a\u0000']
      RUBY
    end

    it 'distinguishes the key from its literal escape on replay' do
      chat = paused_chat
      expect(run_code_record[:mcp_state]).to program_as_text

      chat.approve(chat.pending_questions.sole)
      equipped(Chat.find(chat.id)).run_tools

      expect(ran).to eq(['stock a', 'refund 1'])
      expect(result(chat)).to include('exit_code' => 0, 'stdout' => "refund 1\n2\n")
    end
  end

  it 'reads a stored program nested deeper than JSON allows by default' do
    paused_chat
    record = run_code_record
    record[:mcp_state] = { 'program' => "{\"program\":#{'[' * 120}\"\\u0000\"#{']' * 120}}" }

    expect(record.mcp_state['program'].flatten).to eq(["\0"])
  end

  it 'keeps a program whose text only spells the escape as an object' do
    chat = paused_chat
    chat.decline(chat.pending_questions.sole, 'a\u0000')

    expect(run_code_record[:mcp_state]['program']).to be_a(Hash)
  end

  it 'tells a NUL from other text in any value the column stores as JSON' do
    paused_chat
    stored = lambda do |value|
      run_code_record.tap { |record| record.update!(mcp_state: { 'program' => [value] }) }.reload[:mcp_state]
    end

    expect(["a\0", "\\\0", Set["a\0"], { "a\0" => 1 }, "a\0".encode('UTF-16LE')].map(&stored)).to all(program_as_text)
    expect(['a\u0000', '\\\\u0000', Set['a'], 'a'.encode('UTF-16LE')].map(&stored))
      .to all(match('program' => a_kind_of(Array)))
  end

  it 'preserves a NUL in the note a person declines with' do
    chat = paused_chat
    chat.decline(chat.pending_questions.sole, { reason: :"b\\\x00" })
    expect(run_code_record[:mcp_state]).to program_as_text
    equipped(Chat.find(chat.id)).run_tools

    expect(ran).to eq(['stock a'])
    expect(result(chat)['stdout']).to include('"b\\\\\u0000"')
  end

  it 'preserves a NUL in the arguments a person approves' do
    chat = paused_chat
    expect(run_code_record[:mcp_state]['program']).to be_a(Hash)
    chat.approve(chat.pending_questions.sole, arguments: { 'order' => "b\0" })
    expect(run_code_record[:mcp_state]).to program_as_text
    equipped(Chat.find(chat.id)).run_tools

    expect(ran).to eq(['stock a', "refund b\0"])
    expect(result(chat)).to include('exit_code' => 0)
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
