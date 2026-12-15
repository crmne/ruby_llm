# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::ActsAs do
  include_context 'with configured RubyLLM'

  let(:call_id) { "call_#{SecureRandom.hex(6)}" }
  let(:approved) { [] }

  let(:sub_agent_tool) do
    decided = approved
    Class.new(RubyLLM::Tool) do
      define_method(:name) { 'sub_agent' }
      define_method(:execute) { |job:| RubyLLM::Task.new(status: :input_required, data: { 'job' => job }) }
      define_method(:resume) { |task, **| decided.any? ? "Ran #{task.data['job']}" : task }
    end
  end

  def paused_chat
    chat = Chat.create!(model: model_for(:openai, :temperature)).with_tools(sub_agent_tool)
    chat.add_message(
      RubyLLM::Message.new(role: :assistant, content: '',
                           tool_calls: { call_id => RubyLLM::ToolCall.new(id: call_id, name: 'sub_agent',
                                                                          arguments: { 'job' => 'deploy' }) })
    )
    chat.complete
    chat
  end

  def tool_call_record
    RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: call_id)
  end

  it 'persists the task a tool call returned' do
    chat = paused_chat

    expect(chat.waiting? && chat.pending_tasks.any?).to be(true)
    expect(tool_call_record.mcp_state)
      .to eq('task' => { 'status' => 'input_required', 'data' => { 'job' => 'deploy' } })
    expect(tool_call_record).to be_paused
    expect(Chat.find(chat.id).with_tools(sub_agent_tool).pending_tasks.first)
      .to have_attributes(status: :input_required, data: { 'job' => 'deploy' })
  end

  it 'releases the claim of a call that waits on a task' do
    chat = paused_chat

    expect(tool_call_record.claimed_until).to be_nil
    expect(chat).not_to be_running
  end

  it 'resumes the call from another process' do
    chat = paused_chat
    approved << true

    resumed = Chat.find(chat.id).with_tools(sub_agent_tool)
    allow(resumed.to_llm.provider).to receive(:complete).and_return(
      RubyLLM::Message.new(role: :assistant, content: 'Done', input_tokens: 1, output_tokens: 1)
    )
    resumed.complete

    expect(resumed.messages_association.find_by(role: 'tool').content).to eq('Ran deploy')
    expect(tool_call_record.mcp_state).to be_nil
    expect(resumed.waiting? && resumed.pending_tasks.any?).to be(false)
  end

  it 'resumes the original task after another chat instance answers its question' do
    tool = Class.new(sub_agent_tool) do
      def resume(task, **) = "#{task.data.fetch('job')} to #{ask('Where?')}"
    end
    chat = Chat.find(paused_chat.id).with_tools(tool)
    chat.complete

    restored = Chat.find(chat.id).with_tools(tool)
    expect(restored.pending_tasks).to be_empty
    restored.pending_questions.sole.answer('staging')
    resumed = Chat.find(chat.id).with_tools(tool)
    expect(resumed.pending_tasks.sole.data).to eq('job' => 'deploy')
    resumed.run_tools
    expect(resumed.messages_association.find_by(role: 'tool').content).to eq('deploy to staging')
    expect(tool_call_record.mcp_state).to be_nil
  end

  context 'when its tool cannot build the task' do
    let(:unbuildable_tool) do
      Class.new(sub_agent_tool) do
        define_method(:task) { |*, **| raise KeyError, 'no run' }
      end
    end

    it 'closes the call of a chat cancelled in another process' do
      chat = Chat.find(paused_chat.id).with_tools(unbuildable_tool)
      allow(RubyLLM.logger).to receive(:warn)
      Chat.find(chat.id).cancel

      expect { chat.complete }.to raise_error(RubyLLM::CancelledError)
      expect(chat).not_to be_waiting
      expect(tool_call_record.mcp_state).to be_nil
      expect(chat.messages_association.find_by(role: 'tool')).to be_cancelled
      expect { chat.ask_later('Next') }.not_to raise_error
    end

    it 'raises the error of a run that lost its claim' do
      chat = Chat.find(paused_chat.id)
      tool = Class.new(sub_agent_tool) do
        define_method(:task) do |*, **|
          Chat.where(id: chat.id).update_all(claim_token: 'another run')
          chat.send(:renew_run_claim_lease, Time.current)
          raise KeyError, 'no run'
        end
      end
      chat.with_tools(tool)

      expect { chat.complete }.to raise_error(KeyError, 'no run')
    end

    it 'raises the error on a chat nobody cancelled' do
      chat = Chat.find(paused_chat.id).with_tools(unbuildable_tool)

      expect { chat.complete }.to raise_error(KeyError, 'no run')
      expect(chat).to be_waiting
    end
  end
end
