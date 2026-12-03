# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  let(:provider_call_id) { "approval_#{SecureRandom.hex(6)}" }
  let(:raw_approval) do
    { 'type' => 'mcp_approval_request', 'id' => provider_call_id, 'name' => 'search',
      'arguments' => '{"query":"Ruby"}', 'server_label' => 'docs' }
  end
  let(:agent) do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      provider_tools mcp: { name: 'docs', url: 'https://example.test/mcp', require_approval: 'always' }
    end
    agent_class.model model_for(:openai), provider: :openai, protocol: :responses
    agent_class
  end

  def parked_chat
    chat = agent.create!
    protocol = RubyLLM::Protocols::Responses.allocate
    body = { 'status' => 'completed', 'output' => [raw_approval] }
    message = protocol.send(:parse_completion_body, body, raw: instance_double(Faraday::Response, body:))
    chat.add_message(message)
    chat
  end

  [true, false].each do |approved|
    it "preserves a remote #{approved ? 'approval' : 'denial'} through Agent.find and Rails result serialization" do
      chat = parked_chat
      restored = agent.find(chat.id)
      call = restored.pending_questions.first.tool_call
      expect(call).to have_attributes(remote?: true, arguments: { 'query' => 'Ruby' })
      expect(restored.waiting? && restored.pending_questions.any?(&:approval?)).to be(true)
      approved ? restored.approve(call) : restored.decline(call, 'Not on this account')

      resumed = agent.find(chat.id)
      resumed.run_tools.run_tools
      result = resumed.messages_association.find_by!(role: 'tool')
      expect(result.to_llm.raw_content).to eq([
                                                { 'type' => 'mcp_approval_response',
                                                  'approval_request_id' => provider_call_id,
                                                  'approve' => approved,
                                                  'reason' => ('Not on this account' unless approved) }.compact
                                              ])
      expect(result.to_llm.tool_call_id).to eq(call.id)
      expect(result.to_llm.provider_call_id).to eq(provider_call_id)
      expect(resumed.messages_association.where(role: 'tool').count).to eq(1)
      expect(agent.find(chat.id).render[:input]).to include(raw_approval, *result.to_llm.raw_content)
    end
  end

  it 'sends a Hash a remote call was declined with as its reason, in JSON' do
    chat = parked_chat
    agent.find(chat.id).decline(chat.pending_questions.first, reason: 'Not on this account')

    resumed = agent.find(chat.id)
    resumed.run_tools
    result = resumed.messages_association.find_by!(role: 'tool').to_llm

    expect(result.raw_content.sole['reason']).to eq('{"reason":"Not on this account"}')
    expect(result.content).to eq('{"reason":"Not on this account"}')
  end

  it 'sends one approval response when two workers resume the chat' do
    chat = parked_chat
    first_worker = agent.find(chat.id)
    second_worker = agent.find(chat.id)
    chat.approve(chat.pending_questions.first)

    first_worker.run_tools
    second_worker.run_tools

    expect(chat.messages_association.where(role: 'tool').count).to eq(1)
  end

  def approve_from_another_worker(tool_call)
    stub_const('OtherWorkerToolCall', Class.new(ActiveRecord::Base) { self.table_name = 'ruby_llm_tool_calls' })
    Thread.new do
      OtherWorkerToolCall.establish_connection(RubyLLM::ActiveRecord::ToolCall.connection_db_config)
      OtherWorkerToolCall.where(id: tool_call.id).update_all(approval: 'approved')
    ensure
      OtherWorkerToolCall.remove_connection
    end.join
  end

  it 'reads a decision written by another worker while the query cache is enabled' do
    chat = parked_chat
    pending = RubyLLM::ActiveRecord::ToolCall.find_by!(tool_call_id: chat.pending_questions.first.id)
    RubyLLM::ActiveRecord::ToolCall.cache do
      expect(chat.waiting? && chat.pending_questions.any?(&:approval?)).to be(true)
      approve_from_another_worker(pending)

      expect(chat.waiting? && chat.pending_questions.any?(&:approval?)).to be(false)
      expect(chat.pending_questions).to be_empty
    end
  end
end
