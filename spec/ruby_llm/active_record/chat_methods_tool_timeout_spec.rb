# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  let(:lookup) do
    Class.new(RubyLLM::Tool) do
      def self.name = 'Lookup'

      description 'Looks something up'
      timeout 0.1
      define_method(:execute) { sleep 5 }
    end
  end

  let(:chat) { Chat.create!(model: model_for(:openai)).tap { |chat| chat.add_message(role: :user, content: 'Go') } }

  def asking
    tool_call = RubyLLM::ToolCall.new(id: "call_#{SecureRandom.hex(4)}", name: 'lookup', arguments: {})
    RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { tool_call.id => tool_call },
                         input_tokens: 1, output_tokens: 1)
  end

  def answer = RubyLLM::Message.new(role: :assistant, content: 'Done', input_tokens: 1, output_tokens: 1)

  it 'saves the timeout as the result and goes on with the turn' do
    job = Chat.find(chat.id).with_tools(lookup)
    replies = [asking, answer]
    allow(job.to_llm.provider).to receive(:complete) { replies.shift }

    expect(job.complete.content).to eq('Done')

    saved = Chat.find(chat.id)
    expect(saved.messages.order(:id).map(&:role)).to eq(%w[user assistant tool assistant])
    expect(saved.messages.find_by(role: 'tool').content).to include('ran past its 0.1-second timeout')
    expect(saved.claim_token).to be_nil
  end
end
