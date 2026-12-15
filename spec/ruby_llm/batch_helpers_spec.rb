# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Batch do
  include_context 'with configured RubyLLM'

  describe '#status' do
    it 'normalizes provider lifecycle statuses' do
      cases = [
        [:anthropic, 'in_progress', false, :pending],
        [:anthropic, 'ended', true, :succeeded],
        [:openai, 'failed', true, :failed],
        [:openai, 'expired', true, :failed],
        [:openai, 'cancelled', true, :cancelled],
        [:gemini, 'JOB_STATE_SUCCEEDED', true, :succeeded],
        [:gemini, 'JOB_STATE_FAILED', true, :failed],
        [:gemini, 'JOB_STATE_CANCELLED', true, :cancelled],
        [:mistral, 'TIMEOUT_EXCEEDED', true, :failed],
        [:mistral, 'CANCELLED', true, :cancelled],
        [:bedrock, 'PartiallyCompleted', true, :succeeded],
        [:bedrock, 'Stopped', true, :cancelled],
        [:vertexai, 'JOB_STATE_PARTIALLY_SUCCEEDED', true, :succeeded],
        [:vertexai, 'JOB_STATE_EXPIRED', true, :failed],
        [:xai, 'completed', true, :succeeded]
      ]

      cases.each do |provider_name, raw_status, completed, status|
        provider = RubyLLM::Provider.resolve!(provider_name).new(RubyLLM.config)
        batch = described_class.new(provider:, id: 'batch_1', raw_status:, completed:)

        expect(batch.status).to eq(status), "expected #{provider_name} #{raw_status} to be #{status}"
      end
    end

    it 'exposes the provider status separately' do
      provider = RubyLLM::Provider.resolve!(:openai).new(RubyLLM.config)
      batch = described_class.new(provider:, id: 'batch_1', raw_status: 'cancelled', completed: true)

      expect(batch.status).to eq(:cancelled)
      expect(batch.raw_status).to eq('cancelled')
      expect(batch).to be_complete
      expect(batch).to be_cancelled
      expect(batch).not_to be_succeeded
      expect(batch).not_to be_failed
    end
  end

  describe '#cost' do
    let(:provider) { RubyLLM::Providers::OpenAI.new(RubyLLM.config) }

    it 'preserves a zero invoice, waits for completion, and retains it across missing metadata' do
      zero = RubyLLM::Cost.from_h({ total: 0 })
      batch = described_class.new(provider:, id: 'batch_cost', raw_status: 'in_progress', completed: false,
                                  reported_cost: zero)
      expect(batch.reported_cost.total).to eq(0)
      expect(batch.cost.total).to be_nil
      allow(provider).to receive(:find_batch)
        .and_return({ id: batch.id, raw_status: 'completed', completed: true, reported_cost: nil })

      batch.refresh
      expect(batch.cost.total).to eq(0)
      expect(batch.reported_cost).to equal(zero)
      expect(batch.cost.input).to be_nil
    end

    it 'keeps the existing result aggregation when no invoice was reported' do
      batch = described_class.new(provider:, id: 'batch_cost', raw_status: 'completed', completed: true)
      message = RubyLLM::Message.new(role: :assistant, content: 'Ruby', reported_cost: 0.02)
      allow(batch).to receive(:messages).and_return([message])

      expect(batch.reported_cost).to be_nil
      expect(batch.cost.total).to eq(0.02)
    end

    it 'keeps the total unknown until all processing ends when results arrive early' do
      batch = described_class.new(provider:, id: 'batch_cost', raw_status: 'in_progress', completed: false)
      first = RubyLLM::Message.new(role: :assistant, content: 'Ruby', reported_cost: 0.02)
      last = RubyLLM::Message.new(role: :assistant, content: 'Rails', reported_cost: 0.03)
      allow(batch).to receive(:messages).and_return([first, nil])
      allow(provider).to receive(:find_batch)
        .and_return({ id: batch.id, raw_status: 'completed', completed: true })

      expect(batch.cost).to be_a(RubyLLM::Cost)
      expect(batch.cost.total).to be_nil

      batch.refresh
      allow(batch).to receive(:messages).and_return([first, last])
      expect(batch.cost.total).to eq(0.05)
    end

    it 'returns an unknown cost without requesting unavailable results while pending' do
      provider = RubyLLM::Providers::Anthropic.new(RubyLLM.config)
      batch = described_class.new(provider:, id: 'batch_pending', raw_status: 'in_progress', completed: false)
      allow(provider).to receive(:batch_results).and_return([])

      expect(batch.cost).to be_a(RubyLLM::Cost)
      expect(batch.cost.total).to be_nil
      expect(provider).not_to have_received(:batch_results)
    end

    it 'is empty for a batch that collected nothing' do
      batch = described_class.new(
        provider: RubyLLM::Providers::Anthropic.new(RubyLLM.config),
        chats: [], id: 'msgbatch_123', raw_status: 'ended', completed: true
      )
      allow(batch).to receive(:messages).and_return([nil])

      expect(batch.cost.total).to be_nil
    end
  end

  describe RubyLLM::Batch::Helpers do
    subject(:helpers) do
      Class.new do
        include RubyLLM::Batch::Helpers

        public :batch_result_index, :batch_failure, :batch_error_message, :single_batch_model!, :batch_payload
      end.new
    end

    describe '#batch_error_message' do
      it 'reads a flat string error' do
        expect(helpers.batch_error_message({ 'error' => 'boom' })).to eq('boom')
      end

      it 'reads every nested shape providers use' do
        expect(helpers.batch_error_message({ 'error' => { 'message' => 'nested' } })).to eq('nested')
        expect(helpers.batch_error_message({ 'error_message' => 'flat field' })).to eq('flat field')
        expect(
          helpers.batch_error_message({ 'response' => { 'body' => { 'error' => { 'message' => 'body' } } } })
        ).to eq('body')
        expect(helpers.batch_error_message({ 'response' => { 'error' => { 'message' => 'response' } } })).to eq(
          'response'
        )
      end

      it 'reads nested string errors' do
        expect(helpers.batch_error_message({ 'response' => { 'body' => { 'error' => 'body' } } })).to eq('body')
        expect(helpers.batch_error_message({ 'response' => { 'error' => 'response' } })).to eq('response')
      end

      it 'is nil when the line carries no error' do
        expect(helpers.batch_error_message({})).to be_nil
      end
    end

    describe '#single_batch_model!' do
      it 'returns the one model the requests share' do
        requests = [{ model: model_for(:anthropic) }, { model: model_for(:anthropic) }]

        expect(helpers.single_batch_model!(requests, 'anthropic')).to eq(model_for(:anthropic))
      end

      it 'refuses a batch that mixes models' do
        requests = [{ model: 'a' }, { model: 'b' }]

        expect { helpers.single_batch_model!(requests, 'anthropic') }.to raise_error(
          RubyLLM::Error, 'anthropic batch requests must use one model per submission'
        )
      end
    end

    describe '#batch_payload' do
      it 'always drops the streaming flag' do
        payload = helpers.batch_payload({ payload: { 'model' => 'a', stream: true } })

        expect(payload).to eq('model' => 'a')
      end

      it 'drops the extra keys the provider asks it to' do
        payload = helpers.batch_payload({ payload: { 'model' => 'a', 'temperature' => 1 } }, except: [:temperature])

        expect(payload).to eq('model' => 'a')
      end
    end

    describe '#batch_result_index' do
      it 'reads the custom id back as an index' do
        expect(helpers.batch_result_index('3')).to eq(3)
      end
    end

    describe '#batch_failure' do
      it 'warns with the detail when there is one' do
        allow(RubyLLM.logger).to receive(:warn)

        helpers.batch_failure('7', 'rate limited', status: 'expired')

        expect(RubyLLM.logger).to have_received(:warn).with('Batch request 7 expired: rate limited')
      end

      it 'warns without a detail' do
        allow(RubyLLM.logger).to receive(:warn)

        helpers.batch_failure('7', nil)

        expect(RubyLLM.logger).to have_received(:warn).with('Batch request 7 failed')
      end
    end
  end

  describe '.find' do
    # The batch store is global configuration, and the Rails integration
    # installs one at boot; hand back whatever was there.
    around do |example|
      store = RubyLLM.config.batch_store
      example.run
    ensure
      RubyLLM.config.batch_store = store
    end

    it 'returns a batch the store already has' do
      persisted = described_class.allocate
      store = Class.new do
        define_method(:fetch) { |_id, **| persisted }
      end.new
      RubyLLM.config.batch_store = store

      expect(described_class.find('msgbatch_123')).to equal(persisted)
    end

    it 'refuses a provider that has no batch API' do
      expect { described_class.find('batch_123', provider: :deepseek) }.to raise_error(
        RubyLLM::Error, "deepseek doesn't support batch requests"
      )
    end
  end

  describe '#messages' do
    it 'delivers an answer once even when the chat stages another question' do
      chat = RubyLLM.chat(model: model_for(:anthropic)).ask_later('First question')
      provider = chat.provider
      answer = RubyLLM::Message.new(role: :assistant, content: 'First answer', input_tokens: 1, output_tokens: 1)
      allow(provider).to receive(:batch_results).and_return([[0, answer]])
      batch = described_class.new(
        provider:, chats: [chat], id: 'msgbatch_123', raw_status: 'in_progress', completed: false
      )

      batch.messages
      chat.ask_later('Second question')

      expect { batch.messages }.not_to change(chat, :messages)
      expect(chat.messages.map(&:role)).to eq(%i[user assistant user])
    end

    it 'retains every missing slot when a reloaded provider batch fails' do
      provider = RubyLLM::Provider.resolve!(:openai).new(RubyLLM.config)
      allow(provider).to receive(:batch_results).and_return([])
      batch = described_class.new(
        provider:,
        id: 'batch_1',
        raw_status: 'failed',
        completed: true,
        request_count: 3,
        request_counts: { 'total' => 3 }
      )

      expect(batch.messages).to eq([nil, nil, nil])
      expect(batch.statuses).to eq(%i[failed failed failed])
    end

    it 'marks unreturned slots cancelled on a cancelled provider batch' do
      provider = RubyLLM::Provider.resolve!(:openai).new(RubyLLM.config)
      allow(provider).to receive(:batch_results).and_return([])
      batch = described_class.new(
        provider:,
        id: 'batch_1',
        raw_status: 'cancelled',
        completed: true,
        request_count: 2,
        request_counts: { total: 2 }
      )

      expect(batch.messages).to eq([nil, nil])
      expect(batch.statuses).to eq(%i[cancelled cancelled])
    end

    context 'with malformed result indices' do
      let(:chats) { Array.new(2) { RubyLLM.chat(model: model_for(:anthropic)).ask_later('Hi') } }
      let(:provider) { chats.first.provider }
      let(:answer) { RubyLLM::Message.new(role: :assistant, content: 'Hello', model: chats.first.model.id) }
      let(:batch) do
        described_class.new(provider:, chats:, id: 'msgbatch_123', raw_status: 'ended', completed: true)
      end

      {
        'a duplicate' => [0, 'Duplicate batch result index: 0'],
        'a negative' => [-1, 'Invalid batch result index: -1'],
        'a past-the-end' => [2, 'Invalid batch result index: 2']
      }.each do |kind, (index, error)|
        it "rejects #{kind} index without delivering any answer" do
          allow(provider).to receive(:batch_results).and_return([[0, answer], [index, answer]])

          expect { batch.messages }.to raise_error(RubyLLM::Error, error)
          expect(chats.map { |chat| chat.messages.map(&:role) }).to eq([[:user], [:user]])
          expect(batch.statuses).to be_empty
        end
      end
    end

    it 'rejects a duplicate embedding index without hydrating any request' do
      requests = Array.new(2) { RubyLLM.embed_later('Hi', model: model_for(:openai, :embedding)) }
      embeddings = [0.1, 0.2].map { |value| RubyLLM::Embedding.new(vectors: [value], model: requests.first.model.id) }
      provider = requests.first.provider
      allow(provider).to receive(:batch_results).and_return([[0, embeddings.first], [0, embeddings.last]])
      batch = described_class.new(provider:, requests:, id: 'batch_1', raw_status: 'completed', completed: true)

      expect { batch.results }.to raise_error(RubyLLM::Error, 'Duplicate batch result index: 0')
      expect(requests.map(&:result)).to eq([nil, nil])
    end

    it 'keeps sparse results for a reloaded batch without a request count' do
      provider = RubyLLM::Provider.resolve!(:openai).new(RubyLLM.config)
      answer = RubyLLM::Message.new(role: :assistant, content: 'Hello', model: model_for(:openai))
      allow(provider).to receive(:batch_results).and_return([[3, answer]])
      batch = described_class.new(provider:, id: 'batch_1', raw_status: 'completed', completed: true)

      expect(batch.messages).to eq([nil, nil, nil, answer])
    end

    context 'with embedding cardinality checks' do
      let(:embedding_model) { model_for(:openai, :embedding) }
      let(:instrumenter) { CaptureInstrumenter.new }
      let(:context) do
        RubyLLM.context do |config|
          config.openai_api_key = 'test'
          config.instrumenter = instrumenter
        end
      end
      let(:ledger) { class_double(RubyLLM::Accounting::Usage) }

      before do
        allow(RubyLLM::Accounting::Usage).to receive(:ledger).and_return(ledger)
        allow(ledger).to receive(:record)
      end

      it 'fails a short array embedding, preserves valid neighbors, and records billed usage once' do
        allow(RubyLLM.logger).to receive(:warn)
        requests = [
          context.embed_later(%w[Ruby Python JavaScript], model: embedding_model, provider: :openai),
          context.embed_later('Rails', model: embedding_model, provider: :openai)
        ]
        provider = requests.first.provider
        short = RubyLLM::Embedding.new(vectors: [[0.1], [0.2]], model: embedding_model, input_tokens: 5)
        valid = RubyLLM::Embedding.new(vectors: [0.3, 0.4], model: embedding_model, input_tokens: 3)
        allow(provider).to receive(:batch_results).and_return([[0, short], [1, valid]])
        batch = described_class.new(provider:, requests:, id: 'batch_embed', raw_status: 'in_progress',
                                    completed: false)

        2.times { batch.results }

        expect(batch.results).to eq([nil, valid])
        expect(batch.statuses).to eq(%i[failed succeeded])
        expect(requests.first.result).to be_nil
        expect(requests.second.result).to be(valid)
        expect(RubyLLM.logger).to have_received(:warn)
          .with('Batch request 0 failed: embedding count did not match staged input').at_least(:once)

        model = RubyLLM.models.find(embedding_model, provider: 'openai')
        failed_cost = provider.batch_cost(short.tokens, model:, category: :embeddings).total
        expect(ledger).to have_received(:record).once.with(
          have_attributes(status: :failed, operation: :embedding, provider: 'openai', model: embedding_model,
                          tokens: have_attributes(input: 5), cost: have_attributes(total: failed_cost))
        )
        expect(ledger).to have_received(:record).once.with(
          have_attributes(status: :succeeded, operation: :embedding, provider: 'openai', model: embedding_model,
                          tokens: have_attributes(input: 3))
        )
      end

      it 'rejects excess, empty, non-array, and misshaped embedding vectors' do
        requests = [
          context.embed_later(%w[Ruby Python], model: embedding_model, provider: :openai),
          context.embed_later(%w[Ruby Python], model: embedding_model, provider: :openai),
          context.embed_later('Ruby', model: embedding_model, provider: :openai),
          context.embed_later('Ruby', model: embedding_model, provider: :openai),
          context.embed_later('Ruby', model: embedding_model, provider: :openai),
          context.embed_later('Ruby', model: embedding_model, provider: :openai),
          context.embed_later(%w[Ruby Python], model: embedding_model, provider: :openai)
        ]
        provider = requests.first.provider
        results = [
          [0, RubyLLM::Embedding.new(vectors: [[0.1], [0.2], [0.3]], model: embedding_model)],
          [1, RubyLLM::Embedding.new(vectors: [0.1, 0.2], model: embedding_model)],
          [2, RubyLLM::Embedding.new(vectors: [], model: embedding_model)],
          [3, RubyLLM::Embedding.new(vectors: [[0.1], [0.2]], model: embedding_model)],
          [4, RubyLLM::Embedding.new(vectors: nil, model: embedding_model)],
          [5, RubyLLM::Embedding.new(vectors: [0.1, [0.2]], model: embedding_model)],
          [6, RubyLLM::Embedding.new(vectors: [[], []], model: embedding_model)]
        ]
        allow(provider).to receive(:batch_results).and_return(results)
        batch = described_class.new(provider:, requests:, id: 'batch_embed', raw_status: 'completed', completed: true)

        expect(batch.results).to eq(Array.new(7))
        expect(batch.statuses).to eq(Array.new(7, :failed))
        expect(requests.map(&:result)).to eq(Array.new(7))
        expect(ledger).not_to have_received(:record)
      end

      it 'accepts matching array, single-element array, and scalar embeddings' do
        requests = [
          context.embed_later(%w[Ruby Python], model: embedding_model, provider: :openai),
          context.embed_later(['Ruby'], model: embedding_model, provider: :openai),
          context.embed_later('Ruby', model: embedding_model, provider: :openai)
        ]
        provider = requests.first.provider
        embeddings = [
          RubyLLM::Embedding.new(vectors: [[0.1, 0.2], [0.3, 0.4]], model: embedding_model, input_tokens: 4),
          RubyLLM::Embedding.new(vectors: [[0.5, 0.6]], model: embedding_model, input_tokens: 2),
          RubyLLM::Embedding.new(vectors: [0.7, 0.8], model: embedding_model, input_tokens: 2)
        ]
        allow(provider).to receive(:batch_results)
          .and_return(embeddings.each_with_index.map { |emb, idx| [idx, emb] })
        batch = described_class.new(provider:, requests:, id: 'batch_embed', raw_status: 'completed', completed: true)

        expect(batch.results).to eq(embeddings)
        expect(batch.statuses).to eq(%i[succeeded succeeded succeeded])
        expect(requests.map(&:result)).to eq(embeddings)
      end

      it 'checks results against the texts as staged, not as later changed' do
        texts = %w[Ruby Python]
        request = context.embed_later(texts, model: embedding_model, provider: :openai)
        embedding = RubyLLM::Embedding.new(vectors: [[0.1], [0.2]], model: embedding_model)
        allow(request.provider).to receive(:batch_results).and_return([[0, embedding]])
        batch = described_class.new(provider: request.provider, requests: [request], id: 'batch_embed',
                                    raw_status: 'completed', completed: true)

        texts << 'JavaScript'

        expect(request.text).to eq(%w[Ruby Python])
        expect(batch.results).to eq([embedding])
        expect(batch.statuses).to eq(%i[succeeded])
      end
    end
  end

  describe '#inspect' do
    it 'shows the id, status and chat count' do
      batch = described_class.new(
        provider: RubyLLM::Providers::Anthropic.new(RubyLLM.config),
        chats: [], id: 'msgbatch_123', raw_status: 'in_progress', completed: false
      )

      expect(batch.inspect).to include('msgbatch_123', 'pending', 'in_progress')
    end
  end

  describe 'delivery' do
    let(:provider) { RubyLLM::Providers::OpenAI.new(RubyLLM.config) }
    let(:attributes) { { id: 'b', raw_status: 'completed', completed: true, request_count: 1 } }
    let(:message) do
      RubyLLM::Message.new(role: :assistant, content: 'hi', model: model_for(:openai), input_tokens: 5)
    end
    let(:embedding) { RubyLLM::Embedding.new(vectors: [0.1], model: model_for(:openai, :embedding), input_tokens: 9) }

    before { allow(RubyLLM::Accounting::Usage).to receive(:report).and_call_original }

    def picked_up(result)
      allow(provider).to receive(:batch_results) { [[0, result.dup]] }
      described_class.new(provider:, **attributes)
    end

    it 'reports a chat answer picked up by id once, across polls' do
      batch = picked_up(message)

      2.times { batch.messages }

      expect(RubyLLM::Accounting::Usage).to have_received(:report).once
    end

    it 'reports an embedding picked up by id once, across polls' do
      batch = picked_up(embedding)

      2.times { batch.messages }

      expect(RubyLLM::Accounting::Usage).to have_received(:report).once
    end

    it 'reports nothing while a batch picked up by id is unfinished' do
      unfinished = attributes.merge(raw_status: 'in_progress', completed: false)

      [message, embedding].each do |result|
        picked_up(result)
        2.times { described_class.new(provider:, **unfinished).messages }
      end

      expect(RubyLLM::Accounting::Usage).not_to have_received(:report)
    end

    it 'reports an embedding with a request once, across polls of an unfinished batch' do
      request = Struct.new(:model, :result).new(RubyLLM.models.find(embedding.model))
      picked_up(embedding)
      unfinished = attributes.merge(raw_status: 'in_progress', completed: false)
      batch = described_class.new(provider:, requests: [request], **unfinished)

      2.times { batch.messages }

      expect(RubyLLM::Accounting::Usage).to have_received(:report).once
    end

    it 'records usage once when saving the answer fails' do
      chat = RubyLLM.chat(model: model_for(:openai)).ask_later('Hi')
      allow(RubyLLM::Accounting::Usage).to receive(:instrument).and_call_original
      allow(chat).to receive(:add_completion).and_raise(RubyLLM::Error, 'database down')
      allow(provider).to receive(:batch_results) { [[0, message.dup]] }
      unfinished = attributes.merge(raw_status: 'in_progress', completed: false)
      batch = described_class.new(provider:, chats: [chat], **unfinished)

      2.times { expect { batch.messages }.to raise_error(RubyLLM::Error, 'database down') }

      expect(RubyLLM::Accounting::Usage).to have_received(:instrument).once
    end

    it 'leaves the ledger row of a chat answer to its chat' do
      chat = RubyLLM.chat(model: model_for(:openai)).ask_later('Hi')
      allow(RubyLLM::Accounting::Usage).to receive(:instrument).and_call_original
      allow(provider).to receive(:batch_results).and_return([[0, message]])

      described_class.new(provider:, chats: [chat], **attributes).messages

      expect(RubyLLM::Accounting::Usage).not_to have_received(:report)
      expect(RubyLLM::Accounting::Usage).to have_received(:instrument).once
      expect(chat.tokens.input).to eq(5)
    end

    it 'retries a deferred result on the same finished batch' do
      turns = [false, true]
      delivery = lambda do |_index, &deliver|
        turns.shift.tap { |turn| deliver.call if turn }
      end
      chat = RubyLLM.chat(model: model_for(:openai)).ask_later('Hi')
      allow(provider).to receive(:batch_results) { [[0, message.dup]] }
      batch = described_class.new(provider:, chats: [chat], delivery:, **attributes)

      3.times { batch.messages }

      expect(chat.messages.count { |item| item.role == :assistant }).to eq(1)
      expect(provider).to have_received(:batch_results).twice
    end

    it 'leaves other chats to the outer poll when a callback polls during a handoff' do
      chats = Array.new(2) { RubyLLM.chat(model: model_for(:openai)).ask_later('Hi') }
      open = []
      nested = []
      delivery = lambda do |index, &deliver|
        nested << index if open.any?
        open << index
        deliver.call
        true
      ensure
        open.delete(index)
      end
      allow(provider).to receive(:batch_results) { [[0, message.dup], [1, message.dup]] }
      batch = described_class.new(provider:, chats:, delivery:, **attributes)
      chats.first.after_message { batch.messages }

      batch.messages

      expect(nested).to be_empty
      expect(chats.map { |chat| chat.messages.count { |item| item.role == :assistant } }).to eq([1, 1])
    end

    it 'keeps a result a store could not deliver for the next poll' do
      turns = [false, true, true]
      runs = 0
      delivery = lambda do |_index, &deliver|
        runs += 1
        turns.shift.tap { |turn| deliver.call if turn }
      end
      allow(provider).to receive(:batch_results).and_return([[0, message]])

      Array.new(3) { described_class.new(provider:, delivery:, **attributes) }.each(&:messages)

      expect(runs).to eq(3)
    end
  end

  describe 'a slot with billed usage and no readable answer' do
    let(:provider) { RubyLLM::Providers::OpenAI.new(RubyLLM.context { |c| c.instrumenter = instrumenter }.config) }
    let(:tokens) { RubyLLM::Tokens.new(input: 70, output: 80) }
    let(:attributes) { { id: 'batch_1', raw_status: 'completed', completed: true } }
    let(:ledger) { class_double(RubyLLM::Accounting::Usage) }
    let(:instrumenter) do
      Class.new do
        attr_reader :events

        def initialize = @events = []

        def instrument(name, payload = {})
          @events << [name, payload]
          yield(payload) if block_given?
        end
      end.new
    end

    before do
      allow(RubyLLM::Accounting::Usage).to receive(:ledger).and_return(ledger)
      allow(ledger).to receive(:record)
      allow(provider).to receive(:batch_results)
        .and_return([[0, nil, :failed, { tokens:, model: model_for(:openai) }]])
    end

    it 'reports a failed row once the batch ends, with no chat to own it' do
      batch = described_class.new(provider:, **attributes)

      2.times { batch.messages }

      expect(batch.statuses).to eq([:failed])
      expect(ledger).to have_received(:record).once.with(
        have_attributes(status: :failed, tokens:, operation: :chat, provider: 'openai', model: model_for(:openai))
      )
      expect(instrumenter.events.map { |name, payload| [name, payload[:status]] })
        .to eq([['usage.ruby_llm', :failed]])
    end

    it 'prices the row at batch rates' do
      described_class.new(provider:, **attributes).messages

      model = RubyLLM.models.find(model_for(:openai), provider: 'openai')
      expect(instrumenter.events.sole.last[:cost].total)
        .to eq(provider.batch_cost(tokens, model:).total)
    end

    it 'waits for the end of a batch nothing owns' do
      described_class.new(provider:, id: 'batch_1', raw_status: 'in_progress', completed: false).messages

      expect(ledger).not_to have_received(:record)
    end

    it 'records the row on the chat that asked' do
      chat = RubyLLM.chat(model: model_for(:openai)).ask_later('Hi')

      described_class.new(provider:, chats: [chat], **attributes).messages

      expect(chat.usage_entries.sole).to have_attributes(status: :failed, tokens:)
      expect(chat.messages.map(&:role)).to eq([:user])
      expect(instrumenter.events.size).to eq(1)
      expect(ledger).to have_received(:record).once
    end

    it 'records the row once however often an unfinished batch is polled' do
      chat = RubyLLM.chat(model: model_for(:openai)).ask_later('Hi')
      batch = described_class.new(provider:, chats: [chat], id: 'batch_1', raw_status: 'running', completed: false)

      2.times { batch.messages }

      expect(chat.usage_entries.size).to eq(1)
    end

    it 'names the chat model when the answer named none' do
      chat = RubyLLM.chat(model: model_for(:openai)).ask_later('Hi')
      allow(provider).to receive(:batch_results).and_return([[0, nil, :failed, { tokens:, model: nil }]])

      described_class.new(provider:, chats: [chat], **attributes).messages

      expect(chat.usage_entries.sole.model).to eq(chat.model.id)
    end

    it 'writes no row when nothing names the model' do
      allow(provider).to receive(:batch_results).and_return([[0, nil, :failed, { tokens:, model: nil }]])

      described_class.new(provider:, **attributes).messages

      expect(ledger).not_to have_received(:record)
    end

    it 'keeps the row a store could not take for the next poll' do
      turns = [false, true]
      delivery = lambda do |_index, failed:, &deliver|
        expect(failed).to be(true)
        turns.shift.tap { |turn| deliver.call if turn }
      end
      chat = RubyLLM.chat(model: model_for(:openai)).ask_later('Hi')
      batch = described_class.new(provider:, chats: [chat], delivery:, **attributes)

      3.times { batch.messages }

      expect(chat.usage_entries.size).to eq(1)
      expect(provider).to have_received(:batch_results).twice
    end
  end

  describe 'Helpers#parsed_batch_result' do
    let(:helpers) { Object.new.extend(RubyLLM::Batch::Helpers) }

    it 'turns a RubyLLM error into a failed slot and leaves other errors alone' do
      expect(helpers.send(:parsed_batch_result, 3, '3') { raise RubyLLM::Error, 'bad' }).to eq([3, nil, :failed])
      expect { helpers.send(:parsed_batch_result, 3, '3') { raise ArgumentError } }.to raise_error(ArgumentError)
    end
  end
end
