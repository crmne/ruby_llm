# frozen_string_literal: true

require 'rails_helper'
require_relative '../../support/query_helpers'
require 'stringio'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  let(:model_id) { model_for(:openai, :temperature) }

  def tool_call(id: "call_#{SecureRandom.hex(4)}", name: 'lookup', arguments: {})
    RubyLLM::ToolCall.new(id: id, name: name, arguments: arguments)
  end

  describe '#reload' do
    let(:chat) { Chat.create!(model: model_id) }
    let(:other_model) { model_for(:openai, :alternate_chat) }

    it 'switches a built chat to the model another process saved' do
      chat.to_llm
      Chat.find(chat.id).with_model(other_model)

      chat.reload

      expect(chat.to_llm.model.id).to eq(chat.model_id)
      expect(chat.model_id).to eq(other_model)
    end

    it 'refreshes the messages of a built chat' do
      chat.to_llm
      Chat.find(chat.id).add_message(role: :user, content: 'Hello')

      expect(chat.reload.to_llm.messages.map(&:content)).to eq(['Hello'])
    end

    it 'keeps a built chat that still matches the record' do
      llm = chat.to_llm
      allow(llm).to receive(:with_model).and_call_original

      chat.reload.to_llm

      expect(llm).not_to have_received(:with_model)
    end

    it 'switches a built chat to the provider another process saved' do
      RubyLLM.config.azure_api_base = 'https://example.openai.azure.com'
      RubyLLM.config.azure_api_key = 'test'
      shared = Chat.create!(model: 'gpt-4.1', provider: :openai)
      shared.to_llm
      Chat.find(shared.id).with_model('gpt-4.1', provider: :azure)

      shared.reload

      expect(shared.to_llm.provider.slug).to eq('azure')
    end
  end

  describe '#say' do
    it 'answers through #ask' do
      chat = Chat.create!(model: model_id)
      allow(chat).to receive(:ask) do |*, &block|
        block.call(:chunk)
        :answer
      end
      chunks = []

      expect(chat.say('Hello', with: 'notes.txt') { |chunk| chunks << chunk }).to eq(:answer)
      expect(chat).to have_received(:ask).with('Hello', with: 'notes.txt')
      expect(chunks).to eq([:chunk])
    end
  end

  it 'keeps multipart citation spans after persisting and reloading a Gemini reply' do
    model = model_for(:gemini)
    body = { candidates: [{ content: { role: 'model', parts: [{ text: '前言。Ruby' }, { text: '😀Ruby' }] },
                            finishReason: 'STOP', groundingMetadata: {
                              groundingChunks: [{ web: { uri: 'https://ruby-lang.org' } }],
                              groundingSupports: [{ segment: { partIndex: 1, endIndex: '😀Ruby'.bytesize,
                                                               text: '😀Ruby' }, groundingChunkIndices: [0] }]
                            } }], modelVersion: model }
    stub_request(:post, "https://generativelanguage.googleapis.com/v1beta/models/#{model}:generateContent")
      .to_return_json(body:)
    chat = Chat.create!(model:, provider: :gemini)

    chat.ask('Ground this')
    record = chat.messages.where(role: 'assistant').last.reload

    [record, record.to_llm].each do |message|
      citation = message.citations.first
      expect(message.content).to eq('前言。Ruby😀Ruby')
      expect([citation.start_index, citation.end_index]).to eq([7, 12])
      expect(message.content[citation.start_index...citation.end_index]).to eq(citation.text)
    end
  end

  describe '#cancel' do
    it 'persists the request on a saved record with a message waiting' do
      chat = Chat.create!(model: model_id)
      chat.ask_later('Hello')

      chat.cancel

      expect(chat).to be_cancelled
      expect(Chat.find(chat.id)[:cancelled]).to be(true)
    end

    it 'holds the request in memory for an unsaved record' do
      chat = Chat.new(model: model_id)

      expect(chat.cancel).to eq(chat)
      expect(chat).to be_cancelled
      expect(chat).not_to be_persisted
    end

    it 'forwards the request to a chat that is running here' do
      chat = Chat.create!(model: model_id)
      chat.ask_later('Hello')
      seen = nil
      allow(chat.to_llm.provider).to receive(:complete) do
        seen ||= chat.cancel.to_llm.cancelled?
        RubyLLM::Message.new(role: :assistant, content: 'Done')
      end

      expect { chat.complete }.to raise_error(RubyLLM::CancelledError)

      expect(seen).to be(true)
    end
  end

  describe 'cancellation requests from another process' do
    it 'consumes a request written straight to the row' do
      chat = Chat.create!(model: model_id)
      chat[:cancelled] = true

      expect(chat.send(:consume_persisted_cancellation_request)).to eq(:cancelled)
      expect(chat[:cancelled]).to be(false)
      expect(Chat.find(chat.id)[:cancelled]).to be(false)
    end

    it 'polls the row at most once per interval' do
      chat = Chat.create!(model: model_id)

      expect(chat.send(:consume_persisted_cancellation_request)).to be_nil
      Chat.where(id: chat.id).update_all(cancelled: true)
      expect(chat.send(:consume_persisted_cancellation_request)).to be_nil
    end

    it 'notices a request another process wrote once the interval elapses' do
      chat = Chat.create!(model: model_id)
      Chat.where(id: chat.id).update_all(cancelled: true)

      expect(chat.send(:consume_persisted_cancellation_request)).to eq(:cancelled)
    end

    it 'sees a request another connection writes while the query cache is on' do
      chat = Chat.create!(model: model_id)

      Chat.cache do
        Chat.where(id: chat.id).pick(:cancelled)
        Thread.new do
          Chat.connection_pool.with_connection { Chat.where(id: chat.id).update_all(cancelled: true) }
        end.join

        expect(chat.send(:consume_persisted_cancellation_request)).to eq(:cancelled)
      end
    end

    it 'stops every tool call running concurrently' do
      stub_const("#{described_class}::CANCELLATION_POLL_INTERVAL", 0.05)
      command = [RbConfig.ruby, File.expand_path('../../fixtures/mcp/server.rb', __dir__)]
      servers = %w[alpha beta].map do |name|
        Class.new(RubyLLM::MCP) do
          command(*command)
          prefix name
          timeout 5
          self.default_name = name
        end.new
      end
      calls = %w[alpha_wait beta_wait].to_h { |name| [name, tool_call(id: name, name:)] }
      chat = Chat.create!(model: model_id)
      allow(chat.to_llm.provider).to receive(:complete)
        .and_return(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: calls))
      running = Queue.new
      chat.with_mcp(*servers).with_tool_options(concurrency: :threads).before_tool_call { running << true }
      cancelled_at = nil
      canceller = Thread.new do
        2.times { running.pop }
        Chat.connection_pool.with_connection { Chat.find(chat.id).cancel }
        cancelled_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      expect { chat.ask('Wait on both') }.to raise_error(RubyLLM::CancelledError)

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - cancelled_at).to be < 2
      expect(chat.reload).not_to be_cancelled
    ensure
      canceller&.join
      servers&.each(&:close)
    end

    it 'ignores an unsaved record' do
      expect(Chat.new(model: model_id).send(:consume_persisted_cancellation_request)).to be_nil
    end

    it 'clears an in-memory request without touching the database' do
      chat = Chat.new(model: model_id)
      chat[:cancelled] = true

      chat.send(:clear_cancellation_request)

      expect(chat[:cancelled]).to be(false)
    end
  end

  describe 'model assignment' do
    it 'fills an empty model store with the registry before adding the first chat' do
      allow(RubyLLM::ActiveRecord::Model).to receive(:none?).and_return(true)
      allow(RubyLLM::ActiveRecord::Model).to receive(:save_to_database).and_call_original

      Chat.create!(model: model_id)

      expect(RubyLLM::ActiveRecord::Model).to have_received(:save_to_database).with(RubyLLM.models)
    end

    context 'when the model store starts empty' do
      let(:connection) { RubyLLM::ActiveRecord::Model.connection }

      def in_rolled_back_test_transaction
        connection.begin_transaction(joinable: false, _lazy: false)
        %w[messages document_messages chats document_chats ruby_llm_models].each do |table|
          connection.delete("DELETE FROM #{table}")
        end
        yield
      ensure
        connection.rollback_transaction
      end

      def model_rows_after_saving_a_chat
        in_rolled_back_test_transaction do
          Chat.create!(model: model_id)
          RubyLLM::ActiveRecord::Model.count
        end
      end

      it 'loads the registry once across transactional tests that each roll it back' do
        first = model_rows_after_saving_a_chat
        second = model_rows_after_saving_a_chat

        expect(first).to eq(RubyLLM.models.all.size)
        expect(second).to eq(1)
      end

      it 'loads the registry again when the save that loaded it rolled back' do
        in_rolled_back_test_transaction do
          RubyLLM::ActiveRecord::Model.transaction do
            Chat.create!(model: model_id)
            raise ActiveRecord::Rollback
          end

          Chat.create!(model: model_id)

          expect(RubyLLM::ActiveRecord::Model.count).to eq(RubyLLM.models.all.size)
        end
      end

      it 'does not count a rolled back load when the same chat commits later' do
        in_rolled_back_test_transaction do
          chat = Chat.new(model: model_id)
          RubyLLM::ActiveRecord::Model.transaction do
            chat.save!
            raise ActiveRecord::Rollback
          end

          chat.model = RubyLLM::ActiveRecord::Model.from_llm(RubyLLM.models.find(model_id)).tap(&:save!)
          chat.save!

          expect(RubyLLM::ActiveRecord::Model.registry_stored?).to be(false)
        end
      end
    end

    [nil, ''].each do |name|
      it "still adds the first chat when a registry entry has a #{name.inspect} name" do
        unnamed = RubyLLM::Model.new(id: 'unnamed-model', provider: 'openai', name: name)
        allow(RubyLLM::ActiveRecord::Model).to receive(:none?).and_return(true)
        allow(RubyLLM.models).to receive(:all).and_return(RubyLLM.models.all_including_unlisted + [unnamed])

        chat = Chat.create!(model: model_id)

        expect(chat.model.model_id).to eq(model_id)
        expect(RubyLLM::ActiveRecord::Model.where(model_id: 'unnamed-model')).to be_empty
      end
    end

    it 'accepts a RubyLLM::Model value' do
      chat = Chat.new
      chat.model = RubyLLM.models.find(model_id)

      expect(chat.model_id).to eq(model_id)
      expect(chat.provider).to eq('openai')
    end

    it 'accepts a bare id through model_id=' do
      chat = Chat.new
      chat.model_id = model_id

      expect(chat.model_id).to eq(model_id)
      expect(chat.provider).to be_nil

      chat.save!
      expect(chat.model).to be_a(RubyLLM::ActiveRecord::Model)
    end

    it 'uses a model assigned to a saved record before saving it again' do
      chat = Chat.create!(model: model_id)
      other = model_for(:openai, :alternate_chat)

      Chat.find(chat.id).tap { |record| record.model = other }.then do |record|
        expect(record.model_id).to eq(other)
        expect(record.to_llm.model.id).to eq(other)
      end
      Chat.find(chat.id).tap { |record| record.model_id = other }.then do |record|
        expect(record.model_id).to eq(other)
        expect(record.to_llm.model.id).to eq(other)
      end
    end

    it 'leaves the provider of a newly assigned model to the registry' do
      chat = Chat.create!(model: model_id)

      chat.model = model_for(:anthropic)

      expect(chat.provider).to be_nil
      expect(chat.to_llm.model.provider).to eq('anthropic')
      expect(chat.tap(&:save!).reload.provider).to eq('anthropic')
    end

    it 'switches the underlying chat when a model is assigned after it was built' do
      chat = Chat.create!(model: model_id)
      llm_chat = chat.to_llm.with_temperature(0.2)

      chat.model = model_for(:openai, :alternate_chat)

      expect(chat.to_llm).to be(llm_chat)
      expect(llm_chat.model.id).to eq(model_for(:openai, :alternate_chat))
      expect(llm_chat.temperature).to eq(0.2)
    end

    it 'discards a model assigned since the last save on reload' do
      chat = Chat.create!(model: model_id)
      chat.model = model_for(:openai, :alternate_chat)
      chat.to_llm

      chat.reload

      expect(chat.model_id).to eq(model_id)
      expect(chat.to_llm.model.id).to eq(model_id)
      expect(chat.tap(&:save!).reload.model_id).to eq(model_id)
    end

    it 'uses a provider assigned to a saved record' do
      chat = Chat.create!(model: model_id)

      chat.provider = 'azure'

      expect(chat.provider).to eq('azure')
      expect(chat.to_llm.model.provider).to eq('azure')
      expect(chat.tap(&:save!).reload.provider).to eq('azure')
      expect(chat.model_id).to eq(model_id)
    end

    it 'keeps the model it had when #with_model cannot find the new one' do
      chat = Chat.create!(model: model_for(:openai))
      provider = chat.provider

      expect { chat.with_model('no-such-model', provider: :anthropic, protocol: :responses) }
        .to raise_error(RubyLLM::ModelNotFoundError)

      expect(chat).to have_attributes(model_id: model_for(:openai), provider:, protocol: nil)
      expect(chat).not_to be_changed
      expect(chat.to_llm.model.id).to eq(model_for(:openai))
    end

    it 'keeps an unsaved model when #with_model cannot find the new one' do
      chat = Chat.new(model: model_for(:anthropic))

      expect { chat.with_model('no-such-model') }.to raise_error(RubyLLM::ModelNotFoundError)

      chat.save!
      expect(chat.reload.model_id).to eq(model_for(:anthropic))
    end

    it 'switches models with #with_model' do
      chat = Chat.create!(model: model_id)

      chat.with_model('gpt-4o-mini', provider: 'openai')

      expect(chat.model_id).to eq('gpt-4o-mini')
      expect(chat.reload.model_id).to eq('gpt-4o-mini')
      expect(chat.to_llm.model.id).to eq('gpt-4o-mini')
    end

    it 'falls back to the configured default model' do
      chat = Chat.create!(model: model_id)

      chat.with_model(nil)

      expect(chat.model_id).to eq(RubyLLM.config.default_model)
    end

    it 'accepts an unregistered id when told the model exists' do
      chat = Chat.create!(model: model_id)

      chat.with_model('made-up-deployment', provider: 'openai', assume_model_exists: true)

      expect(chat.model_id).to eq('made-up-deployment')
    end

    it 'stores a declared Azure deployment with the metadata of the model it deploys' do
      RubyLLM.config.azure_deployments = { 'gpt-4o-global' => 'gpt-4o' }
      chat = Chat.create!(model: model_id)

      chat.with_model('gpt-4o-global', provider: :azure)

      expect(chat.model_id).to eq('gpt-4o-global')
      deployed = RubyLLM.models.find('gpt-4o', provider: :azure).metadata.merge(deployed_model_id: 'gpt-4o')
      expect(chat.model.metadata).to eq(deployed.deep_stringify_keys)
    ensure
      RubyLLM.config.azure_deployments = nil
    end

    it 'stores a new model row with the registry price, and costs it at the configured price' do
      RubyLLM.config.azure_deployments = { 'gpt-4o-priced' => 'gpt-4o' }
      listed = RubyLLM.models.find('gpt-4o', provider: :azure).price(:input)
      RubyLLM.config.price 'gpt-4o', provider: :azure, text_tokens: { standard: { input_per_million: listed * 2 } }
      chat = Chat.create!(model: model_id)

      chat.with_model('gpt-4o-priced', provider: :azure)

      expect(chat.model.pricing.dig('text_tokens', 'standard', 'input_per_million')).to eq(listed)
      expect(chat.model.price(:input)).to eq(listed * 2)
    ensure
      RubyLLM.config.azure_deployments = nil
    end

    it 'reuses a model row another process inserted after the lookup missed' do
      relation = RubyLLM::ActiveRecord::Model.all
      allow(RubyLLM::ActiveRecord::Model).to receive(:all).and_return(relation)
      misses = 0
      allow(relation).to receive(:find_by).and_wrap_original do |original, *args|
        if args.first == { model_id: model_id, provider: 'openai' } && (misses += 1) == 1
          nil
        else
          original.call(*args)
        end
      end

      chat = Chat.create!(model: model_id)

      expect(chat.model_id).to eq(model_id)
      expect(RubyLLM::ActiveRecord::Model.where(model_id: model_id, provider: 'openai').count).to eq(1)
    end

    it 'requires a provider when assuming the model exists' do
      chat = Chat.new(model: model_id)
      chat.assume_model_exists = true
      chat.model_id = 'made-up-deployment'

      expect { chat.save! }.to raise_error(
        ArgumentError, 'Provider must be specified if assume_model_exists is true'
      )
    end
  end

  describe '#protocol=' do
    it 'switches the protocol of a chat that is already built' do
      url = 'https://api.openai.com/v1/chat/completions'
      stub_request(:post, url).to_return_json(
        body: { model: model_id, choices: [{ message: { role: 'assistant', content: 'Done' }, finish_reason: 'stop' }],
                usage: { prompt_tokens: 3, completion_tokens: 1 } }
      )
      chat = Chat.create!(model: model_id, provider: :openai)
      llm_chat = chat.to_llm.with_temperature(0.2)

      chat.protocol = :chat_completions
      chat.ask('Hello')

      expect(chat.to_llm).to be(llm_chat)
      expect(a_request(:post, url)).to have_been_made
    end
  end

  describe 'approvals on a copy of the underlying chat' do
    let(:chat) { Chat.create!(model: model_for(:openai)) }

    def tool_call
      message = chat.messages_association.create!(role: 'assistant', content: '')
      message.ruby_llm_tool_calls.create!(tool_call_id: "call_#{SecureRandom.hex(6)}", name: 'charge_card',
                                          arguments: {})
    end

    it 'reads approvals recorded after the copy was made' do
      record = tool_call
      copy = chat.to_llm.dup
      state = copy.instance_variable_get(:@tool_call_state)

      expect(state.decision(record.to_llm)).to be_nil

      record.update!(approval: 'remembered')

      expect(state.decision(record.to_llm)).to be(true)
      expect(state).to be_remembered(record.to_llm)
    end

    it 'prefers a decision made on the copy over the row' do
      record = tool_call
      record.update!(approval: 'approved')
      copy = chat.to_llm.dup

      copy.send(:record_tool_call_decision, record.to_llm, false)

      expect(copy.instance_variable_get(:@tool_call_state).decision(record.to_llm)).to be(false)
      expect(chat.to_llm.instance_variable_get(:@tool_call_state).decision(record.to_llm)).to be(true)
    end
  end

  describe '#dup' do
    it 'gives the copy its own conversation' do
      chat = Chat.create!(model: model_id)
      allow(chat.to_llm.provider).to receive(:complete)
        .and_return(RubyLLM::Message.new(role: :assistant, content: 'First'))
      chat.ask('One')

      copy = chat.dup
      copy.save!
      allow(copy.to_llm.provider).to receive(:complete)
        .and_return(RubyLLM::Message.new(role: :assistant, content: 'Second'))
      copy.ask('Two')

      expect(chat.reload.messages.pluck(:content)).to eq(%w[One First])
      expect(copy.reload.messages.pluck(:content)).to eq(%w[Two Second])
    end
  end

  describe '#with_context' do
    it 'rebinds the record and any built chat' do
      chat = Chat.create!(model: model_id)
      chat.to_llm
      context = RubyLLM.context { |config| config.request_timeout = 42 }

      expect(chat.with_context(context)).to eq(chat)
      expect(chat.context).to eq(context)
      expect(chat.to_llm.provider.config.request_timeout).to eq(42)
    end
  end

  describe '#context=' do
    it 'rebinds a chat that is already built' do
      chat = Chat.create!(model: model_id)
      chat.to_llm

      chat.context = RubyLLM.context { |config| config.request_timeout = 42 }

      expect(chat.to_llm.provider.config.request_timeout).to eq(42)
    end
  end

  describe '#with_instructions' do
    it 'replaces the persisted system message by default' do
      chat = Chat.create!(model: model_id)

      chat.with_instructions('Be concise')
      chat.with_instructions('Be terse')

      expect(chat.messages.where(role: 'system').pluck(:content)).to eq(['Be terse'])
    end

    it 'keeps the system row in place ahead of the conversation' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Be concise')
      system_id = chat.messages.find_by(role: 'system').id
      chat.add_message(role: :user, content: 'Hello')

      chat.with_instructions('Be concise')
      chat.with_instructions('Be terse')

      expect(chat.messages.find_by(role: 'system').id).to eq(system_id)
      expect(chat.messages.pluck(:role, :content)).to eq([['system', 'Be terse'], %w[user Hello]])
    end

    it 'appends when asked' do
      chat = Chat.create!(model: model_id)

      chat.with_instructions('Be concise')
      chat.with_instructions('Cite sources', append: true)

      expect(chat.messages.where(role: 'system').pluck(:content)).to eq(['Be concise', 'Cite sources'])
    end

    it 'does not duplicate an appended instruction on a chat not yet built' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Be concise')

      reloaded = Chat.find(chat.id)
      reloaded.with_instructions('Cite sources', append: true)

      expect(reloaded.to_llm.messages.map(&:content)).to eq(['Be concise', 'Cite sources'])
    end

    it 'clears the persisted system messages when given nil' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Be concise')

      chat.with_instructions(nil)

      expect(chat.messages.where(role: 'system')).to be_empty
      expect(chat.to_llm.messages).to be_empty
    end
  end

  describe '#with_instructions with persistence disabled' do
    it 'applies instructions without persisting them' do
      chat = Chat.create!(model: model_id)

      chat.with_instructions('Answer in French', persist: false)

      expect(chat.messages.where(role: 'system')).to be_empty
      expect(chat.to_llm.messages.map(&:content)).to eq(['Answer in French'])
    end

    it 'appends runtime instructions' do
      chat = Chat.create!(model: model_id)

      chat.with_instructions('Answer in French', persist: false)
      chat.with_instructions('Be brief', append: true, persist: false)

      expect(chat.to_llm.messages.map(&:content)).to eq(['Answer in French', 'Be brief'])
    end

    it 'survives a reload' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Answer in French', persist: false)

      chat.reload

      expect(chat.to_llm.messages.map(&:content)).to eq(['Answer in French'])
    end

    it 'appends to persisted instructions and keeps them through a reload' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Be concise')
      chat.with_instructions('Answer in French', append: true, persist: false)

      expect(chat.to_llm.messages.map(&:content)).to eq(['Be concise', 'Answer in French'])

      chat.reload

      expect(chat.to_llm.messages.map(&:content)).to eq(['Be concise', 'Answer in French'])
    end

    it 'keeps a runtime cache boundary through a reload' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Persisted history')
      chat.with_instructions('Stable policy', persist: false, cache_until_here: true)
      chat.with_instructions('Current context', append: true, persist: false)

      expect(chat.to_llm.messages.map(&:cache_until_here?)).to eq([true, false])
      expect(chat.messages.where(cache_until_here: true)).to be_empty

      chat.reload

      expect(chat.to_llm.messages.map(&:content)).to eq(['Stable policy', 'Current context'])
      expect(chat.to_llm.messages.map(&:cache_until_here?)).to eq([true, false])
    end

    it 'sends instructions persisted after them' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Agent text', persist: false)
      chat.with_instructions('Today is Monday', append: true, persist: false)
      sent = -> { chat.to_llm.messages.map(&:content) }

      chat.with_instructions('Use bullets', append: true)
      expect(sent.call).to eq(['Agent text', 'Today is Monday', 'Use bullets'])

      chat.with_instructions('Replaced')
      expect(sent.call).to eq(['Replaced', 'Today is Monday'])
      expect(chat.reload.to_llm.messages.map(&:content)).to eq(['Replaced', 'Today is Monday'])

      chat.with_instructions('Use numbers', append: true)
      expect(sent.call).to eq(['Replaced', 'Today is Monday', 'Use numbers'])
      expect(chat.reload.to_llm.messages.map(&:content)).to eq(['Replaced', 'Today is Monday', 'Use numbers'])
    end

    it 'keeps runtime instructions unchanged when a persisted write is rejected' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Agent text', persist: false)

      expect { chat.with_instructions('Use bullets', append: true, cache_until_here: '1h') }
        .to raise_error(ArgumentError)
      expect(chat.reload.to_llm.messages.map(&:content)).to eq(['Agent text'])
    end

    it 'stops sending persisted instructions another instance cleared' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Agent text', persist: false)
      chat.with_instructions('Use bullets', append: true)

      Chat.find(chat.id).with_instructions(nil)

      expect(chat.reload.to_llm.messages.map(&:content)).to eq(['Agent text'])
    end

    it 'sends persisted instructions as another instance changed them' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Agent text', persist: false)
      chat.with_instructions('Use bullets', append: true, cache_until_here: true)

      Chat.find(chat.id).with_instructions('Use numbers', cache_until_here: { ttl: '1h' })

      messages = chat.reload.to_llm.messages
      expect(messages.map(&:content)).to eq(['Agent text', 'Use numbers'])
      expect(messages.last.cache_ttl).to eq('1h')
    end

    it 'clears persisted instructions given nil with append' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Agent text', persist: false)
      chat.with_instructions('Today is Monday', append: true, persist: false)
      chat.with_instructions('Use bullets', append: true)

      chat.with_instructions(nil, append: true)

      expect(chat.messages.where(role: 'system')).to be_empty
      expect(chat.reload.to_llm.messages.map(&:content)).to eq(['Today is Monday'])
    end

    it 'drops them when given nil' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Answer in French', persist: false)

      expect(chat.with_instructions(nil, persist: false)).to eq(chat)
      expect(chat.to_llm.messages).to be_empty
    end
  end

  describe '#with_instructions with a cache boundary' do
    it 'persists the boundary with persisted instructions' do
      chat = Chat.create!(model: model_id)

      chat.with_instructions('Stable policy', cache_until_here: true)

      expect(chat.messages.where(role: 'system').sole.cache_until_here?).to be(true)
      expect(chat.to_llm.messages.sole.cache_until_here?).to be(true)
    end

    it 'replays a Duration boundary lifetime after a reload' do
      chat = Chat.create!(model: model_for(:anthropic))

      chat.with_instructions('Stable policy', cache_until_here: { ttl: 1.hour })

      expect(Chat.find(chat.id).to_llm.render[:system].last[:cache_control]).to include(ttl: '1h')
    end

    it 'persists the boundary lifetime and replays it after a reload' do
      chat = Chat.create!(model: model_id)

      chat.with_instructions('Stable policy', cache_until_here: { ttl: '1h' })

      expect(chat.messages.where(role: 'system').sole.cache_ttl).to eq('1h')
      expect(Chat.find(chat.id).to_llm.messages.sole.cache_ttl).to eq('1h')
    end

    it 'clears the lifetime when the same instructions return without one' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Stable policy', cache_until_here: { ttl: '1h' })

      chat.with_instructions('Stable policy', cache_until_here: true)

      expect(chat.messages.where(role: 'system').sole.cache_ttl).to be_nil
    end
  end

  describe '#as_json' do
    let(:chat) { Chat.create!(model: model_id) }

    it 'serializes an empty chat as a record' do
      expect(chat.as_json).to eq(chat.serializable_hash.as_json)
    end

    it 'serializes a populated chat without traversing its runtime state' do
      chat.add_message(role: :user, content: 'Hello')
      chat.add_message(role: :assistant, content: 'Hi!')

      expect(chat.as_json).to eq(chat.serializable_hash.as_json)
    end

    it 'encodes the record with to_json' do
      chat.add_message(role: :user, content: 'Hello')

      expect(JSON.parse(chat.to_json)).to eq(chat.serializable_hash.as_json)
    end

    it 'honors attribute and method options' do
      expect(chat.as_json(only: :id, methods: :model_id)).to eq('id' => chat.id, 'model_id' => model_id)
      expect(chat.as_json(except: :id)).to eq(chat.serializable_hash.except('id').as_json)
    end

    it 'includes associated message records when requested' do
      chat.add_message(role: :user, content: 'Hello')

      expect(chat.as_json(only: :id, include: { messages: { only: %i[role content] } })).to eq(
        'id' => chat.id, 'messages' => [{ 'role' => 'user', 'content' => 'Hello' }]
      )
    end

    it 'honors root options' do
      expect(chat.as_json(only: :id, root: true)).to eq('chat' => { 'id' => chat.id })
      expect(chat.as_json(only: :id, root: 'conversation')).to eq('conversation' => { 'id' => chat.id })
    end

    it 'honors the model root setting and allows overriding it' do
      allow(Chat).to receive(:include_root_in_json).and_return(true)

      expect(chat.as_json(only: :id)).to eq('chat' => { 'id' => chat.id })
      expect(chat.as_json(only: :id, root: false)).to eq('id' => chat.id)
    end

    it 'preserves application serializable_hash overrides' do
      chat.define_singleton_method(:serializable_hash) do |options = nil|
        super(options).merge('custom' => true)
      end

      expect(chat.as_json(only: :id)).to eq('id' => chat.id, 'custom' => true)
    end

    it 'allows application as_json overrides to call super' do
      chat.define_singleton_method(:as_json) do |options = nil|
        super(options).merge('custom' => true)
      end

      expect(chat.as_json(only: :id)).to eq('id' => chat.id, 'custom' => true)
    end

    it 'allows as_json overrides on the chat model to call super' do
      stub_const('SerializedChat', Class.new(ApplicationRecord) do
        self.table_name = 'chats'
        acts_as_chat message_class: 'Message', messages_foreign_key: :chat_id

        def as_json(options = nil)
          super.merge('custom' => true)
        end
      end)
      record = SerializedChat.create!(model: model_id)

      expect(record.as_json(only: :id)).to eq('id' => record.id, 'custom' => true)
    end
  end

  describe 'message serialization' do
    it 'reads the cache boundary column without marking a boundary' do
      chat = Chat.create!(model: model_id)
      chat.add_message(role: :user, content: 'First')
      chat.add_message(role: :assistant, content: 'Second')

      json = chat.messages.order(:id).as_json

      expect(json.pluck('cache_until_here')).to eq([false, false])
      expect(chat.messages.where(cache_until_here: true)).to be_empty
    end

    it 'serializes a marked boundary as it is stored' do
      chat = Chat.create!(model: model_id)
      message = chat.add_message(role: :user, content: 'Handbook').cache_until_here

      expect(JSON.parse(message.to_json)['cache_until_here']).to be(true)
    end
  end

  describe '#add_message' do
    it 'copies an existing message record into the conversation' do
      source = Chat.create!(model: model_id)
      original = source.add_message(role: :user, content: 'Keep this context')
      destination = Chat.create!(model: model_id)
      destination.to_llm

      copied = destination.add_message(original)

      expect(copied).to be_persisted
      expect(copied.id).not_to eq(original.id)
      expect(copied.content).to eq(original.content)
      expect(original.reload.chat).to eq(source)
      expect(destination.to_llm.messages.map(&:content)).to eq(['Keep this context'])
      expect(destination.reload.messages.pluck(:content)).to eq(['Keep this context'])
    end

    it 'links a tool result to the tool call that produced it' do
      call = tool_call
      chat = Chat.create!(model: model_id)
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }))

      result = chat.add_message(RubyLLM::Message.new(role: :tool, content: 'done', tool_call_id: call.id))

      expect(RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: call.id).result).to eq(result)
    end

    it 'stores a NUL as its escape, which PostgreSQL accepts' do
      call = tool_call(arguments: { 'q' => ["a\u0000"] })
      chat = Chat.create!(model: model_id)
      reply = chat.add_message(RubyLLM::Message.new(role: :assistant, content: "b\u0000",
                                                    thinking: RubyLLM::Thinking.build(text: "c\u0000"),
                                                    raw_content: [{ 'text' => "b\u0000" }],
                                                    tool_calls: { call.id => call }))
      result = chat.add_message(RubyLLM::Message.new(role: :tool, content: "d\u0000", tool_call_id: call.id))

      expect(reply.reload).to have_attributes(content: 'b\u0000', thinking_text: 'c\u0000',
                                              raw_content: [{ 'text' => 'b\u0000' }])
      expect(reply.ruby_llm_tool_calls.sole.arguments).to eq('q' => ['a\u0000'])
      expect(result.reload.content).to eq('d\u0000')
    end

    it 'stores a NUL in a nested argument key as its escape' do
      call = tool_call(arguments: { 'fields' => { "a\u0000b" => 1 } })
      chat = Chat.create!(model: model_id)
      reply = chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }))

      expect(reply.ruby_llm_tool_calls.sole.reload.arguments).to eq('fields' => { 'a\u0000b' => 1 })
    end
  end

  describe '#cache_until_here' do
    around do |example|
      behavior = RubyLLM.config.deprecation_behavior
      RubyLLM.config.deprecation_behavior = :silence
      example.run
    ensure
      RubyLLM.config.deprecation_behavior = behavior
    end

    it 'is deprecated in favor of marking the message' do
      chat = Chat.create!(model: model_id)
      chat.add_message(role: :user, content: 'Reusable prompt')
      RubyLLM.config.deprecation_behavior = :raise

      expect { chat.cache_until_here }
        .to raise_error(RubyLLM::DeprecationError, /Chat#cache_until_here .*RubyLLM 3\.0.*Message#cache_until_here/)
    end

    it 'warns once when it marks an in-memory message' do
      chat = Chat.create!(model: model_id)
      chat.to_llm.add_message(role: :user, content: 'Reusable prompt')
      allow(RubyLLM.deprecator).to receive(:deprecate)

      chat.cache_until_here

      expect(RubyLLM.deprecator).to have_received(:deprecate).once
    end

    it 'marks the last persisted message' do
      chat = Chat.create!(model: model_id)
      chat.add_message(role: :user, content: 'Reusable prompt')

      chat.cache_until_here

      expect(chat.messages.last.cache_until_here?).to be(true)
    end

    it 'persists a boundary lifetime on the last persisted message' do
      chat = Chat.create!(model: model_id)
      chat.add_message(role: :user, content: 'Reusable prompt')

      chat.cache_until_here(ttl: '1h')

      expect(chat.messages.last.reload.cache_ttl).to eq('1h')
      expect(Chat.find(chat.id).to_llm.messages.last.cache_ttl).to eq('1h')
    end

    it 'marks the last in-memory message when nothing is persisted' do
      chat = Chat.create!(model: model_id)
      chat.to_llm.add_message(role: :user, content: 'Reusable prompt')

      chat.cache_until_here

      expect(chat.to_llm.messages.last.cache_until_here?).to be(true)
    end

    it 'raises when the chat has no messages at all' do
      chat = Chat.create!(model: model_id)

      expect { chat.cache_until_here }.to raise_error(ArgumentError, 'No messages to cache')
    end

    it 'sends the boundary with the next request on the same instance' do
      model = model_for(:anthropic)
      url = 'https://api.anthropic.com/v1/messages'
      stub_request(:post, url).to_return_json(
        body: { model: model, content: [{ type: 'text', text: 'Done' }], stop_reason: 'end_turn',
                usage: { input_tokens: 10, output_tokens: 1 } }
      )
      chat = Chat.create!(model: model, provider: :anthropic).with_caching

      chat.with_instructions('Reusable policy').cache_until_here(ttl: '1h')
      chat.ask('Use the policy')

      expect(a_request(:post, url).with do |request|
        JSON.parse(request.body).dig('system', -1, 'cache_control') == { 'type' => 'ephemeral', 'ttl' => '1h' }
      end).to have_been_made
    end

    it 'applies a changed lifetime to the same instance' do
      chat = Chat.create!(model: model_id)
      chat.with_instructions('Reusable policy', cache_until_here: { ttl: '1h' })

      chat.cache_until_here(ttl: '5m')

      expect(chat.to_llm.messages.sole.cache_ttl).to eq('5m')
    end

    it 'applies a boundary marked on the message add_message returned' do
      chat = Chat.create!(model: model_id)
      chat.to_llm
      message = chat.add_message(role: :user, content: 'Reusable prompt')

      expect(message.cache_until_here(ttl: '1h')).to be(message)
      expect(chat.to_llm.messages.last.cache_ttl).to eq('1h')
    end

    it 'marks a returned message before the chat builds its history' do
      chat = Chat.create!(model: model_id)

      chat.add_message(role: :user, content: 'Reusable prompt').cache_until_here(ttl: '1h')

      expect(chat.to_llm.messages.last.cache_ttl).to eq('1h')
    end

    it 'marks a message whose chat is not loaded without fetching the chat' do
      chat = Chat.create!(model: model_id)
      message = Message.find(chat.add_message(role: :user, content: 'Reusable prompt').id)

      queries = QueryHelpers.matching(/FROM ["`]chats["`]/) { message.cache_until_here(ttl: '1h') }

      expect(message.cache_ttl).to eq('1h')
      expect(queries).to be_empty
    end

    it 'keeps the runtime configuration and unsaved attributes of the chat' do
      chat = Chat.create!(model: model_id).with_temperature(0.2)
      runtime = chat.to_llm
      chat.add_message(role: :user, content: 'Reusable prompt')
      chat[:cancelled] = true

      chat.cache_until_here

      expect(chat.to_llm).to be(runtime)
      expect(chat.temperature).to eq(0.2)
      expect(chat.changes).to eq('cancelled' => [false, true])
    end

    it 'applies a boundary marked on the latest saved message of the association' do
      chat = Chat.create!(model: model_id)
      chat.to_llm
      chat.add_message(role: :user, content: 'Reusable prompt')
      allow(RubyLLM.deprecator).to receive(:deprecate)

      chat.messages.order(:id).last.cache_until_here(ttl: '1h')

      expect(chat.to_llm.messages.last.cache_ttl).to eq('1h')
      expect(RubyLLM.deprecator).not_to have_received(:deprecate)
    end

    it 'skips a built message when marking the latest saved one' do
      chat = Chat.create!(model: model_id)
      saved = chat.add_message(role: :user, content: 'Reusable prompt')
      unsaved = chat.messages.build(role: :user, content: 'Draft')

      chat.messages.order(:id).last.cache_until_here

      expect(saved.reload.cache_until_here?).to be(true)
      expect(unsaved).to be_new_record
    end

    context 'when the associations have no inverse' do
      before do
        stub_const('ThreadChat', Class.new(ApplicationRecord) do
          self.table_name = 'chats'
          acts_as_chat message_class: 'ThreadMessage', messages_foreign_key: :chat_id
        end)
        stub_const('ThreadMessage', Class.new(ApplicationRecord) do
          self.table_name = 'messages'
          acts_as_message chat_class: 'ThreadChat', chat_foreign_key: :chat_id
        end)
      end

      it 'applies a boundary marked on the chat' do
        chat = ThreadChat.create!(model: model_id)
        chat.to_llm
        chat.add_message(role: :user, content: 'Reusable prompt')

        chat.cache_until_here(ttl: '1h')

        expect(chat.to_llm.messages.last.cache_ttl).to eq('1h')
      end

      it 'applies a boundary marked on the message add_message returned' do
        chat = ThreadChat.create!(model: model_id)
        chat.to_llm

        chat.add_message(role: :user, content: 'Reusable prompt').cache_until_here(ttl: '1h')

        expect(chat.to_llm.messages.last.cache_ttl).to eq('1h')
      end

      it 'sees a boundary marked through the association after a reload' do
        chat = ThreadChat.create!(model: model_id)
        chat.to_llm
        chat.add_message(role: :user, content: 'Reusable prompt')

        chat.messages.order(:id).last.cache_until_here(ttl: '1h')
        chat.reload

        expect(chat.to_llm.messages.last.cache_ttl).to eq('1h')
      end
    end
  end

  describe 'accounting' do
    it 'aggregates tokens and cost across persisted usage entries' do
      chat = Chat.create!(model: model_id)
      chat.ruby_llm_usages.create!(
        operation: 'chat', provider: 'openai', model: model_id, status: 'succeeded',
        input_tokens: 10, output_tokens: 20, input_cost: 0.1, output_cost: 0.2, total_cost: 0.3
      )

      expect(chat.tokens.input).to eq(10)
      expect(chat.tokens.output).to eq(20)
      expect(chat.cost.total).to be_within(0.0001).of(0.3)
    end

    it 'keeps the provider tool uses of each attempt' do
      chat = Chat.create!(model: model_id)
      message = chat.messages.create!(role: :assistant, content: 'done')
      [2, 1].each do |searches|
        tokens = RubyLLM::Tokens.new(input: 10, output: 5, server_tool_use: { 'web_search_requests' => searches })
        entry = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model: model_id,
                                                      status: :succeeded, tokens:)
        chat.send(:persist_usage_entry, entry)
      end
      chat.ruby_llm_usages.update_all(message_id: message.id, message_type: 'Message')

      expect(Chat.find(chat.id).tokens.server_tool_use).to eq('web_search_requests' => 3)
      expect(Message.find(message.id).tokens.server_tool_use).to eq('web_search_requests' => 3)
    end

    it 'reports an empty cost for a chat that never ran' do
      chat = Chat.create!(model: model_id)

      expect(chat.cost.total).to be_nil
    end

    it 'prices each persisted request at its own context tier' do
      model = RubyLLM::Model.new(
        id: model_id, provider: 'openai',
        pricing: {
          text_tokens: {
            standard: { input_per_million: 1.0, output_per_million: 2.0 },
            long_context: { input_per_million: 10.0, output_per_million: 20.0 },
            long_context_threshold: 1_000
          }
        }
      )
      chat = Chat.create!(model: model_id)
      2.times do
        chat.ruby_llm_usages.create!(operation: 'chat', provider: 'openai', model: model_id, status: 'succeeded',
                                     input_tokens: 600, output_tokens: 0)
      end

      expect(model.cost_for(Chat.find(chat.id)).total).to be_within(1e-12).of(0.0012)
    end

    it 'uses a stored exact cost when token counts were unavailable' do
      chat = Chat.create!(model: model_id)
      message = chat.messages.create!(role: :assistant, content: 'done')
      chat.ruby_llm_usages.create!(
        message:,
        operation: 'chat',
        provider: 'openrouter',
        model: model_id,
        status: 'succeeded',
        total_cost: 0.0042
      )

      expect(chat.reload.cost.total).to eq(0.0042)
      expect(message.reload.cost.total).to eq(0.0042)
    end
  end

  describe 'delegation to the underlying chat' do
    it 'replaces unsupported attachments for rendering while persisting the original' do
      chat = Chat.create!(model: model_for(:anthropic), provider: :anthropic)
      document = RubyLLM::Attachment.new(StringIO.new('office document'), filename: 'report.docx')
      replacement = RubyLLM::Attachment.new(StringIO.new('Extracted report'), filename: 'report.txt')
      expect(chat.convert_unsupported_attachments { replacement }).to be(chat)
      chat.ask_later('Summarize this.', with: document)

      expect(chat.render.to_json).to include('Extracted report')
      stored = Chat.find(chat.id).to_llm.messages.last.attachments.first
      expect(stored.filename).to eq('report.docx')
      expect(stored.content).to eq('office document')
    end

    it 'forwards generate, step, run_tools and complete?' do
      chat = Chat.create!(model: model_id)
      llm = chat.to_llm
      reply = RubyLLM::Message.new(role: :assistant, content: 'hi')
      allow(llm).to receive_messages(generate: reply, step: reply, run_tools: llm, complete?: true)

      expect(chat.generate).to eq(reply)
      expect(chat.step).to eq(reply)
      expect(chat.run_tools).to eq(chat)
      expect(chat).to be_complete
    end

    it 'forwards count_tokens and returns the count' do
      chat = Chat.create!(model: model_id)
      llm = chat.to_llm
      allow(llm).to receive(:count_tokens).and_return(42)

      expect(chat.count_tokens('Summarize this contract.')).to eq(42)
      expect(llm).to have_received(:count_tokens).with('Summarize this contract.')
    end

    it 'renders the payload with before_request hooks applied' do
      chat = Chat.create!(model: model_id)
      chat.before_request { |payload| payload[:metadata] = { user_id: 'u-1' } }
      chat.ask_later('Hello')

      expect(chat.render[:metadata]).to eq({ user_id: 'u-1' })
    end

    it 'forwards Chat configuration values' do
      chat = Chat.create!(model: model_id)
                 .with_provider_tools(:web_search)
                 .with_tool_options(concurrency: :fibers)
                 .with_caching(ttl: '1h')
                 .with_compaction(at: 50_000)
                 .with_thinking(effort: :low)
                 .with_end_user('customer-42')
                 .with_fallbacks(model_for(:openai, :alternate_chat))
                 .with_headers('X-Trace' => 'abc')
                 .with_provider_options(reasoning_effort: 'low')

      expect(chat.provider_tools).to eq(chat.to_llm.provider_tools)
      expect(chat.concurrency).to eq(:fibers)
      expect(chat.caching).to eq(ttl: '1h')
      expect(chat.compaction).to eq(at: 50_000)
      expect(chat.thinking).to eq(effort: :low)
      expect(chat.end_user).to eq('customer-42')
      expect(chat.fallbacks).to eq(chat.to_llm.fallbacks)
      expect(chat.headers).to eq('X-Trace' => 'abc')
      expect(chat.provider_options).to eq(reasoning_effort: 'low')
    end

    it 'passes tool progress to after_tool_progress' do
      stub_const('ProgressTool', Class.new(RubyLLM::Tool) do
        def execute
          progress 'Working', value: 1, total: 2
          'done'
        end
      end)
      chat = Chat.create!(model: model_id).with_tools(ProgressTool)
      call = tool_call(name: 'progress')
      allow(chat.to_llm.provider).to receive(:complete).and_return(
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }),
        RubyLLM::Message.new(role: :assistant, content: 'Finished')
      )
      reports = []

      expect(chat.after_tool_progress { |call, progress| reports << [call.id, progress.message, progress.fraction] })
        .to eq(chat)
      chat.ask('Use the tool')

      expect(reports).to eq([[chat.messages.second.tool_calls.keys.first, 'Working', 0.5]])
    end

    it 'writes a code run to the usage ledger with the chat' do
      sandbox = FakeSandbox.new { FakeSandbox.result(cpu_time: 2.5) }
      allow(RubyLLM.config).to receive(:sandbox).and_return(sandbox)
      chat = Chat.create!(model: model_id).with_code_execution
      arguments = { 'language' => 'ruby', 'code' => 'p 1' }
      call = RubyLLM::ToolCall.new(id: 'call_run', name: 'run_code', arguments:)
      allow(chat.to_llm.provider).to receive(:complete).and_return(
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }),
        RubyLLM::Message.new(role: :assistant, content: 'done')
      )

      chat.ask('Run it')

      row = chat.ruby_llm_usages.find_by(operation: 'code_execution')
      expect(row.provider).to eq('sandbox')
      expect(row.model).to eq('FakeSandbox')
      expect(row.server_tool_use).to eq('code_execution_seconds' => 2.5)
    end

    it 'keeps the owner on the ledger row of a code run, and writes the row of a failed run' do
      sandbox = FakeSandbox.new { raise 'the sandbox broke' }
      allow(RubyLLM.config).to receive(:sandbox).and_return(sandbox)
      owner = Chat.create!(model: model_id)
      chat = Chat.create!(model: model_id).with_owner(owner).with_code_execution
      arguments = { 'language' => 'ruby', 'code' => 'p 1' }
      call = RubyLLM::ToolCall.new(id: 'call_run', name: 'run_code', arguments:)
      allow(chat.to_llm.provider).to receive(:complete).and_return(
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }),
        RubyLLM::Message.new(role: :assistant, content: 'done')
      )

      begin
        chat.ask('Run it')
      rescue StandardError
        nil
      end

      row = RubyLLM::ActiveRecord::Usage.find_by(operation: 'code_execution', chat: chat)
      expect(row.status).to eq('failed')
      expect(row.owner).to eq(owner)
      expect(row.server_tool_use['code_execution_seconds']).to be_a(Float)
    end

    it 'keeps a halted turn ended after a reload' do
      stub_const('ConcludeTool', Class.new(RubyLLM::Tool) { def execute = halt('Filed') })
      chat = Chat.create!(model: model_id).with_tools(ConcludeTool)
      call = tool_call(name: 'conclude')
      allow(chat.to_llm.provider).to receive(:complete).and_return(
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call })
      )

      expect(chat.ask('Triage')).to be_halted
      reloaded = Chat.find(chat.id)

      expect(reloaded.messages.last).to be_halted
      expect(reloaded).to be_complete
    end

    it 'runs tools inside around_tool_call' do
      stub_const('TenantTool', Class.new(RubyLLM::Tool) { def execute = Fiber[:spec_tenant].to_s })
      chat = Chat.create!(model: model_id).with_tools(TenantTool).with_tool_options(concurrency: :threads)
      call = tool_call(name: 'tenant')
      allow(chat.to_llm.provider).to receive(:complete).and_return(
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }),
        RubyLLM::Message.new(role: :assistant, content: 'Finished')
      )

      in_tenant = lambda do |_call, &run|
        Fiber[:spec_tenant] = 'acme'
        run.call
      end

      expect(chat.around_tool_call(&in_tenant)).to eq(chat)
      chat.ask('Use the tool')

      expect(chat.messages.find_by(role: 'tool').content).to eq('acme')
    end

    it 'saves what an around_tool_call block that does not run the tool returns' do
      stub_const('TenantTool', Class.new(RubyLLM::Tool) { def execute = raise('ran') })
      chat = Chat.create!(model: model_id).with_tools(TenantTool)
      call = tool_call(name: 'tenant')
      allow(chat.to_llm.provider).to receive(:complete).and_return(
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }),
        RubyLLM::Message.new(role: :assistant, content: 'Finished')
      )
      results = []
      chat.after_tool_result { |result| results << result }

      chat.around_tool_call { |tool_call, &_run| { error: "No #{tool_call.name} today." } }
      chat.ask('Use the tool')

      expect(Chat.find(chat.id).messages.find_by(role: 'tool').content).to eq({ error: 'No tenant today.' }.to_json)
      expect(results).to eq([{ error: 'No tenant today.' }])
    end

    it 'defers tools registered with defer: true' do
      stub_const('DeferredTool', Class.new(RubyLLM::Tool) { def execute = 'done' })
      chat = Chat.create!(model: model_id).with_tools(DeferredTool, defer: true)

      expect(chat.deferred_tools.keys).to eq([:deferred])
    end

    it 'persists completions added out of band' do
      chat = Chat.create!(model: model_id)
      response = RubyLLM::Message.new(role: :assistant, content: 'Batch response')

      expect(chat.add_completion(response)).to be(response)
      expect(chat.messages.reload.last.content).to eq('Batch response')
    end

    it 'still enumerates persisted messages while deprecated' do
      chat = Chat.create!(model: model_id)
      chat.add_message(role: :user, content: 'First')
      chat.add_message(role: :assistant, content: 'Second')
      allow(RubyLLM.deprecator).to receive(:deprecate)

      expect(chat.each).to be_an(Enumerator)
      expect(chat.map(&:content)).to eq(%w[First Second])
      expect(chat.count).to eq(2)
      expect(RubyLLM.deprecator).to have_received(:deprecate)
        .with('Enumerable on Chat', replacement: 'Chat#to_llm.messages', removal: '3.0').exactly(3).times
    end

    it 'keeps as_json on the record while Enumerable is deprecated' do
      chat = Chat.create!(model: model_id)
      chat.add_message(role: :user, content: 'First')
      allow(RubyLLM.deprecator).to receive(:deprecate)

      expect(chat.as_json).to include('id' => chat.id)
      expect(RubyLLM.deprecator).not_to have_received(:deprecate)
    end

    it 'classifies every method defined on Chat' do
      integration_methods = %i[
        approval_pending? computer_call? denied_tool_call_ids close_unfinished_tool_calls compacting? continue_turn
        fallback_errors message_queue= prepare_message raise_if_pending_tool_calls!
        raise_if_prompt_attachments! run= run_around_join take_queued_messages tool_call_state= tool_prefs
        add_usage_entry usage_entries usage_entries= agent_class agent_class= running_agent scoped_callbacks
      ]
      left_to_the_application = %i[owner]

      missing_methods = RubyLLM::Chat.public_instance_methods(false) - Chat.public_instance_methods

      expect(missing_methods).to match_array(integration_methods + left_to_the_application)
    end
  end

  describe '#complete failure handling' do
    it 'destroys the blank assistant message and re-raises' do
      chat = Chat.create!(model: model_id)
      allow(chat.to_llm).to receive(:complete).and_raise(RubyLLM::ServerError.new('boom'))
      allow(RubyLLM.logger).to receive(:warn)
      chat.send(:persist_new_message)
      blank = chat.instance_variable_get(:@message)

      expect { chat.complete }.to raise_error(RubyLLM::ServerError)
      expect(Message.find_by(id: blank.id)).to be_nil
      expect(RubyLLM.logger).to have_received(:warn).with(/API call failed/)
    end

    it 'destroys the blank assistant message when the chat is cancelled' do
      chat = Chat.create!(model: model_id)
      allow(chat.to_llm).to receive(:complete).and_raise(RubyLLM::CancelledError.new('stopped'))
      allow(RubyLLM.logger).to receive(:warn)
      chat.send(:persist_new_message)
      blank = chat.instance_variable_get(:@message)

      expect { chat.complete }.to raise_error(RubyLLM::CancelledError)
      expect(Message.find_by(id: blank.id)).to be_nil
      expect(RubyLLM.logger).to have_received(:warn).with(/chat cancelled/)
    end

    it 'destroys the blank assistant message when a configuration error stops the request' do
      chat = Chat.create!(model: model_id).ask_later('Hello')
      allow(chat.to_llm.provider).to receive(:complete)
        .and_raise(RubyLLM::ConfigurationError, 'bedrock_credential_provider must respond to #credentials')
      allow(RubyLLM.logger).to receive(:warn)

      expect { chat.complete { |_chunk| nil } }.to raise_error(RubyLLM::ConfigurationError)
      expect(chat.messages.reload.pluck(:role)).to eq(['user'])
      expect(RubyLLM.logger).to have_received(:warn).with(/API call failed/)
    end

    it 'raises a configuration error that stops the chat from being built' do
      chat = Chat.find(Chat.create!(model: model_id).ask_later('Hello').id)
      allow(RubyLLM).to receive(:chat).and_raise(RubyLLM::ConfigurationError, 'Missing API key')

      expect { chat.complete }.to raise_error(RubyLLM::ConfigurationError, 'Missing API key')
      expect(chat.messages.reload.pluck(:role)).to eq(['user'])
    end

    it 'raises a missing streaming gem instead of falling back' do
      chat = Chat.create!(model: model_for(:bedrock), provider: 'bedrock').ask_later('Hello')
      chat.to_llm.with_fallbacks(RubyLLM::Fallback.new(id: model_for(:anthropic), provider: :anthropic))
      allow(RubyLLM::Protocols::Converse).to receive(:new).and_wrap_original do |original, *args|
        original.call(*args).tap do |protocol|
          allow(protocol).to receive(:require).with('aws-eventstream').and_raise(LoadError)
        end
      end
      allow(RubyLLM.logger).to receive(:warn)
      fallbacks = []
      chat.before_fallback { |fallback| fallbacks << fallback }

      expect { chat.complete { |_chunk| nil } }.to raise_error(RubyLLM::Error, /aws-eventstream gem is required/)
      expect(fallbacks).to be_empty
      expect(RubyLLM.logger).not_to have_received(:warn).with(/skipped fallback/)
      expect(chat.messages.reload.pluck(:role)).to eq(['user'])
    end

    it 'destroys the blank assistant message when the streaming block raises' do
      chat = Chat.create!(model: model_id)
      allow(chat.to_llm.provider).to receive(:complete) do |*, **, &block|
        block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Hi'))
      end
      allow(RubyLLM.logger).to receive(:warn)

      expect { chat.ask('Hello') { raise ArgumentError, 'broken block' } }
        .to raise_error(ArgumentError, 'broken block')
      expect(chat.messages.reload.pluck(:role)).to eq(['user'])
      expect(RubyLLM.logger).to have_received(:warn).with(/streaming block failed/)
    end

    %i[generate step complete].each do |verb|
      it "destroys the blank assistant message when the block given to #{verb} raises" do
        chat = Chat.create!(model: model_id).ask_later('Hello')
        streamed = nil
        allow(chat.to_llm.provider).to receive(:complete) do |*, **, &block|
          block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Hi'))
        end
        allow(RubyLLM.logger).to receive(:warn)

        expect do
          chat.public_send(verb) do |chunk|
            streamed = chunk.message
            raise ArgumentError, 'broken block'
          end
        end.to raise_error(ArgumentError, 'broken block')
        expect(streamed).to be_a(Message)
        expect(chat.messages.reload.pluck(:role)).to eq(['user'])
      end
    end
  end

  describe 'a tool that raises' do
    let(:notes) { [] }
    let(:requests) { [] }

    def note_tool(notes)
      Class.new(RubyLLM::Tool) do
        def self.name = 'CreateNote'

        description 'Creates a note'
        define_method(:execute) { (notes << :created) && 'Note 1' }
      end
    end

    def lookup_tool(&failure)
      Class.new(RubyLLM::Tool) do
        def self.name = 'LookUpOrder'

        description 'Looks up an order'
        define_method(:execute) { raise Faraday::ConnectionFailed, 'ERP unreachable' }
        rescue_from(Faraday::ConnectionFailed, &failure) if failure
      end
    end

    def unfinished = { error: 'The tool call did not finish.' }.to_json

    def round(*names)
      calls = names.map { |name| RubyLLM::ToolCall.new(id: "call_#{SecureRandom.hex(4)}", name:) }
      RubyLLM::Message.new(role: :assistant, content: '', tool_calls: calls.index_by(&:id),
                           input_tokens: 1, output_tokens: 1)
    end

    def replying(chat, *responses)
      allow(chat.to_llm.provider).to receive(:complete) do |messages, **|
        requests << messages.map { |message| [message.role, message.content] }
        responses.shift || RubyLLM::Message.new(role: :assistant, content: 'Done', input_tokens: 1, output_tokens: 1)
      end
      chat
    end

    it 'keeps the finished results of its round, so a tool that already acted does not run again' do
      chat = Chat.create!(model: model_id).with_tools(note_tool(notes), lookup_tool)
      replying(chat, round('create_note', 'look_up_order'))

      expect { chat.ask('Write a note and check order 42') }
        .to raise_error(Faraday::ConnectionFailed, 'ERP unreachable')
      expect(chat.messages.reload.pluck(:role, :content)).to eq(
        [['user', 'Write a note and check order 42'], ['assistant', ''], ['tool', 'Note 1'],
         ['tool', unfinished]]
      )

      resumed = replying(Chat.find(chat.id).with_tools(note_tool(notes), lookup_tool))
      expect(resumed.complete.content).to eq('Done')
      expect(notes).to eq([:created])
      expect(requests.last.last(2)).to eq([[:tool, 'Note 1'], [:tool, unfinished]])
    end

    it 'closes the calls of its round that never started' do
      chat = Chat.create!(model: model_id).with_tools(note_tool(notes), lookup_tool)
      replying(chat, round('look_up_order', 'create_note'))

      expect { chat.ask('Check order 42 and write a note') }.to raise_error(Faraday::ConnectionFailed)

      expect(notes).to be_empty
      expect(chat.messages.reload.where(role: :tool).pluck(:content))
        .to eq([unfinished] * 2)
      expect(replying(Chat.find(chat.id)).ask('Go on').content).to eq('Done')
    end

    it 'closes a call that raises once its question is answered, so the answer does not run it again' do
      runs = []
      booking = Class.new(RubyLLM::Tool) do
        def self.name = 'BookSeat'

        description 'Books a seat'
        define_method(:execute) do
          seat = ask('Window or aisle?', choices: %w[window aisle])
          runs << seat
          raise Faraday::ConnectionFailed, 'Booking system unreachable'
        end
      end
      chat = replying(Chat.create!(model: model_id).with_tools(booking), round('book_seat'))
      chat.ask('Book me a seat')
      chat.answer(chat.pending_questions.sole, 'window')

      expect { chat.complete }.to raise_error(Faraday::ConnectionFailed)
      expect(chat.messages.reload.where(role: :tool).pluck(:content)).to eq([unfinished])
      tool_calls = RubyLLM::ActiveRecord::ToolCall.where(message_type: 'Message', message_id: chat.messages.select(:id))
      expect(tool_calls.sole).not_to be_paused

      resumed = replying(Chat.find(chat.id).with_tools(booking))
      expect(resumed.complete.content).to eq('Done')
      expect(runs).to eq(['window'])
    end

    it 'lets the model answer in text after a forced tool call raised' do
      chat = Chat.create!(model: model_id).with_tools(note_tool(notes), lookup_tool)
                 .with_tool_options(choice: :required)
      responses = [round('look_up_order')]
      choices = []
      allow(chat.to_llm.provider).to receive(:complete) do
        choices << chat.to_llm.tool_prefs[:choice]
        responses.shift || RubyLLM::Message.new(role: :assistant, content: 'Done', input_tokens: 1, output_tokens: 1)
      end

      expect { chat.ask('Check order 42') }.to raise_error(Faraday::ConnectionFailed)
      expect(chat.complete.content).to eq('Done')
      expect(choices).to eq([:required, nil])
    end

    it 'keeps a tool choice of none after a tool call raised' do
      chat = replying(Chat.create!(model: model_id).with_tools(lookup_tool).with_tool_options(choice: :none),
                      round('look_up_order'))

      expect { chat.ask('Check order 42') }.to raise_error(Faraday::ConnectionFailed)
      expect(chat.to_llm.tool_prefs[:choice]).to eq(:none)
    end

    it 'leaves a round alone when the tool rescues the error into its result' do
      lookup = lookup_tool { |error| "Lookup failed: #{error.message}" }
      chat = replying(Chat.create!(model: model_id).with_tools(note_tool(notes), lookup),
                      round('create_note', 'look_up_order'))

      expect(chat.ask('Write a note and check order 42').content).to eq('Done')
      expect(chat.messages.reload.where(role: :tool).pluck(:content))
        .to eq(['Note 1', 'Lookup failed: ERP unreachable'])
    end
  end

  describe 'tool calls left without a result after a failure' do
    it 'closes the calls of a trailing tool-call message as unfinished' do
      call = tool_call
      chat = Chat.create!(model: model_id)
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }))

      chat.send(:cleanup_after_failure, RubyLLM::Error.new('Failed'))

      expect(chat.messages.reload.pluck(:role)).to eq(%w[assistant tool])
      expect(RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: call.id).result.content)
        .to eq({ error: 'The tool call did not finish.' }.to_json)
    end

    it 'keeps the finished results of a round and closes the rest as unfinished' do
      answered = tool_call(name: 'answered')
      unanswered = tool_call(name: 'unanswered')
      chat = Chat.create!(model: model_id)
      chat.add_message(
        RubyLLM::Message.new(
          role: :assistant, content: '',
          tool_calls: { answered.id => answered, unanswered.id => unanswered }
        )
      )
      chat.add_message(RubyLLM::Message.new(role: :tool, content: 'done', tool_call_id: answered.id))

      chat.send(:cleanup_after_failure, RubyLLM::Error.new('Failed'))

      expect(chat.messages.reload.pluck(:role, :content)).to eq(
        [['assistant', ''], %w[tool done], ['tool', { error: 'The tool call did not finish.' }.to_json]]
      )
      expect(chat.to_llm.complete?).to be(false)
    end

    it 'leaves a call that waits for approval pending' do
      approve = Class.new(RubyLLM::Tool) do
        requires_approval
        define_method(:name) { 'charge_card' }
        define_method(:execute) { 'charged' }
      end
      call = tool_call(name: 'charge_card')
      chat = Chat.create!(model: model_id).with_tools(approve)
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }))

      chat.send(:cleanup_after_failure, RubyLLM::Error.new('Failed'))

      expect(chat.messages.reload.pluck(:role)).to eq(['assistant'])
      expect(chat.pending_questions.sole).to be_approval
    end

    it 'keeps a trailing tool call paused on an MCP task' do
      call = tool_call
      chat = Chat.create!(model: model_id)
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }))
      state = { 'task' => { 'taskId' => 'task-1', 'status' => 'working' } }
      RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: call.id).update!(mcp_state: state)

      chat.send(:cleanup_after_failure, RubyLLM::Error.new('Failed'))

      expect(chat.messages.reload.count).to eq(1)
      expect(RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: call.id).mcp_state).to eq(state)
    end

    it 'keeps a round with a tool call paused on an MCP task' do
      answered = tool_call(name: 'answered')
      paused = tool_call(name: 'paused')
      chat = Chat.create!(model: model_id)
      chat.add_message(
        RubyLLM::Message.new(
          role: :assistant, content: '',
          tool_calls: { answered.id => answered, paused.id => paused }
        )
      )
      chat.add_message(RubyLLM::Message.new(role: :tool, content: 'done', tool_call_id: answered.id))
      state = { 'task' => { 'taskId' => 'task-1', 'status' => 'working' } }
      RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: paused.id).update!(mcp_state: state)

      chat.send(:cleanup_after_failure, RubyLLM::Error.new('Failed'))

      expect(chat.messages.reload.count).to eq(2)
      expect(RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: paused.id).mcp_state).to eq(state)
    end

    it 'keeps a completed round' do
      call = tool_call
      chat = Chat.create!(model: model_id)
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }))
      chat.add_message(RubyLLM::Message.new(role: :tool, content: 'done', tool_call_id: call.id))

      chat.send(:cleanup_after_failure, RubyLLM::Error.new('Failed'))

      expect(chat.messages.reload.count).to eq(2)
    end

    it 'leaves a plain conversation alone' do
      chat = Chat.create!(model: model_id)
      chat.add_message(role: :user, content: 'hello')

      chat.send(:cleanup_after_failure, RubyLLM::Error.new('Failed'))

      expect(chat.messages.reload.count).to eq(1)
    end
  end

  describe 'tool call decisions' do
    def charging(runs)
      charge = Class.new(RubyLLM::Tool) do
        requires_approval
        define_method(:name) { 'charge_card' }
        define_method(:execute) { runs << :charged }
      end
      call = tool_call(name: 'charge_card')
      chat = Chat.create!(model: model_id).with_tools(charge)
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }))
      [chat, call]
    end

    it 'records a decline as a denial' do
      chat, call = charging([])

      expect(chat.decline(call.id)).to eq(chat)
      expect(RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: call.id).approval).to eq('denied')
    end

    it 'keeps an approval that a later decline would change' do
      runs = []
      chat, call = charging(runs)

      chat.approve(call.id)
      chat.decline(call.id)
      chat.run_tools

      expect(runs).to eq([:charged])
    end

    it 'accepts a RubyLLM::ToolCall value' do
      call = tool_call
      chat = Chat.create!(model: model_id)
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }))

      chat.approve(call)

      expect(RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: call.id).approval).to eq('approved')
    end

    it 'rejects an unknown tool call' do
      chat = Chat.create!(model: model_id)

      expect { chat.approve('call_missing') }.to raise_error(ArgumentError, /Unknown tool call: "call_missing"/)
    end
  end

  describe 'persistence callbacks' do
    ['', " \n"].each do |content|
      it "keeps a completed tool result with #{content.inspect} content after reloading" do
        stub_const('EmptyResultTool', Class.new(RubyLLM::Tool) do
          define_method(:execute) { content }
        end)
        call = tool_call(name: 'empty_result')
        chat = Chat.create!(model: model_id).with_tools(EmptyResultTool)
        allow(chat.to_llm.provider).to receive(:complete).and_return(
          RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }),
          RubyLLM::Message.new(role: :assistant, content: 'Nothing found')
        )

        chat.ask('Look for open orders')

        messages = Chat.find(chat.id).to_llm.messages
        expect(messages.map(&:role)).to eq(%i[user assistant tool assistant])
        id = messages[1].tool_calls.keys.first
        expect(messages[2]).to have_attributes(content: content, tool_call_id: id)
        expect(RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: id).result.content).to eq(content)
      end
    end

    it 'replaces a blank placeholder assistant message on the next round' do
      chat = Chat.create!(model: model_id)
      chat.send(:persist_new_message)
      first = chat.instance_variable_get(:@message)

      chat.send(:persist_new_message)

      expect(Message.find_by(id: first.id)).to be_nil
      expect(chat.messages.reload.count).to eq(1)
    end

    it 'keeps a placeholder that already carries tool calls' do
      call = tool_call
      chat = Chat.create!(model: model_id)
      chat.send(:persist_new_message)
      placeholder = chat.instance_variable_get(:@message)
      chat.send(:persist_tool_calls, [call], message_record: placeholder)

      chat.send(:persist_new_message)

      expect(Message.find_by(id: placeholder.id)).to be_present
    end

    it 'keeps a placeholder that already carries attachments' do
      chat = Chat.create!(model: model_id)
      chat.send(:persist_new_message)
      placeholder = chat.instance_variable_get(:@message)
      placeholder.attachments.attach(io: StringIO.new('image'), filename: 'cat.png', content_type: 'image/png')

      chat.send(:persist_new_message)

      expect(Message.find_by(id: placeholder.id)).to be_present
    end

    it 'does nothing when the round produced no message' do
      chat = Chat.create!(model: model_id)

      expect { chat.send(:persist_message_completion, nil) }.not_to raise_error
    end

    it 'writes the response and links it to the tool call it answers' do
      call = tool_call
      chat = Chat.create!(model: model_id)
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }))
      chat.send(:persist_new_message)

      chat.send(
        :persist_message_completion,
        RubyLLM::Message.new(
          role: :tool, content: 'done', tool_call_id: call.id,
          thinking: RubyLLM::Thinking.new(text: '', signature: 'sig'),
          citations: [RubyLLM::Citation.new(url: 'https://example.test', source_id: 'file_facts')],
          finish_reason: 'stop'
        )
      )

      record = chat.instance_variable_get(:@message)
      expect(record.content).to eq('done')
      expect(record.reload.to_llm.thinking.text).to eq('')
      expect(record.thinking_signature).to eq('sig')
      expect(record.finish_reason).to eq(:stop)
      expect(record.citations.first.url).to eq('https://example.test')
      expect(record.to_llm.citations.first.source_id).to eq('file_facts')
      expect(RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: call.id).result).to eq(record)
    end

    it 'skips attributes the message table does not carry' do
      chat = Chat.create!(model: model_id)
      allow(Message).to receive(:column_names).and_return(%w[role content])

      attributes = chat.send(:message_attributes, RubyLLM::Message.new(role: :assistant, content: 'hi'))

      expect(attributes).to eq(role: :assistant, content: 'hi')
    end

    it 'round-trips server tool calls and raw content through the row' do
      raw_block = { 'type' => 'server_tool_use', 'id' => 'srvtoolu_1', 'name' => 'web_search',
                    'input' => { 'query' => 'ruby' } }
      chat = Chat.create!(model: model_id)
      chat.send(:persist_new_message)

      chat.send(
        :persist_message_completion,
        RubyLLM::Message.new(
          role: :assistant, content: 'Found it.',
          server_tool_calls: [RubyLLM::ServerToolCall.new(type: 'server_tool_use', name: 'web_search',
                                                          id: 'srvtoolu_1', input: { 'query' => 'ruby' },
                                                          raw: raw_block)],
          raw_content: [raw_block, { 'type' => 'text', 'text' => 'Found it.' }],
          finish_reason: 'end_turn'
        )
      )

      record = chat.instance_variable_get(:@message)
      restored = record.to_llm
      expect(restored.server_tool_calls.first.type).to eq('server_tool_use')
      expect(restored.server_tool_calls.first.input).to eq('query' => 'ruby')
      expect(restored.server_tool_calls.first.raw).to eq(raw_block)
      expect(restored.raw_content.length).to eq(2)
    end

    it 'restores the sources of a web search and replays them from the row' do
      sources = [{ 'type' => 'url', 'url' => 'https://www.ruby-lang.org/en/downloads/' }]
      item = { 'type' => 'web_search_call', 'id' => 'ws_1', 'status' => 'completed',
               'action' => { 'type' => 'search', 'query' => 'ruby', 'sources' => sources } }
      chat = Chat.create!(model: model_id)
      chat.send(:persist_new_message)

      chat.send(
        :persist_message_completion,
        RubyLLM::Message.new(
          role: :assistant, content: 'Found it.',
          server_tool_calls: [RubyLLM::ServerToolCall.new(type: 'web_search_call', id: 'ws_1',
                                                          input: item['action'], result: sources, raw: item)],
          raw_content: [item],
          finish_reason: 'stop'
        )
      )

      restored = chat.instance_variable_get(:@message).reload.to_llm
      expect(restored.server_tool_calls.first.result).to eq(sources)
      expect(restored.raw_content).to eq([item])
    end

    it 'round-trips the phase of an answer through the row' do
      chat = Chat.create!(model: model_id)
      chat.send(:persist_new_message)

      chat.send(:persist_message_completion,
                RubyLLM::Message.new(role: :assistant, content: 'Done.', phase: 'final_answer'))

      record = chat.instance_variable_get(:@message)
      expect(record.reload.phase).to eq('final_answer')
      expect(record.to_llm.phase).to eq('final_answer')
    end
  end

  describe 'tool call approval read back from the row' do
    def parked_chat_with(approval)
      call = tool_call
      chat = Chat.create!(model: model_id)
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }))
      RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: call.id).update!(approval: approval) if approval
      [chat, call]
    end

    it 'reads an approval, a denial, and no decision at all' do
      chat, call = parked_chat_with('approved')
      expect(chat.send(:persisted_tool_call_approval, call)).to be(true)

      chat, call = parked_chat_with('denied')
      expect(chat.send(:persisted_tool_call_approval, call)).to be(false)

      chat, call = parked_chat_with(nil)
      expect(chat.send(:persisted_tool_call_approval, call)).to be_nil
    end

    it 'is nil for a tool call this chat never made' do
      chat = Chat.create!(model: model_id)

      expect(chat.send(:persisted_tool_call_approval, tool_call)).to be_nil
    end
  end

  describe '#eager_load_messages' do
    def chat_with_attachments(messages:, attachments:)
      chat = Chat.create!(model: model_id)
      messages.times do |index|
        message = chat.messages.create!(role: 'user', content: "message #{index}")
        message.attachments.attach(Array.new(attachments) do |slot|
          ActiveStorage::Blob.create_and_upload!(
            io: StringIO.new("content #{index}-#{slot}"),
            filename: "file#{index}-#{slot}.txt",
            content_type: 'text/plain'
          )
        end)
      end
      chat
    end

    def downloads
      count = 0
      subscriber = ActiveSupport::Notifications.subscribe(/\Aservice_(streaming_)?download\.active_storage\z/) do
        count += 1
      end
      yield
      count
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    it 'rebuilds and inspects a transcript without downloading its files' do
      chat = chat_with_attachments(messages: 2, attachments: 2)

      count = downloads do
        loaded = Chat.find(chat.id)
        loaded.to_llm.messages.each(&:inspect)
        loaded.waiting? && loaded.pending_questions.any?(&:approval?)
      end

      expect(count).to eq(0)
    end

    it 'downloads each file once, when a request needs its bytes' do
      llm_chat = Chat.find(chat_with_attachments(messages: 2, attachments: 2).id).to_llm

      expect(downloads { 2.times { llm_chat.render } }).to eq(4)
      expect(llm_chat.messages.flat_map(&:attachments).map(&:content)).to eq(['content 0-0', 'content 0-1',
                                                                              'content 1-0', 'content 1-1'])
    end

    it 'falls back to a plain list for an association without a class' do
      chat = Chat.create!(model: model_id)
      allow(chat).to receive(:messages_association).and_return([])

      expect(chat.send(:eager_load_messages)).to eq([])
    end

    it 'loads the attachments and their blobs once for the whole transcript' do
      chat = chat_with_attachments(messages: 3, attachments: 3)

      queries = QueryHelpers.matching(/active_storage_attachments|active_storage_blobs/) { Chat.find(chat.id).to_llm }

      expect(queries.size).to eq(2)
    end

    it 'reads preloaded rows without building a proxy per message' do
      chat = Chat.create!(model: model_id)
      call_ids = Array.new(4) { "call_#{SecureRandom.hex(8)}" }
      call_ids.each_with_index do |call_id, index|
        chat.messages.create!(role: 'user', content: "question #{index}")
        answer = chat.messages.create!(role: 'assistant', content: "answer #{index}")
        answer.ruby_llm_tool_calls.create!(tool_call_id: call_id, name: 'lookup')
        chat.ruby_llm_usages.create!(message: answer, operation: 'chat', provider: 'openai', model: model_id,
                                     status: 'succeeded', input_tokens: 3, output_tokens: 5)
      end
      loaded = Chat.find(chat.id)
      allow(ActiveRecord::Associations::CollectionProxy).to receive(:create).and_call_original

      llm_chat = loaded.to_llm

      expect(ActiveRecord::Associations::CollectionProxy).to have_received(:create).at_most(2).times
      expect(llm_chat.messages.map { |message| message.tokens.output }).to eq([nil, 5] * 4)
      expect(llm_chat.messages.last.tool_calls.keys).to eq([call_ids.last])
      expect(llm_chat.usage_entries.map { |entry| entry.message.content }).to eq(Array.new(4) { "answer #{_1}" })
    end

    it 'checks for attachments once for a transcript that has none' do
      chat = Chat.create!(model: model_id)
      10.times { |index| chat.messages.create!(role: 'user', content: "message #{index}") }

      queries = QueryHelpers.matching(/active_storage_attachments|active_storage_blobs/) { Chat.find(chat.id).to_llm }

      expect(queries.size).to eq(1)
    end
  end

  describe '#link_usage_entries' do
    it 'ignores entries the chat never recorded' do
      chat = Chat.create!(model: model_id)
      chat.send(:persist_new_message)
      message = RubyLLM::Message.new(role: :assistant, content: 'hi')

      expect { chat.send(:link_usage_entries, message) }.not_to raise_error
    end
  end

  describe '#cancelled?' do
    it 'reads the row when no chat has been built' do
      chat = Chat.create!(model: model_id)
      Chat.where(id: chat.id).update_all(cancelled: true)

      expect(Chat.find(chat.id)).to be_cancelled
    end
  end

  describe '#with_context before the chat is built' do
    it 'records the context before the chat is built' do
      chat = Chat.create!(model: model_id)
      context = RubyLLM.context { |config| config.request_timeout = 7 }

      chat.with_context(context)

      expect(chat.to_llm.provider.config.request_timeout).to eq(7)
    end
  end
end
