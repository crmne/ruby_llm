# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::Batch do # rubocop:disable RSpec/SpecFilePathFormat
  include_context 'with configured RubyLLM'

  let(:model) { 'claude-haiku-4-5' }

  it 'uses the record itself as the Rails persistence adapter' do
    expect(RubyLLM.config.batch_store).to eq(RubyLLM::ActiveRecord::Batch)
    expect(RubyLLM::ActiveRecord.const_defined?(:BatchStore, false)).to be(false)
  end

  # rubocop:disable-next RSpec/AnyInstance
  def stub_anthropic_batch(create:, find:, results:)
    allow_any_instance_of(RubyLLM::Providers::Anthropic).to receive(:create_batch).and_return(create)
    allow_any_instance_of(RubyLLM::Providers::Anthropic).to receive(:find_batch).and_return(find)
    allow_any_instance_of(RubyLLM::Providers::Anthropic).to receive(:batch_results).and_return(results)
  end

  def answer(content)
    RubyLLM::Message.new(role: :assistant, content: content, input_tokens: 5, output_tokens: 1, model: model)
  end

  it 'submits, persists the batch and its chats, and routes answers home' do
    chats = [
      Chat.create!(model: model).ask_later('What is 2 + 2? Just the number.'),
      Chat.create!(model: model).ask_later('Name the largest planet. One word.')
    ]
    stub_anthropic_batch(
      create: { id: 'msgbatch_1', raw_status: 'in_progress', completed: false },
      find: { id: 'msgbatch_1', raw_status: 'ended', completed: true },
      results: [[0, answer('4')], [1, answer('Jupiter')]]
    )

    batch = RubyLLM.batch(chats)

    expect(batch.id).to eq('msgbatch_1')
    record = RubyLLM::ActiveRecord::Batch.find_by!(provider_batch_id: batch.id)
    expect(record.provider).to eq('anthropic')
    expect(record.chat_ids).to eq(chats.map(&:id))
    expect(record.chats).to eq(chats)

    # Poll from a fresh record, the way a job in another process would.
    polled = described_class.find(batch.id).refresh
    expect(polled).to be_complete
    expect(polled.status).to eq(:succeeded)
    expect(polled.raw_status).to eq('ended')

    polled.messages

    expect(chats.first.messages.reload.pluck(:role)).to eq(%w[user assistant])
    expect(chats.first.messages.last.content).to eq('4')
    expect(chats.first.messages.last.tokens.input).to eq(5)
    expect(chats.second.messages.reload.last.content).to eq('Jupiter')
  end

  it 'records a slot it could not read once, however many pollers collect it' do
    chat = Chat.create!(model: model).ask_later('Hi')
    tokens = RubyLLM::Tokens.new(input: 70, output: 80)
    stub_anthropic_batch(
      create: { id: 'msgbatch_failed', raw_status: 'in_progress', completed: false },
      find: { id: 'msgbatch_failed', raw_status: 'ended', completed: true },
      results: [[0, nil, :failed, { tokens:, model: }]]
    )

    batch = RubyLLM.batch(chat)
    2.times { described_class.find(batch.id).messages }

    expect(chat.ruby_llm_usages.reload.sole).to have_attributes(status: 'failed', input_tokens: 70, output_tokens: 80)
    expect(chat.messages.reload.pluck(:role)).to eq(%w[user])
  end

  it 'submits a chat loaded through its agent and routes the answer home' do
    agent = Class.new(RubyLLM::Agent) do
      chat_class 'Chat'
      model 'claude-haiku-4-5'
      instructions 'Answer with one word.'
    end
    record = agent.create!
    record.ask_later('Name the largest planet.')
    stub_anthropic_batch(
      create: { id: 'msgbatch_agent', raw_status: 'in_progress', completed: false },
      find: { id: 'msgbatch_agent', raw_status: 'ended', completed: true },
      results: [[0, answer('Jupiter')]]
    )

    batch = RubyLLM.batch(agent.find(record.id))
    described_class.find(batch.id).messages

    expect(record.messages.reload.where(role: 'assistant').sole.content).to eq('Jupiter')
  end

  it 'persists a reported batch invoice through refresh and fresh Batch.find calls' do
    chat = Chat.create!(model: model).ask_later('What is 2 + 2?')
    stub_anthropic_batch(
      create: { id: 'batch_invoice', raw_status: 'in_progress', completed: false,
                reported_cost: RubyLLM::Cost.from_h({ total: 0 }) },
      find: { id: 'batch_invoice', raw_status: 'ended', completed: true,
              reported_cost: RubyLLM::Cost.from_h({ total: 0.001 }) },
      results: [[0, answer('4')]]
    )
    batch = RubyLLM.batch(chat)
    pending = described_class.find(batch.id)
    expect(pending.reported_cost.total).to eq(0)
    expect(pending.cost.total).to be_nil

    pending.refresh
    restored = described_class.find(batch.id)
    expect(restored.reported_cost.total).to eq(0.001)
    expect(restored.cost.total).to eq(0.001)
    expect(RubyLLM::ActiveRecord::Batch.find_by!(provider_batch_id: batch.id).reported_cost)
      .to eq('total' => 0.001)
    stale = described_class.new(provider: RubyLLM::Providers::Anthropic.new(RubyLLM.config),
                                id: batch.id, raw_status: 'ended', completed: true)
    RubyLLM::ActiveRecord::Batch.sync(stale)
    expect(described_class.find(batch.id).reported_cost.total).to eq(0.001)
  end

  it 'is idempotent: re-collecting never appends an answer twice' do
    chat = Chat.create!(model: model).ask_later('What is 2 + 2?')
    stub_anthropic_batch(
      create: { id: 'msgbatch_2', raw_status: 'in_progress', completed: false },
      find: { id: 'msgbatch_2', raw_status: 'ended', completed: true },
      results: [[0, answer('4')]]
    )
    batch = RubyLLM.batch([chat])

    described_class.find(batch.id).refresh.messages # first poll
    described_class.find(batch.id).messages # retry: a fresh record re-collects

    expect(chat.messages.reload.where(role: 'assistant').count).to eq(1)
  end

  it 'does not answer a later turn with an answer it already delivered' do
    chat = Chat.create!(model: model).ask_later('What is 2 + 2?')
    stub_anthropic_batch(
      create: { id: 'msgbatch_4', raw_status: 'in_progress', completed: false },
      find: { id: 'msgbatch_4', raw_status: 'ended', completed: true },
      results: [[0, answer('4')]]
    )
    batch = RubyLLM.batch([chat])
    described_class.find(batch.id).refresh.messages
    Chat.find(chat.id).ask_later('And 3 + 3?')

    retried = described_class.find(batch.id)

    expect(retried.messages.map(&:content)).to eq(['4'])
    expect(retried.cost.total).to be_positive
    expect(chat.messages.reload.pluck(:role)).to eq(%w[user assistant user])
    expect(RubyLLM::ActiveRecord::Usage.where(chat: chat).count).to eq(1)
  end

  it 'delivers the rest of a batch to chats that have not been answered yet' do
    chats = [
      Chat.create!(model: model).ask_later('First question.'),
      Chat.create!(model: model).ask_later('Second question.')
    ]
    stub_anthropic_batch(
      create: { id: 'msgbatch_5', raw_status: 'in_progress', completed: false },
      find: { id: 'msgbatch_5', raw_status: 'in_progress', completed: false },
      results: [[0, answer('first')]]
    )
    batch = RubyLLM.batch(chats)
    described_class.find(batch.id).messages
    Chat.find(chats.first.id).ask_later('A follow-up.')
    stub_anthropic_batch(
      create: nil,
      find: { id: 'msgbatch_5', raw_status: 'ended', completed: true },
      results: [[0, answer('first')], [1, answer('second')]]
    )

    described_class.find(batch.id).refresh.messages

    expect(chats.first.messages.reload.pluck(:role)).to eq(%w[user assistant user])
    expect(chats.second.messages.reload.pluck(:content)).to eq(['Second question.', 'second'])
  end

  it 'keeps answers aligned when a chat was deleted before collection' do
    chats = [
      Chat.create!(model: model).ask_later('First question.'),
      Chat.create!(model: model).ask_later('Second question.')
    ]
    stub_anthropic_batch(
      create: { id: 'msgbatch_3', raw_status: 'in_progress', completed: false },
      find: { id: 'msgbatch_3', raw_status: 'ended', completed: true },
      results: [[0, answer('first')], [1, answer('second')]]
    )
    batch = RubyLLM.batch(chats)

    chats.first.destroy! # gone by the time the job polls

    described_class.find(batch.id).messages

    # The survivor gets its own answer, not the deleted chat's.
    expect(chats.second.messages.reload.last.content).to eq('second')
  end

  context 'when pollers overlap' do
    let(:chat) { Chat.create!(model: model).ask_later('What is 2 + 2?') }
    let(:batch_id) { "msgbatch_#{SecureRandom.hex(4)}" }
    let(:batch) do
      stub_anthropic_batch(
        create: { id: batch_id, raw_status: 'in_progress', completed: false },
        find: { id: batch_id, raw_status: 'ended', completed: true },
        results: [[0, answer('4')]]
      )
      RubyLLM.batch([chat])
    end

    it 'adds the answer and its usage once' do
      first, second = Array.new(2) { described_class.find(batch.id).refresh }

      [first, second].each(&:messages)

      expect(chat.messages.reload.pluck(:role)).to eq(%w[user assistant])
      expect(RubyLLM::ActiveRecord::Usage.where(chat:).count).to eq(1)
    end

    it 'reports an answer for a deleted chat once, when the batch completes' do
      batch
      allow(RubyLLM::Accounting::Usage).to receive(:report).and_call_original
      allow_any_instance_of(RubyLLM::Providers::Anthropic).to receive(:find_batch) # rubocop:disable RSpec/AnyInstance
        .and_return(id: batch_id, raw_status: 'in_progress', completed: false)
      allow_any_instance_of(RubyLLM::Providers::Anthropic).to receive(:batch_results) do # rubocop:disable RSpec/AnyInstance
        [[0, answer('4')]]
      end
      chat.destroy!
      polled = described_class.find(batch.id).refresh

      2.times { polled.messages }
      expect(RubyLLM::Accounting::Usage).not_to have_received(:report)

      allow_any_instance_of(RubyLLM::Providers::Anthropic).to receive(:find_batch) # rubocop:disable RSpec/AnyInstance
        .and_return(id: batch_id, raw_status: 'ended', completed: true)
      2.times { polled.refresh.messages }

      expect(RubyLLM::Accounting::Usage).to have_received(:report).once
    end

    it 'bills an answer for a deleted chat once, however many pollers collect it' do
      batch
      allow_any_instance_of(RubyLLM::Providers::Anthropic).to receive(:batch_results) do # rubocop:disable RSpec/AnyInstance
        [[0, answer('4')]]
      end
      chat.destroy!

      expect { 2.times { described_class.find(batch_id).refresh.messages } }
        .to change(RubyLLM::ActiveRecord::Usage, :count).by(1)
      expect(described_class.find(batch_id).messages.map(&:content)).to eq(['4'])
    end

    it 'bills an answer for a deleted chat once when both pollers load before either collects' do
      batch
      allow_any_instance_of(RubyLLM::Providers::Anthropic).to receive(:batch_results) do # rubocop:disable RSpec/AnyInstance
        [[0, answer('4')]]
      end
      chat.destroy!
      pollers = Array.new(2) { described_class.find(batch_id).refresh }

      expect { pollers.each(&:messages) }.to change(RubyLLM::ActiveRecord::Usage, :count).by(1)
    end

    it 'retries rolled-back billing for a deleted chat on the same poller' do
      batch
      allow_any_instance_of(RubyLLM::Providers::Anthropic).to receive(:batch_results) { [[0, answer('4')]] } # rubocop:disable RSpec/AnyInstance
      chat.destroy!
      record = RubyLLM::ActiveRecord::Batch.find_by!(provider_batch_id: batch_id)
      poller = record.to_llm.refresh
      attempts = 0
      allow(record).to receive(:update!).and_wrap_original do |method, **updates|
        raise 'retry' if updates.key?(:chat_ids) && (attempts += 1) == 1

        method.call(**updates)
      end

      expect { expect { poller.messages }.to raise_error('retry') }.not_to change(RubyLLM::ActiveRecord::Usage, :count)
      expect { 2.times { poller.messages } }.to change(RubyLLM::ActiveRecord::Usage, :count).by(1)
    end

    context 'when a default scope hides the chat' do
      let(:hidden_ids) { [] }

      around do |example|
        scopes = Chat.default_scopes
        ids = hidden_ids
        Chat.class_eval { default_scope { where.not(id: ids) } }
        example.run
      ensure
        Chat.default_scopes = scopes
      end

      def collect_while_hidden(results)
        batch
        allow_any_instance_of(RubyLLM::Providers::Anthropic).to receive(:batch_results) { results } # rubocop:disable RSpec/AnyInstance
        hidden_ids << chat.id
        2.times { described_class.find(batch_id).refresh.messages }
      end

      def collect_once_visible
        hidden_ids.clear
        2.times { described_class.find(batch_id).refresh.messages }
      end

      it 'delivers the answer and its usage to the chat once' do
        expect { collect_while_hidden([[0, answer('4')]]) }.to change(RubyLLM::ActiveRecord::Usage, :count).by(1)
        expect(RubyLLM::ActiveRecord::Usage.last).to have_attributes(chat_id: chat.id, status: 'succeeded')
        expect(chat.messages.reload.pluck(:role, :content)).to eq([['user', 'What is 2 + 2?'], %w[assistant 4]])

        expect { collect_once_visible }.not_to change(RubyLLM::ActiveRecord::Usage, :count)
        expect(chat.messages.reload.pluck(:role)).to eq(%w[user assistant])
      end

      it 'records a billed failure for the chat once' do
        failure = [0, nil, :failed, { tokens: RubyLLM::Tokens.new(input: 70), model: }]

        expect { collect_while_hidden([failure]) }.to change(RubyLLM::ActiveRecord::Usage, :count).by(1)
        expect(RubyLLM::ActiveRecord::Usage.last).to have_attributes(chat_id: chat.id, status: 'failed')

        expect { collect_once_visible }.not_to change(RubyLLM::ActiveRecord::Usage, :count)
        expect(chat.messages.reload.pluck(:role)).to eq(['user'])
      end
    end

    it 'counts an answer another poller added as delivered' do
      batch
      record = RubyLLM::ActiveRecord::Batch.find_by!(provider_batch_id: batch_id)
      chat.messages.create!(role: :assistant, content: '4', created_at: 1.minute.from_now)

      expect(record.send(:deliver_once, chat) { raise 'delivered twice' }).to be(true)
    end

    it 'reports that it could not claim a running chat' do
      Chat.where(id: chat.id).update_all(claim_token: 'other', claimed_until: 10.minutes.from_now)

      expect(chat.claiming_delivery { raise 'ran while claimed' }).to be(false)
    end

    context 'when saving the answer fails' do
      def failing_save(method = :save!)
        allow_any_instance_of(Message).to receive(method).and_raise(ActiveRecord::StatementInvalid, 'lost') # rubocop:disable RSpec/AnyInstance
      end

      def restoring_save(method = :save!)
        allow_any_instance_of(Message).to receive(method).and_call_original # rubocop:disable RSpec/AnyInstance
      end

      def usages
        RubyLLM::ActiveRecord::Usage.where(chat:)
      end

      it 'keeps neither the usage nor a blank answer, and the next poll delivers it once' do
        batch
        failing_save

        expect { described_class.find(batch.id).refresh.messages }.to raise_error(ActiveRecord::StatementInvalid)
        expect(usages.count).to eq(0)
        expect(chat.messages.reload.pluck(:role)).to eq(['user'])

        restoring_save
        described_class.find(batch.id).refresh.messages

        expect(usages.count).to eq(1)
        expect(chat.messages.reload.pluck(:role, :content)).to eq([['user', 'What is 2 + 2?'], %w[assistant 4]])
      end

      it 'retries a rolled-back answer on the same poller' do
        poller = described_class.find(batch.id).refresh
        local_chat = poller.chats.first
        attempts = 0
        local_chat.after_message { raise 'retry' if (attempts += 1) == 1 }

        expect { poller.messages }.to raise_error('retry')
        expect(chat.messages.reload.pluck(:role)).to eq(['user'])
        expect(usages.count).to eq(0)

        2.times { poller.messages }
        expect(chat.messages.reload.pluck(:role, :content)).to eq([['user', 'What is 2 + 2?'], %w[assistant 4]])
        expect(local_chat.messages.map(&:content)).to eq(['What is 2 + 2?', '4'])
        expect(usages.count).to eq(1)
        expect(local_chat.usage_entries.size).to eq(1)
      end

      it 'delivers another chat once when a callback polls the batch and raises' do
        other = Chat.create!(model: model).ask_later('Name the largest planet.')
        stub_anthropic_batch(
          create: { id: batch_id, raw_status: 'in_progress', completed: false },
          find: { id: batch_id, raw_status: 'ended', completed: true },
          results: [[0, answer('4')], [1, answer('Jupiter')]]
        )
        poller = described_class.find(RubyLLM.batch([chat, other]).id).refresh
        attempts = 0
        poller.chats.first.after_message do
          next unless (attempts += 1) == 1

          poller.messages
          raise 'retry'
        end

        expect { poller.messages }.to raise_error('retry')
        2.times { poller.messages }

        [chat, other].each do |record|
          expect(record.messages.reload.where(role: :assistant).count).to eq(1)
          expect(RubyLLM::ActiveRecord::Usage.where(chat: record).count).to eq(1)
        end
      end

      it 'undoes the delivery inside a transaction of the caller' do
        batch
        failing_save

        Chat.transaction do
          expect { described_class.find(batch.id).refresh.messages }.to raise_error(ActiveRecord::StatementInvalid)
        end

        expect(usages.count).to eq(0)
      end

      it 'adds one usage row when the placeholder could not be created' do
        batch
        allow_any_instance_of(Chat).to receive(:persist_new_message).and_raise(ActiveRecord::StatementInvalid, 'lost') # rubocop:disable RSpec/AnyInstance

        expect { described_class.find(batch.id).refresh.messages }.to raise_error(ActiveRecord::StatementInvalid)

        allow_any_instance_of(Chat).to receive(:persist_new_message).and_call_original # rubocop:disable RSpec/AnyInstance
        described_class.find(batch.id).refresh.messages

        expect(usages.count).to eq(1)
      end

      it 'keeps the answer when the usage row cannot be written' do
        batch
        allow(RubyLLM.logger).to receive(:warn)
        allow(RubyLLM::ActiveRecord::Usage).to receive(:attributes_for).and_raise(ArgumentError, 'bad row')

        described_class.find(batch.id).refresh.messages

        expect(chat.messages.reload.pluck(:role)).to eq(%w[user assistant])
        expect(RubyLLM.logger).to have_received(:warn).with(/could not record chat usage/)
      end
    end

    it 'leaves the answer for the next poll while the chat is running' do
      batch
      Chat.where(id: chat.id).update_all(claim_token: 'other', claimed_until: 10.minutes.from_now)

      described_class.find(batch.id).refresh.messages
      expect(chat.messages.reload.pluck(:role)).to eq(['user'])

      Chat.where(id: chat.id).update_all(claimed_until: nil)
      described_class.find(batch.id).refresh.messages
      expect(chat.messages.reload.pluck(:role)).to eq(%w[user assistant])
    end
  end
end
