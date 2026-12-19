# frozen_string_literal: true

require 'rails_helper'
require 'etc'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  let(:command) { [RbConfig.ruby, File.expand_path('../../fixtures/acp/agent.rb', __dir__)] }

  around do |example|
    providers = %w[antigravity claude_code codex copilot]
    last_chat = Chat.maximum(:id).to_i
    last_model = RubyLLM::ActiveRecord::Model.maximum(:id).to_i
    example.run
  ensure
    Chat.where(id: (last_chat + 1)..).destroy_all
    RubyLLM::ActiveRecord::Model.where(id: (last_model + 1).., provider: providers).delete_all
  end

  def profile(agent)
    RubyLLM.context { |config| config.public_send("#{agent}_home=", Etc.getpwuid.dir) }
  end

  it 'resumes a token-backed Copilot chat with an authorization supplied by the next job' do
    context = RubyLLM.context { |config| config.copilot_token = 'first-grant' }
    chat = Chat.create!(provider: :copilot, model: 'plan-model', context: context)
    allow(chat.to_llm.provider).to receive(:run_step).and_return({ 'text' => 'First answer' })
    chat.ask('One')
    expect(chat.attributes.to_json).not_to include('first-grant')

    fresh = RubyLLM.context { |config| config.copilot_token = 'new-grant' }
    saved = Chat.find(chat.id).with_context(fresh)
    expect(saved.to_llm.provider.config.copilot_token).to eq('new-grant')
    allow(saved.to_llm.provider).to receive(:run_step) do |payload|
      expect(JSON.parse(payload[:transcript]).pluck('content')).to eq(['One', 'First answer', 'Two'])
      { 'text' => 'Second answer' }
    end
    saved.ask('Two')
    expect(saved.reload.messages.order(:id).last.content).to eq('Second answer')
  end

  %i[antigravity claude_code codex copilot].each do |agent|
    it "restores #{agent} and its transcript in a new job, without persisting runtime credentials" do
      model_id = model_for({ antigravity: :gemini, claude_code: :anthropic }.fetch(agent, :openai))
      chat = Chat.create!(provider: agent, model: model_id, context: profile(agent))
      allow(chat.to_llm.provider).to receive(:acp_command).and_return(command)
      chat.ask('One')
      saved = Chat.find(chat.id)
      expect(saved.provider.to_s).to eq(agent.to_s)
      expect(saved.model_id).to eq(model_id)
      expect(saved.attributes.to_json).not_to include(Etc.getpwuid.dir)
      saved.with_context(profile(agent))
      allow(saved.to_llm.provider).to receive(:acp_command).and_return(command)
      chunks = []
      saved.ask('Two') { |chunk| chunks << chunk.content }
      expect(chunks.join).to eq("#{model_id} 3 Two")
      expect(saved.reload.messages.order(:id).pluck(:content)).to eq(['One', "#{model_id} 1 One", 'Two',
                                                                      "#{model_id} 3 Two"])
    end
  end

  it 'resumes a protected tool call in another Rails job with the agent default model' do
    calls = []
    tool = Class.new(RubyLLM::Tool) do
      def self.name = 'CityLookup'

      description 'Look up a city'
      parameter :city, description: 'City name'
      requires_approval
      define_method(:execute) do |city:|
        calls << city
        "Found #{city}"
      end
    end
    chat = Chat.create!(provider: :codex, model: 'default', context: profile(:codex))
    allow(chat.to_llm.provider).to receive(:acp_command).and_return(command)
    chat.with_tools(tool).ask('lookup')
    expect(calls).to be_empty

    saved = Chat.find(chat.id).with_context(profile(:codex))
    allow(saved.to_llm.provider).to receive(:acp_command).and_return(command)
    saved.with_tools(tool).approve(saved.pending_questions.sole).complete
    expect(calls).to eq(['Paris'])
    expect(saved.reload.messages.order(:id).last.content).to include('Found Paris')
  end

  it 'still requires a registered model for providers with a fixed catalog' do
    expect { Chat.create!(provider: :openai, model: 'missing-model') }.to raise_error(RubyLLM::ModelNotFoundError)
    expect { Chat.create!(provider: :unknown, model: 'missing-model') }.to raise_error(RubyLLM::ModelNotFoundError)
  end
end
