# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::ActsAs do
  include_context 'with configured RubyLLM'

  let(:call_id) { "call_#{SecureRandom.hex(6)}" }
  let(:builds) { {} }

  let(:run_tests) do
    finished = builds
    Class.new(RubyLLM::Tool) do
      background
      define_method(:name) { 'run_tests' }
      define_method(:execute) { RubyLLM::Task.new(status_message: 'Build 12 started', data: { 'build_id' => 12 }) }
      define_method(:resume) { |task, **| finished.fetch(task.data['build_id'], task) }
    end
  end

  def reply(text)
    RubyLLM::Message.new(role: :assistant, content: text, finish_reason: :stop, input_tokens: 1, output_tokens: 1)
  end

  def load_chat(id = nil, *responses)
    chat = (id ? Chat.find(id) : Chat.create!(model: 'claude-haiku-5-5')).with_tools(run_tests)
    allow(chat.to_llm.provider).to receive(:background_tool_calls?).and_return(true)
    allow(chat.to_llm.provider).to receive(:complete).and_return(*responses) if responses.any?
    chat
  end

  def running_chat
    chat = load_chat(nil, reply('The tests are running.'))
    chat.add_message(
      RubyLLM::Message.new(role: :assistant, content: '',
                           tool_calls: { call_id => RubyLLM::ToolCall.new(id: call_id, name: 'run_tests',
                                                                          arguments: {}) })
    )
    chat.complete
    chat
  end

  def tool_call_record
    RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: call_id)
  end

  it 'saves the result that says the call runs, and keeps the call open for its final result' do
    chat = running_chat

    first = chat.messages_association.find_by(role: 'tool')
    expect(first).to be_background
    expect(first.finish_reason).to eq(:background)
    expect(first.content).to eq('Build 12 started')
    expect(tool_call_record.result_id).to be_nil
    expect(tool_call_record.background_result_id).to eq(first.id)
    expect(tool_call_record.mcp_state['task']).to include('status' => 'working', 'data' => { 'build_id' => 12 })
    expect(tool_call_record.claimed_until).to be_nil

    restored = load_chat(chat.id)
    expect(restored).to be_waiting
    expect(restored.pending_tasks.sole.data).to eq('build_id' => 12)
  end

  it 'links a background result added by hand to its call' do
    chat = load_chat
    chat.add_message(role: :assistant, content: '',
                     tool_calls: { call_id => RubyLLM::ToolCall.new(id: call_id, name: 'run_tests', arguments: {}) })
    first = chat.add_message(role: :tool, content: 'Started.', tool_call_id: call_id, finish_reason: :background)

    expect(tool_call_record).to have_attributes(background_result_id: first.id, result_id: nil)
    expect(first.reload.parent_tool_call.id).to eq(call_id)
  end

  it 'pauses a background call as any task until the background_result column exists' do
    allow(RubyLLM::ActiveRecord::ToolCall).to receive(:background_results?).and_return(false)
    chat = load_chat(nil, reply('Unused.'))
    chat.add_message(role: :assistant, content: '',
                     tool_calls: { call_id => RubyLLM::ToolCall.new(id: call_id, name: 'run_tests', arguments: {}) })
    chat.complete

    restored = load_chat(chat.id)
    expect(restored).to be_waiting
    expect(restored.messages_association.where(role: 'tool')).to be_empty
    expect(restored.messages_association.first.parent_tool_call).to be_nil
  end

  it 'pauses a background call as any task when messages have no finish_reason column' do
    allow(Message).to receive(:column_names).and_return(Message.column_names - ['finish_reason'])
    chat = load_chat(nil, reply('Unused.'))
    chat.add_message(role: :assistant, content: '',
                     tool_calls: { call_id => RubyLLM::ToolCall.new(id: call_id, name: 'run_tests', arguments: {}) })
    chat.complete

    restored = load_chat(chat.id)
    expect(restored).to be_waiting
    expect(restored.messages_association.where(role: 'tool')).to be_empty
  end

  it 'saves a background result added by hand without linking it until the background_result column exists' do
    chat = load_chat
    chat.add_message(role: :assistant, content: '',
                     tool_calls: { call_id => RubyLLM::ToolCall.new(id: call_id, name: 'run_tests', arguments: {}) })
    allow(RubyLLM::ActiveRecord::ToolCall).to receive(:background_results?).and_return(false)

    first = chat.add_message(role: :tool, content: 'Started.', tool_call_id: call_id, finish_reason: :background)

    expect(first).to be_persisted
    expect(tool_call_record).to have_attributes(background_result_id: nil, result_id: nil)
    expect(chat.messages.last).to be_background
  end

  it 'unlinks a call from its background result when the result is destroyed' do
    chat = running_chat
    first = chat.messages_association.find_by(role: 'tool')

    first.destroy!

    expect(tool_call_record).to have_attributes(background_result_id: nil, background_result_type: nil)
  end

  it 'destroys a message without reading background results until the column exists' do
    chat = running_chat
    allow(RubyLLM::ActiveRecord::ToolCall).to receive(:background_results?).and_return(false)
    allow(RubyLLM::ActiveRecord::ToolCall).to receive(:where).and_call_original

    chat.messages_association.find_by(role: 'tool').destroy!

    expect(RubyLLM::ActiveRecord::ToolCall).not_to have_received(:where).with(background_result: anything)
  end

  it 'loads the messages of a model without attachments' do
    chat = running_chat
    restored = Chat.find(chat.id)
    allow(restored).to receive(:attachment_association?).and_return(false)

    expect(restored.to_llm.messages.map(&:role)).to eq(%i[assistant tool assistant])
  end

  it 'delivers the final result from another process' do
    chat = running_chat
    builds[12] = 'all green'

    resumed = load_chat(chat.id, reply('The tests passed.'))
    expect(resumed.complete.content).to eq('The tests passed.')

    results = resumed.messages_association.where(role: 'tool').order(:id)
    expect(results.map { |message| [message.content, message.background?] })
      .to eq([['Build 12 started', true], ['all green', false]])
    expect(tool_call_record).to have_attributes(result_id: results.last.id, background_result_id: results.first.id)
    expect(tool_call_record.mcp_state).to be_nil
    expect(load_chat(chat.id)).not_to be_waiting
  end
end
