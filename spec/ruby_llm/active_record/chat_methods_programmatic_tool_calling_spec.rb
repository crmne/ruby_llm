# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  let(:requests) { [] }

  let(:refund) do
    Class.new(RubyLLM::Tool) do
      def self.name = 'Refund'

      description 'Refund an order'
      parameter :order, description: 'The order ID'
      provider_options allowed_callers: ['code_execution_20260120']
      requires_approval

      def execute(order:) = "refunded #{order}"
    end
  end

  def reply(content, stop_reason)
    { id: 'msg_1', type: 'message', role: 'assistant', model: model_for(:anthropic), content:,
      container: { id: 'container_xyz789', expires_at: '2026-01-20T14:30:00Z' }, stop_reason:,
      usage: { input_tokens: 10, output_tokens: 5 } }
  end

  it 'continues paused code in its container after the approval is given in another process' do
    replies = [
      reply([{ type: 'server_tool_use', id: 'srvtoolu_abc123', name: 'code_execution',
               input: { code: "print(await refund({'order': 'A1'}))" } },
             { type: 'tool_use', id: 'toolu_def456', name: 'refund', input: { order: 'A1' },
               caller: { type: 'code_execution_20260120', tool_id: 'srvtoolu_abc123' } }], 'tool_use'),
      reply([{ type: 'text', text: 'Refunded A1.' }], 'end_turn')
    ]
    stub_request(:post, 'https://api.anthropic.com/v1/messages').to_return do |request|
      requests << JSON.parse(request.body)
      { body: JSON.generate(replies.shift), headers: { 'Content-Type' => 'application/json' } }
    end
    chat = Chat.create!(model: model_for(:anthropic), provider: :anthropic)
    chat.with_provider_tools(:code_execution).with_tools(refund).ask('Refund order A1')

    later = Chat.find(chat.id).with_provider_tools(:code_execution).with_tools(refund)
    later.approve(later.pending_questions.first)
    later.complete

    expect(requests.last['container']).to eq('container_xyz789')
    expect(requests.last['messages'][-2]['content'].last['caller'])
      .to eq('type' => 'code_execution_20260120', 'tool_id' => 'srvtoolu_abc123')
    expect(requests.last['messages'].last['content'].map { |block| block['type'] }).to eq(%w[tool_result])
  end
end
