# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::Agent do
  include_context 'with configured RubyLLM'

  it 'uses block-configured credentials when creating and finding a chat' do
    RubyLLM.config.openai_api_key = nil
    agent = Class.new(described_class) do
      chat_class Chat
      model model_for(:openai, :temperature), provider: :openai
    end
    agent.context do |config|
      config.openai_api_key = 'agent-key'
      config.openai_api_base = 'https://example.com/v1'
    end

    chat = agent.create!

    expect(chat.to_llm.provider.config.openai_api_key).to eq('agent-key')
    expect(agent.find(chat.id).to_llm.provider.config.openai_api_base).to eq('https://example.com/v1')
    expect(RubyLLM.config.openai_api_key).to be_nil
  end

  it 'resolves the default model from the agent context when creating a chat' do
    RubyLLM.config.default_model = model_for(:openai)
    agent = Class.new(described_class) do
      chat_class Chat
    end
    agent.context do |config|
      config.default_model = model_for(:anthropic)
      config.anthropic_api_key = 'agent-anthropic-key'
    end

    created = agent.create!
    created_without_bang = agent.create

    expect(created.model_id).to eq(model_for(:anthropic))
    expect(created.provider).to eq('anthropic')
    expect(created_without_bang.model_id).to eq(model_for(:anthropic))
  end

  it 'resolves a context-configured Azure deployment when creating a chat' do
    agent = Class.new(described_class) do
      chat_class Chat
      model 'agent-custom-deploy', provider: :azure
    end
    agent.context do |config|
      config.azure_api_key = 'agent-azure-key'
      config.azure_api_base = 'https://example.openai.azure.com'
      config.azure_deployments = { 'agent-custom-deploy' => model_for(:openai) }
    end

    created = agent.create!

    expect(created.model_id).to eq('agent-custom-deploy')
    expect(created.provider).to eq('azure')
  end

  it 'resolves the model with the agent context over a caller context, as Agent.chat does' do
    agent = Class.new(described_class) do
      chat_class Chat
    end
    agent.context do |config|
      config.default_model = model_for(:anthropic)
      config.anthropic_api_key = 'agent-anthropic-key'
    end
    caller_context = RubyLLM.context do |config|
      config.default_model = model_for(:openai)
      config.openai_api_key = 'caller-openai-key'
    end

    created = agent.create!(context: caller_context)
    plain = agent.chat(context: caller_context)

    expect(created.model_id).to eq(plain.model.id)
    expect(created.model_id).to eq(model_for(:anthropic))
    expect(created.context).to equal(plain.context)
  end

  it 'keeps a caller context on create! when the agent declares none' do
    RubyLLM.config.default_model = model_for(:openai)
    agent = Class.new(described_class) do
      chat_class Chat
    end
    caller_context = RubyLLM.context do |config|
      config.default_model = model_for(:anthropic)
      config.anthropic_api_key = 'caller-anthropic-key'
    end

    created = agent.create!(context: caller_context)

    expect(created.context).to equal(caller_context)
    expect(created.model_id).to eq(model_for(:anthropic))
  end

  it 'evaluates a deferred context once before resolving the model on create!' do
    RubyLLM.config.default_model = model_for(:openai)
    evaluations = 0
    anthropic_model = model_for(:anthropic)
    agent = Class.new(described_class) do
      chat_class Chat
      inputs :api_key
      send(:context) do
        evaluations += 1
        RubyLLM.context do |config|
          config.default_model = anthropic_model
          config.anthropic_api_key = api_key
        end
      end
    end

    created = agent.create!(api_key: 'tenant-anthropic-key')
    created.save!

    expect(evaluations).to eq(1)
    expect(created.model_id).to eq(anthropic_model)
    expect(created.context.config.anthropic_api_key).to eq('tenant-anthropic-key')
  end

  it 'evaluates a deferred context after the record initializes on create!' do
    stub_const('TenantChat', Class.new(Chat) do
      attr_accessor :tenant_key

      after_initialize { self.tenant_key ||= 'tenant-anthropic-key' }
    end)
    anthropic_model = model_for(:anthropic)
    agent = Class.new(described_class) do
      chat_class TenantChat
      send(:context) do
        key = chat.tenant_key
        RubyLLM.context do |config|
          config.default_model = anthropic_model
          config.anthropic_api_key = key
        end
      end
    end

    created = agent.create!

    expect(created.model_id).to eq(anthropic_model)
    expect(created.context.config.anthropic_api_key).to eq('tenant-anthropic-key')
  end

  it 'keeps the outcome of an invalid record without evaluating a deferred context' do
    stub_const('RefusedChat', Class.new(Chat) { validate { errors.add(:base, 'Refused') } })
    evaluations = 0
    agent = Class.new(described_class) do
      chat_class RefusedChat
      send(:context) do
        evaluations += 1
        RubyLLM.context
      end
    end

    expect(agent.create.errors[:base]).to eq(['Refused'])
    expect { agent.create! }.to raise_error(ActiveRecord::RecordInvalid)
    expect(evaluations).to eq(0)
  end

  it 'evaluates a deferred context before the created record is saved' do
    saved_states = []
    agent = Class.new(described_class) do
      chat_class Chat
      send(:context) do
        saved_states << chat.new_record?
        nil
      end
    end

    agent.create!

    expect(saved_states).to eq([true])
  end

  it 'does not apply the agent context when a refused record is saved later' do
    stub_const('GatedChat', Class.new(Chat) do
      attr_accessor :allowed

      validate { errors.add(:base, 'Refused') unless allowed }
    end)
    evaluations = 0
    agent = Class.new(described_class) do
      chat_class GatedChat
      model model_for(:openai)
      send(:context) do
        evaluations += 1
        RubyLLM.context
      end
    end

    refused = agent.create
    invalid = begin
      agent.create!
    rescue ActiveRecord::RecordInvalid => e
      e.record
    end
    [refused, invalid].each do |chat|
      chat.allowed = true
      chat.save!
    end

    expect(evaluations).to eq(0)
    expect([refused.context, invalid.context]).to eq([nil, nil])
  end

  it 'evaluates a deferred context that saves the chat once' do
    evaluations = 0
    agent = Class.new(described_class) do
      chat_class Chat
      model model_for(:openai)
      send(:context) do
        evaluations += 1
        raise 'evaluated again' if evaluations > 2

        chat.save!
        RubyLLM.context
      end
    end

    created = nil
    expect { created = [agent.create, agent.create!] }.to change(Chat, :count).by(2)
    expect(evaluations).to eq(2)
    expect(created).to all(be_persisted)
    expect(created.map(&:context)).to all(be_a(RubyLLM::Context))
  end

  it 'keeps the model of a chat its deferred context saves' do
    RubyLLM.config.default_model = model_for(:openai)
    anthropic_model = model_for(:anthropic)
    gemini_model = model_for(:gemini)
    agent = Class.new(described_class) do
      chat_class Chat
      inputs :chosen_model
      send(:context) do
        chosen_model ? chat.with_model(chosen_model) : chat.save!
        RubyLLM.context do |config|
          config.default_model = anthropic_model
          config.anthropic_api_key = 'agent-anthropic-key'
        end
      end
    end

    expect(agent.create!(chosen_model: nil).model_id).to eq(model_for(:openai))
    expect(agent.create!(chosen_model: gemini_model).model_id).to eq(gemini_model)
  end

  it 'returns nil when the chat class creates no record' do
    stub_const('DiscardedChat', Class.new(Chat) { def self.create(**) = nil })
    agent = Class.new(described_class) do
      chat_class DiscardedChat
      model model_for(:openai)
    end

    expect(agent.create).to be_nil
  end

  it 'validates a chat it creates once' do
    validations = 0
    stub_const('CountedChat', Class.new(Chat) { before_validation { validations += 1 } })
    agent = Class.new(described_class) do
      chat_class CountedChat
      model model_for(:openai)
    end

    agent.create
    agent.create!

    expect(validations).to eq(2)
  end

  it 'does not leave the agent context on a chat a before_save callback refuses' do
    stub_const('HaltedChat', Class.new(Chat) { before_save { throw :abort } })
    agent_context = RubyLLM.context
    agent = Class.new(described_class) do
      chat_class HaltedChat
      model model_for(:openai)
      send(:context) { agent_context }
    end

    refused = agent.create
    raised = begin
      agent.create!
    rescue ActiveRecord::RecordNotSaved => e
      e.record
    end

    expect([refused.context, raised.context]).to eq([nil, nil])
  end

  it 'resolves a refused chat with its own context when the caller saves it later' do
    stub_gated_save_chat
    agent = Class.new(described_class) do
      chat_class GatedSaveChat
    end
    agent.context do |config|
      config.default_model = model_for(:anthropic)
      config.anthropic_api_key = 'agent-anthropic-key'
    end
    caller_context = RubyLLM.context do |config|
      config.default_model = model_for(:openai)
      config.openai_api_key = 'caller-openai-key'
    end

    refused = agent.create(context: caller_context)
    expect(refused.to_llm.model.id).to eq(model_for(:openai))
    refused.allowed = true
    refused.save!

    expect(refused.context).to equal(caller_context)
    expect(refused.reload.model_id).to eq(model_for(:openai))
  end

  it 'rebuilds a refused chat a callback loaded with the caller model, without the agent credentials' do
    stub_const('LoadedGatedChat', Class.new(Chat) do
      before_save do
        to_llm
        throw :abort
      end
    end)
    agent = Class.new(described_class) do
      chat_class LoadedGatedChat
    end
    agent.context do |config|
      config.default_model = model_for(:anthropic)
      config.anthropic_api_key = 'agent-anthropic-key'
    end
    caller_context = RubyLLM.context do |config|
      config.default_model = model_for(:openai)
      config.openai_api_key = 'caller-openai-key'
      config.anthropic_api_key = nil
    end

    refused = agent.create(context: caller_context)

    expect(refused.to_llm.model.id).to eq(model_for(:openai))
  end

  it 'keeps the model and provider a refused chat was created with when the caller saves it later' do
    stub_gated_save_chat
    agent = Class.new(described_class) do
      chat_class GatedSaveChat
      model model_for(:anthropic), provider: :vertexai
    end
    agent.context { |config| config.default_model = model_for(:openai) }

    refused = agent.create
    refused.allowed = true
    refused.save!
    refused.reload

    expect([refused.model_id, refused.provider]).to eq([model_for(:anthropic), 'vertexai'])
  end

  it 'returns a chat a before_save callback refuses without configuring it' do
    stub_const('HaltedChat', Class.new(Chat) { before_save { throw :abort } })
    agent = Class.new(described_class) do
      chat_class HaltedChat
      model model_for(:openai)
      instructions 'Be brief'
    end

    chat = agent.create

    expect(chat).not_to be_persisted
    expect(chat.messages).to be_empty
    expect { agent.create! }.to raise_error(ActiveRecord::RecordNotSaved)
  end

  it 'sets the owner of a found record after its context and protocol, before its instructions' do
    RubyLLM.config.openai_api_key = nil
    agent = Class.new(described_class) do
      chat_class Chat
      model model_for(:openai, :temperature), provider: :openai, protocol: :responses
      owner { chat.id }
      instructions { "Owner #{chat.to_llm.owner}" }
    end
    agent.context do |config|
      config.openai_api_key = 'agent-key'
      config.openai_api_base = 'https://example.com/v1'
    end
    id = agent.create!.id
    built = []
    allow(Chat).to receive(:find).and_wrap_original do |find, *args|
      find.call(*args).tap do |record|
        allow(record).to receive(:build_llm_chat).and_wrap_original do |build|
          build.call.tap { built << [record.context&.config&.openai_api_base, record.protocol] }
        end
      end
    end

    record = agent.find(id)

    expect(built).to eq([['https://example.com/v1', :responses]])
    expect(record.to_llm.owner).to eq(id)
    expect(agent.new(chat: record).owner).to eq(id)
    expect(record.to_llm.messages.first.content).to eq("Owner #{id}")
  end

  it 'applies callback macros to a found record, running them on an agent with its inputs' do
    events = []
    agent = Class.new(described_class) do
      chat_class Chat
      model model_for(:openai, :temperature)
      inputs :account
      after_message(:note, if: -> { account == 'acme' })

      define_method(:note) { |message| events << [account, chat.class, message.content] }
    end
    record = agent.find(agent.create!.id, account: 'acme')
    allow(record.to_llm.provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'Hello', input_tokens: 1, output_tokens: 1))

    record.ask('Hi')

    expect(events).to eq([['acme', Chat, 'Hello']])
    expect(record.messages_association.reload.map(&:content)).to eq(%w[Hi Hello])
  end

  describe 'rescue_from on records' do
    let(:agent) do
      Class.new(described_class) do
        chat_class Chat
        model model_for(:openai, :temperature)
        inputs :account
        rescue_from(RubyLLM::RateLimitError) { |error| [self.class, chat, account, error.class] }
      end
    end

    def rate_limited(record)
      allow(record.to_llm.instance_variable_get(:@provider))
        .to receive(:complete).and_raise(RubyLLM::RateLimitError.new('slow down'))
      record
    end

    it 'runs handlers on a record from ::find, the way a generated job calls it' do
      record = agent.find(agent.create!.id, account: 'acme')
      rate_limited(record)
      record.add_message(role: :user, content: 'hi')

      expect(record.complete).to eq([agent, record, 'acme', RubyLLM::RateLimitError])
    end

    it 'runs handlers on a record from ::create' do
      record = rate_limited(agent.create(account: 'acme'))

      expect(record.ask('hi')).to eq([agent, record, 'acme', RubyLLM::RateLimitError])
    end

    it 'runs handlers on a record from ::create!' do
      record = rate_limited(agent.create!(account: 'acme'))

      expect(record.ask('hi')).to eq([agent, record, 'acme', RubyLLM::RateLimitError])
    end

    it 'leaves a record found through the model alone' do
      record = rate_limited(Chat.find(agent.create!.id))

      expect { record.ask('hi') }.to raise_error(RubyLLM::RateLimitError)
    end
  end

  def stub_gated_save_chat
    stub_const('GatedSaveChat', Class.new(Chat) do
      attr_accessor :allowed

      before_save { throw :abort unless allowed }
    end)
  end

  def write_prompt(agent_name, content)
    prompt_dir = Rails.root.join('app/prompts', agent_name)
    FileUtils.mkdir_p(prompt_dir)
    File.write(prompt_dir.join('instructions.txt.erb'), content)
    prompt_dir
  end

  it 'returns an invalid record from .create with its errors' do
    stub_const('RefusedChat', Class.new(Chat) { validate { errors.add(:base, 'Refused') } })
    agent = Class.new(described_class) do
      chat_class RefusedChat
      model model_for(:openai)
      instructions 'Be brief'
    end

    chat = agent.create

    expect(chat).not_to be_persisted
    expect(chat.errors[:base]).to eq(['Refused'])
  end

  it 'creates a Rails chat via .create! and renders prompt shorthand instructions' do
    prompt_dir = write_prompt(
      'spec_support_agent',
      'System for <%= display_name %> on chat <%= chat.id %>'
    )

    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      inputs :display_name
      instructions display_name: -> { display_name }
    end

    stub_const('SpecSupportAgent', agent_class)

    chat = SpecSupportAgent.create!(display_name: 'Ava')

    expect(chat).to be_a(Chat)
    expect(chat.messages.where(role: 'system').count).to eq(1)
    expect(chat.messages.find_by(role: 'system').content).to eq("System for Ava on chat #{chat.id}")
  ensure
    FileUtils.rm_rf(prompt_dir) if prompt_dir
  end

  it 'loads instructions.txt.erb when instructions is called without arguments' do
    prompt_dir = write_prompt(
      'spec_default_prompt_agent',
      'Default prompt for chat <%= chat.id %>'
    )

    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      instructions
    end

    stub_const('SpecDefaultPromptAgent', agent_class)

    chat = SpecDefaultPromptAgent.create!
    expect(chat.messages.find_by(role: 'system').content).to eq("Default prompt for chat #{chat.id}")
  ensure
    FileUtils.rm_rf(prompt_dir) if prompt_dir
  end

  it 'loads instructions.txt.erb automatically when a named agent has no instructions macro' do
    prompt_dir = write_prompt(
      'spec_implicit_rails_prompt_agent',
      'Implicit prompt for chat <%= chat.id %>'
    )

    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
    end

    stub_const('SpecImplicitRailsPromptAgent', agent_class)

    chat = SpecImplicitRailsPromptAgent.create!
    expect(chat.messages.find_by(role: 'system').content).to eq("Implicit prompt for chat #{chat.id}")
  ensure
    FileUtils.rm_rf(prompt_dir) if prompt_dir
  end

  it 'does not add instructions when no instructions macro or conventional prompt exists' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
    end

    stub_const('SpecNoInstructionsAgent', agent_class)

    chat = SpecNoInstructionsAgent.create!
    expect(chat.messages.where(role: 'system')).to be_empty
  end

  it 'raises when an explicitly referenced prompt file is missing' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      instructions { prompt('instructions') }
    end

    expect { agent_class.create! }.to raise_error(RubyLLM::PromptNotFoundError, /Prompt file not found/)
  end

  it 'exposes chat_class record as chat in execution context for .create! and .find' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      instructions { "chat-class: #{chat.class.name}" }
    end

    stub_const('SpecChatContextAgent', agent_class)

    created = SpecChatContextAgent.create!
    expect(created.messages.find_by(role: 'system').content).to eq('chat-class: Chat')

    loaded = SpecChatContextAgent.find(created.id)
    runtime_chat = loaded.instance_variable_get(:@chat)
    expect(runtime_chat.messages.first.content).to eq('chat-class: Chat')
  end

  it 'picks the model with a block when creating a Rails chat' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      inputs :quality
      model { quality == :high ? model_for(:openai, :alternate_chat) : model_for(:openai, :temperature) }
    end

    stub_const('SpecDynamicModelAgent', agent_class)

    expect(SpecDynamicModelAgent.create!(quality: :high).model_id).to eq(model_for(:openai, :alternate_chat))
    expect(SpecDynamicModelAgent.create!(quality: :low).model_id).to eq(model_for(:openai, :temperature))
  end

  it 'resolves a deferred context from inputs for Rails chats' do
    seen_chats = []
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      inputs :timeout
      send(:context) do
        seen_chats << chat
        RubyLLM.context { |config| config.request_timeout = timeout }
      end
    end

    stub_const('SpecDynamicContextAgent', agent_class)

    created = SpecDynamicContextAgent.create!(timeout: 42)
    loaded = SpecDynamicContextAgent.find(created.id, timeout: 84)

    expect(seen_chats.first).to equal(created)
    expect(seen_chats.last).to equal(loaded)
    expect(created.context.config.request_timeout).to eq(42)
    expect(created.to_llm.provider.config.request_timeout).to eq(42)
    expect(loaded.context.config.request_timeout).to eq(84)
    expect(loaded.to_llm.provider.config.request_timeout).to eq(84)
  end

  it 'finds a Rails chat and applies runtime instructions without persisting them' do
    prompt_dir = write_prompt(
      'spec_runtime_agent',
      'System for <%= display_name %> on chat <%= chat.id %>'
    )

    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      inputs :display_name
      instructions display_name: -> { display_name }
    end

    stub_const('SpecRuntimeAgent', agent_class)

    chat = SpecRuntimeAgent.create!(display_name: 'Ava')
    persisted_system = chat.messages.find_by(role: 'system').content

    loaded = SpecRuntimeAgent.find(chat.id, display_name: 'Bea')
    runtime_chat = loaded.instance_variable_get(:@chat)

    expect(loaded.messages.where(role: 'system').count).to eq(1)
    expect(loaded.messages.find_by(role: 'system').content).to eq(persisted_system)
    expect(runtime_chat.messages.first.content).to eq("System for Bea on chat #{chat.id}")
  ensure
    FileUtils.rm_rf(prompt_dir) if prompt_dir
  end

  it 'combines persisted and unpersisted instruction declarations' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)

      instructions 'Stable policy', cache_until_here: true
      instructions append: true, persist: false do
        "Current chat #{chat.id}"
      end
    end

    stub_const('SpecLayeredInstructionsAgent', agent_class)

    created = SpecLayeredInstructionsAgent.create!

    expect(created.messages.where(role: 'system').pluck(:content, :cache_until_here)).to eq([
                                                                                              ['Stable policy', true]
                                                                                            ])
    expect(created.to_llm.messages.map(&:content)).to eq([
                                                           'Stable policy',
                                                           "Current chat #{created.id}"
                                                         ])

    loaded = SpecLayeredInstructionsAgent.find(created.id)
    expect(loaded.messages.where(role: 'system').pluck(:content, :cache_until_here)).to eq([
                                                                                             ['Stable policy', true]
                                                                                           ])
    expect(loaded.to_llm.messages.map(&:content)).to eq([
                                                          'Stable policy',
                                                          "Current chat #{created.id}"
                                                        ])
    expect(loaded.to_llm.messages.map(&:cache_until_here?)).to eq([true, false])
  end

  it 'leaves unchanged system rows in place when applied to an existing record' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)

      instructions 'You are a helpful assistant.'
      instructions 'Answer in French.', append: true
    end
    record = agent_class.create!
    record.add_message(role: :user, content: 'Hello')
    rows = record.messages.order(:id).pluck(:id, :role, :content)

    2.times { agent_class.new(chat: Chat.find(record.id)) }

    expect(record.messages.order(:id).pluck(:id, :role, :content)).to eq(rows)
    expect(agent_class.new(chat: Chat.find(record.id)).messages.map(&:content))
      .to eq(['You are a helpful assistant.', 'Answer in French.', 'Hello'])
  end

  it 'replaces system rows when the declared instructions change' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      inputs :language

      instructions 'You are a helpful assistant.'
      instructions(append: true) { "Answer in #{language}." }
      instructions(append: true) { 'Be brief.' if language == 'French' }
    end
    record = agent_class.create!(language: 'French')
    system_rows = -> { record.messages.where(role: 'system').order(:id).pluck(:content, :cache_until_here) }

    agent_class.new(chat: Chat.find(record.id), language: 'Dutch')
    expect(system_rows.call).to eq([['You are a helpful assistant.', false], ['Answer in Dutch.', false]])

    cached = Class.new(agent_class) do
      instructions 'You are a helpful assistant.', cache_until_here: true
      instructions(append: true) { "Answer in #{language}." }
    end
    cached.new(chat: Chat.find(record.id), language: 'Dutch')
    expect(system_rows.call).to eq([['You are a helpful assistant.', true], ['Answer in Dutch.', false]])
  end

  it 'syncs only persistent instruction declarations' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      inputs :version

      instructions { "Stable #{version}" }
      instructions append: true, persist: false do
        "Runtime #{version}"
      end
    end

    stub_const('SpecInstructionPersistenceAgent', agent_class)

    chat = SpecInstructionPersistenceAgent.create!(version: 'one')
    SpecInstructionPersistenceAgent.sync_instructions(chat, version: 'two')

    expect(chat.reload.messages.where(role: 'system').pluck(:content)).to eq(['Stable two'])
  end

  it 'preserves inherited instruction persistence and caching on create and find' do
    parent = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      instructions 'Inherited policy', cache_until_here: true
      instructions(append: true, persist: false) { "Runtime chat #{chat.id}" }
    end
    child = Class.new(parent)

    created = child.create!
    loaded = child.find(created.id)

    [created, loaded].each do |record|
      expect(record.messages.where(role: 'system').pluck(:content, :cache_until_here)).to eq([
                                                                                               ['Inherited policy',
                                                                                                true]
                                                                                             ])
      expect(record.to_llm.messages.map(&:content)).to eq(['Inherited policy', "Runtime chat #{created.id}"])
      expect(record.to_llm.messages.map(&:cache_until_here?)).to eq([true, false])
    end
  end

  it 'prefers child declarations and prompts to inherited instructions on Rails records' do
    prompt_dir = write_prompt('spec_inherited_rails_agent', 'Child prompt')
    parent = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      instructions 'Inherited policy', cache_until_here: true
    end
    child = stub_const('SpecInheritedRailsAgent', Class.new(parent))

    record = child.create!
    expect(record.messages.where(role: 'system').pluck(:content, :cache_until_here)).to eq([['Child prompt', false]])

    child.instructions 'Child inline instructions', append: true
    child.sync_instructions(record)

    expect(record.reload.messages.where(role: 'system').pluck(:content)).to eq(['Child prompt',
                                                                                'Child inline instructions'])
    expect(child.create!.messages.where(role: 'system').pluck(:content)).to eq(['Child inline instructions'])
  ensure
    FileUtils.rm_rf(prompt_dir) if prompt_dir
  end

  it 'keeps runtime instructions on repeated to_llm calls after find' do
    prompt_dir = write_prompt(
      'spec_runtime_reuse_agent',
      'System for <%= display_name %> on chat <%= chat.id %>'
    )

    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      inputs :display_name
      instructions display_name: -> { display_name }
    end

    stub_const('SpecRuntimeReuseAgent', agent_class)

    chat = SpecRuntimeReuseAgent.create!(display_name: 'Ava')
    loaded = SpecRuntimeReuseAgent.find(chat.id, display_name: 'Bea')

    expect(loaded.to_llm.messages.first.content).to eq("System for Bea on chat #{chat.id}")
    expect(loaded.to_llm.messages.first.content).to eq("System for Bea on chat #{chat.id}")
  ensure
    FileUtils.rm_rf(prompt_dir) if prompt_dir
  end

  it 'syncs instructions explicitly via .sync_instructions' do
    prompt_dir = write_prompt(
      'spec_sync_agent',
      'System for <%= display_name %> on chat <%= chat.id %>'
    )

    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai, :temperature)
      inputs :display_name
      instructions display_name: -> { display_name }
    end

    stub_const('SpecSyncAgent', agent_class)

    chat = SpecSyncAgent.create!(display_name: 'Ava')
    expect(chat.messages.find_by(role: 'system').content).to eq("System for Ava on chat #{chat.id}")

    SpecSyncAgent.find(chat.id, display_name: 'Bea')
    expect(chat.reload.messages.find_by(role: 'system').content).to eq("System for Ava on chat #{chat.id}")

    SpecSyncAgent.sync_instructions(chat, display_name: 'Bea')
    expect(chat.reload.messages.find_by(role: 'system').content).to eq("System for Bea on chat #{chat.id}")

    SpecSyncAgent.sync_instructions(chat.id, display_name: 'Cia')
    expect(chat.reload.messages.find_by(role: 'system').content).to eq("System for Cia on chat #{chat.id}")
  ensure
    FileUtils.rm_rf(prompt_dir) if prompt_dir
  end

  it 'raises when .create! is used without chat_class' do
    agent_class = Class.new(RubyLLM::Agent) do
      model model_for(:openai, :temperature)
    end

    expect do
      agent_class.create!
    end.to raise_error(ArgumentError, /chat_class must be configured/)
  end

  it 'propagates assume_model_exists from class config when using find' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model 'not-a-real-model', provider: :openai, assume_model_exists: true
      instructions 'Hello'
    end

    stub_const('SpecAssumeExistsAgent', agent_class)

    created = SpecAssumeExistsAgent.create!
    expect { SpecAssumeExistsAgent.find(created.id) }.not_to raise_error
  end

  it 'propagates assume_model_exists from class config when using sync_instructions with id' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model 'not-a-real-model', provider: :openai, assume_model_exists: true
      instructions 'Hello'
    end

    stub_const('SpecAssumeExistsSyncAgent', agent_class)

    created = SpecAssumeExistsSyncAgent.create!
    expect { SpecAssumeExistsSyncAgent.sync_instructions(created.id) }.not_to raise_error
  end

  it 'propagates assume_model_exists from class config when initializing with a reloaded chat record' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model 'not-a-real-model', provider: :openai, assume_model_exists: true
      instructions 'Hello'
    end

    stub_const('SpecAssumeExistsInitAgent', agent_class)

    created = SpecAssumeExistsInitAgent.create!
    reloaded = Chat.find(created.id)
    expect { SpecAssumeExistsInitAgent.new(chat: reloaded) }.not_to raise_error
  end

  it 'forwards the protocol model option to created and found Rails chat records' do
    agent_class = Class.new(RubyLLM::Agent) do
      chat_class Chat
      model model_for(:openai), protocol: :chat_completions
      instructions 'Hello'
    end

    stub_const('SpecProtocolAgent', agent_class)

    created = SpecProtocolAgent.create!
    expect(created.to_llm.instance_variable_get(:@protocol)).to eq(:chat_completions)

    found = SpecProtocolAgent.find(created.id)
    expect(found.to_llm.instance_variable_get(:@protocol)).to eq(:chat_completions)
  end

  context 'when the caller passes a model' do
    let(:agent_class) do
      Class.new(described_class) do
        chat_class Chat
        model model_for(:anthropic), provider: :anthropic
        instructions 'Hello'
      end
    end
    let(:declared_with_options) do
      Class.new(described_class) do
        chat_class Chat
        model 'unlisted-model', provider: :anthropic, protocol: :anthropic, assume_model_exists: true
      end
    end

    def model_and_provider(record)
      [record.model_id, record.provider, record.to_llm.model.id, record.to_llm.provider.slug]
    end

    def llm_protocol(record)
      record.to_llm.instance_variable_get(:@protocol)
    end

    it 'replaces the declared model and its provider on create!' do
      created = agent_class.create!(model: model_for(:openai))

      expect(model_and_provider(created)).to eq([model_for(:openai), 'openai', model_for(:openai), 'openai'])
    end

    it 'replaces the declared model and its provider on create' do
      created = agent_class.create(model: model_for(:openai))

      expect(created).to be_persisted
      expect(model_and_provider(created)).to eq([model_for(:openai), 'openai', model_for(:openai), 'openai'])
    end

    it 'keeps the replacement when the record is found again' do
      created = agent_class.create!(model: model_for(:openai))

      found = agent_class.find(created.id)

      expect(model_and_provider(found)).to eq([model_for(:openai), 'openai', model_for(:openai), 'openai'])
    end

    it 'uses a provider the caller also passes' do
      created = agent_class.create!(model: 'unlisted-model', provider: :openai, assume_model_exists: true)

      expect(created.model.provider).to eq('openai')
      expect(created.to_llm.provider.slug).to eq('openai')
    end

    it 'does not apply options declared for the replaced model when creating' do
      created = declared_with_options.create!(model: model_for(:openai))

      expect(model_and_provider(created)).to eq([model_for(:openai), 'openai', model_for(:openai), 'openai'])
      expect(created.assume_model_exists).to be_nil
      expect(llm_protocol(created)).to be_nil
    end

    it 'does not apply options declared for the replaced model when finding' do
      created = declared_with_options.create!(model: model_for(:openai))

      found = declared_with_options.find(created.id)

      expect(found.assume_model_exists).to be_nil
      expect(llm_protocol(found)).to be_nil
    end

    it 'does not apply options declared for the replaced model when binding or syncing a record' do
      created = declared_with_options.create!(model: model_for(:openai))

      bound = declared_with_options.new(chat: Chat.find(created.id)).chat
      synced = declared_with_options.sync_instructions(created.id)

      expect(llm_protocol(bound)).to be_nil
      expect(llm_protocol(synced)).to be_nil
    end

    it 'does not apply options declared for the model a found record switched away from' do
      created = declared_with_options.create!.with_model(model_for(:openai))

      found = declared_with_options.find(created.id)

      expect(llm_protocol(created)).to be_nil
      expect(llm_protocol(found)).to be_nil
    end

    it 'keeps a protocol the caller passes alongside the model' do
      created = declared_with_options.create!(model: model_for(:openai), protocol: :chat_completions)

      expect(llm_protocol(created)).to eq(:chat_completions)
    end

    it 'drops the declared options when the caller passes the declared model' do
      declared = Class.new(described_class) do
        chat_class Chat
        model model_for(:openai), provider: :openai, protocol: :responses
      end

      expect(llm_protocol(declared.create!(model: model_for(:openai)))).to be_nil
    end

    it 'does not apply a model block protocol when creating with a replacement' do
      declared = Class.new(described_class) do
        chat_class Chat
        model(protocol: :anthropic) { model_for(:anthropic) }
      end

      created = declared.create!(model: model_for(:openai))

      expect(created.provider).to eq('openai')
      expect(llm_protocol(created)).to be_nil
    end

    it 'keeps an explicit nil protocol for the declared model' do
      declared = Class.new(described_class) do
        chat_class Chat
        model model_for(:openai), provider: :openai, protocol: :responses
      end

      expect(llm_protocol(declared.create!(protocol: nil))).to be_nil
    end

    it 'applies declared options to a found record when the macro declares a Model' do
      declared_model = RubyLLM.models.find(model_for(:openai), provider: :openai)
      declared = Class.new(described_class) do
        chat_class Chat
        model declared_model, protocol: :chat_completions
      end
      created = Chat.create!(model: model_for(:openai), provider: :openai)

      expect(llm_protocol(declared.find(created.id))).to eq(:chat_completions)
    end

    it 'applies declared options to a found alias record missing from the registry' do
      declared = Class.new(described_class) do
        chat_class Chat
        model 'claude-sonnet-5', provider: :openrouter, assume_model_exists: true
      end
      created = declared.create!
      expect(created.model_id).to eq('anthropic/claude-sonnet-5')
      allow(RubyLLM::Models).to receive(:find).and_raise(RubyLLM::ModelNotFoundError, 'gone')

      expect(declared.find(created.id).assume_model_exists).to be(true)
    end

    it 'does not match a pending record to an alias on another provider' do
      declared = Class.new(described_class) do
        chat_class Chat
        model 'claude-opus-4-1', provider: :vertexai, protocol: :anthropic
      end
      record = Chat.new(model: 'anthropic.claude-opus-4-1-20250805-v1:0')

      expect(declared.sync_instructions(record).protocol).to be_nil
    end

    it 'does not match a found record when the declared deployment has no target' do
      declared = Class.new(described_class) do
        chat_class Chat
        model 'unlisted-deployment', provider: :openai, protocol: :responses
      end
      created = Chat.create!(model: model_for(:openai), provider: :openai)
      allow(RubyLLM::Models).to receive(:find).and_raise(RubyLLM::ConfigurationError, 'no target')

      expect(declared.find(created.id).protocol).to be_nil
    end

    it 'keeps a protocol the caller passes for the declared model' do
      declared = Class.new(described_class) do
        chat_class Chat
        model model_for(:openai), provider: :openai, protocol: :responses
      end

      created = declared.create!(protocol: :chat_completions)

      expect(llm_protocol(created)).to eq(:chat_completions)
    end

    it 'applies declared options to a found record whose model is an alias of the declared one' do
      declared = Class.new(described_class) do
        chat_class Chat
        model 'claude-sonnet-5', provider: :openrouter, protocol: :chat_completions
      end
      created = declared.create!

      found = declared.find(created.id)

      expect(found.model_id).to eq('anthropic/claude-sonnet-5')
      expect(llm_protocol(found)).to eq(:chat_completions)
    end

    it 'keeps a declared provider when the agent declares no model' do
      declared = Class.new(described_class) do
        chat_class Chat
        model provider: :openai, assume_model_exists: true
      end

      created = declared.create!(model: 'unlisted-model')

      expect(created.model.provider).to eq('openai')
      expect(created.to_llm.provider.slug).to eq('openai')
    end
  end

  it 'raises when .sync_instructions is used without chat_class' do
    agent_class = Class.new(RubyLLM::Agent) do
      model model_for(:openai, :temperature)
    end

    expect do
      agent_class.sync_instructions(1)
    end.to raise_error(ArgumentError, /chat_class must be configured/)
  end
end
