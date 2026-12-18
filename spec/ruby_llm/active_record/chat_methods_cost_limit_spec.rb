# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  let(:lookup) do
    Class.new(RubyLLM::Tool) do
      def self.name = 'Lookup'

      description 'Looks something up'
      define_method(:execute) { 'found' }
    end
  end

  let(:chat) { Chat.create!(model: model_for(:openai)).tap { |chat| chat.add_message(role: :user, content: 'Go') } }

  def spent(total)
    tokens = RubyLLM::Tokens.new(input: 1, output: 1)
    { input_tokens: 1, output_tokens: 1, cost: RubyLLM::Cost.from_h({ total: }, tokens:) }
  end

  def answer = RubyLLM::Message.new(role: :assistant, content: 'Done', **spent(0.1))

  def asking
    tool_call = RubyLLM::ToolCall.new(id: "call_#{SecureRandom.hex(4)}", name: 'lookup', arguments: {})
    RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { tool_call.id => tool_call }, **spent(0.1))
  end

  def job_for(chat, cost:, &reply)
    Chat.find(chat.id).with_tools(lookup).with_tool_options(cost:).tap do |job|
      allow(job.to_llm.provider).to receive(:complete) { reply.call }
    end
  end

  def stopped_job(cost: 0.15)
    job_for(chat, cost:) { asking }.tap do |job|
      expect { job.complete }.to raise_error(RubyLLM::CostLimitError)
    end
  end

  def tool_calls
    RubyLLM::ActiveRecord::ToolCall.where(message_type: 'Message', message_id: Chat.find(chat.id).messages.select(:id))
  end

  it 'saves every result of the rounds it ran' do
    stopped_job

    expect(Chat.find(chat.id).messages.order(:id).map(&:role)).to eq(%w[user assistant tool assistant tool])
    expect(tool_calls.map(&:result)).to all(be_present)
  end

  it 'leaves no claim held and does not count as interrupted' do
    stopped_job

    expect(Chat.find(chat.id)).to have_attributes(claim_token: nil, claimed_until: nil)
    expect(Chat.find(chat.id)).not_to be_running
    expect(Chat.interrupted.where(id: chat.id)).to be_empty
  end

  it 'counts only this run, not what the chat spent before' do
    stopped_job
    replies = [asking, answer]
    job = job_for(chat, cost: 0.15) { replies.shift }

    expect(job.complete.content).to eq('Done')
    expect(Chat.find(chat.id).messages.order(:id).last.content).to eq('Done')
  end

  it 'keeps counting when a steering message arrives as the run releases the chat' do
    replies = [answer, answer]
    job = job_for(chat, cost: 0.1) { replies.shift || raise('The limit did not hold') }
    queued = false
    allow(job.to_llm).to receive(:complete).and_wrap_original do |original, *args, &block|
      original.call(*args, &block).tap do
        next if queued

        queued = true
        Chat.find(chat.id).queue('Steer')
      end
    end

    expect { job.complete }.to raise_error(RubyLLM::CostLimitError)
    expect(Chat.find(chat.id).messages.order(:id).map(&:role)).to eq(%w[user assistant])
    expect(Chat.find(chat.id).queued_messages.map(&:content)).to eq(['Steer'])
  end

  it 'takes the limit from the agent in a job that finds the chat' do
    tool = lookup
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      tools tool
      tool_options cost: 0.15
    end
    job = agent_class.find(chat.id)
    allow(job.to_llm.provider).to receive(:complete) { asking }

    expect { job.complete }.to raise_error(RubyLLM::CostLimitError)
    expect(Chat.find(chat.id).messages.order(:id).last.role).to eq('tool')
    expect(Chat.find(chat.id).claim_token).to be_nil
  end
end
