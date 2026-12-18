# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  let(:runs) { [] }

  let(:lookup) do
    ran = runs
    Class.new(RubyLLM::Tool) do
      def self.name = 'Lookup'

      description 'Looks something up'
      define_method(:execute) do |query:|
        ran << query
        "No results for #{query}"
      end
    end
  end

  let(:chat) { Chat.create!(model: model_for(:openai)).tap { |chat| chat.add_message(role: :user, content: 'Go') } }

  def asking
    tool_call = RubyLLM::ToolCall.new(id: "call_#{SecureRandom.hex(4)}", name: 'lookup',
                                      arguments: { 'query' => 'ruby' })
    RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { tool_call.id => tool_call },
                         input_tokens: 1, output_tokens: 1)
  end

  def answer = RubyLLM::Message.new(role: :assistant, content: 'Done', input_tokens: 1, output_tokens: 1)

  def job(*replies, rounds: nil)
    Chat.find(chat.id).with_tools(lookup).with_tool_options(repeats: 2, rounds:).tap do |job|
      allow(job.to_llm.provider).to receive(:complete) { replies.shift }
    end
  end

  it 'counts the repeats saved by earlier jobs' do
    expect { job(asking, asking, rounds: 2).complete }.to raise_error(RubyLLM::ToolRoundLimitError)

    job(asking, answer).complete

    expect(runs.size).to eq(2)
    saved = Chat.find(chat.id).messages.order(:id).select { |message| message.role == 'tool' }.map(&:content)
    expect(saved.last).to start_with('{"error":"This call didn\'t run: lookup returned the same result')
  end
end
