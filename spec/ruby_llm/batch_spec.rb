# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Batch, :live do
  let(:model) { model_for(:anthropic) }

  def wait_for(batch)
    sleep 15 if VCR.current_cassette.recording?
    120.times do
      break if batch.refresh.complete?

      sleep 15 if VCR.current_cassette.recording?
    end
    batch
  end

  describe '.submit' do
    it 'rejects an empty batch' do
      expect { RubyLLM.batch([]) }.to raise_error(ArgumentError, /empty batch/)
    end

    it 'rejects chats that are not awaiting the model' do
      expect { RubyLLM.batch([RubyLLM.chat(model: model)]) }
        .to raise_error(ArgumentError, /awaiting the model/)
    end

    it 'accepts a chat whose instructions follow the staged question' do
      chat = RubyLLM.chat(model: model).ask_later('Hi').with_instructions('Answer with one word.')
      allow(chat.provider).to receive(:create_batch)
        .and_return(id: 'msgbatch_test', raw_status: 'in_progress', completed: false)

      expect(RubyLLM.batch(chat).chats).to eq([chat])
    end

    it 'rejects mixed providers' do
      chats = [
        RubyLLM.chat(model: model).ask_later('Hi'),
        RubyLLM.chat(model: model_for(:openai)).ask_later('Hi')
      ]

      expect { RubyLLM.batch(chats) }.to raise_error(ArgumentError, /one provider/)
    end

    context 'with chats from two contexts' do
      let(:contexts) do
        %w[tenant-a tenant-b].map do |key|
          RubyLLM.context do |config|
            config.anthropic_api_key = key
            config.openai_api_key = key
          end
        end
      end

      it 'rejects different credentials without naming them' do
        chats = contexts.map { |context| context.chat(model: model).ask_later('Hi') }

        expect { RubyLLM.batch(chats) }.to raise_error(ArgumentError) { |error|
          expect(error.message).to include('one set of credentials')
          expect(error.message).not_to include('tenant-')
        }
      end

      it 'rejects different credentials on embedding requests' do
        requests = contexts.map do |context|
          context.embed_later('Hi', model: 'text-embedding-3-small', provider: :openai)
        end

        expect { RubyLLM.batch(requests) }.to raise_error(ArgumentError)
      end

      it 'rejects contexts that only differ in request headers', live: false do
        gateways = %w[gw-a gw-b].map do |key|
          RubyLLM.context do |config|
            config.anthropic_api_key = 'shared'
            config.request_headers = { 'X-Gateway-Key' => key }
          end
        end
        chats = gateways.map { |context| context.chat(model: model).ask_later('Hi') }

        expect { RubyLLM.batch(chats) }.to raise_error(ArgumentError, /one set of credentials/)
      end

      it 'accepts separate contexts with the same credentials' do
        same = Array.new(2) { RubyLLM.context { |config| config.anthropic_api_key = 'shared' } }
        chats = same.map { |context| context.chat(model: model).ask_later('Hi') }
        allow(chats.first.provider).to receive(:create_batch)
          .and_return(id: 'msgbatch_test', raw_status: 'in_progress', completed: false)

        expect(RubyLLM.batch(chats).chats).to eq(chats)
      end
    end

    it 'rejects mixing chats with embedding requests' do
      items = [
        RubyLLM.chat(model: model_for(:openai)).ask_later('Hi'),
        RubyLLM.embed_later('Hi', model: model_for(:openai, :embedding))
      ]

      expect { RubyLLM.batch(items) }.to raise_error(ArgumentError, /chats or embedding requests/)
    end

    it 'rejects mixed models for model-scoped providers' do
      chats = [
        RubyLLM.chat(model: model_for(:openai)).ask_later('Hi'),
        RubyLLM.chat(model: model_for(:openai, :alternate_batch)).ask_later('Hi')
      ]

      expect { RubyLLM.batch(chats) }.to raise_error(RubyLLM::Error, /one model/)
    end

    it 'rejects providers without batch support' do
      chats = [RubyLLM.chat(model: model_for(:deepseek), provider: :deepseek,
                            assume_model_exists: true).ask_later('Hi')]

      expect { RubyLLM.batch(chats) }.to raise_error(RubyLLM::Error, /batch/)
    end

    it 'routes Vertex AI batches by protocol' do
      provider = RubyLLM::Provider.resolve!(:vertexai).new(RubyLLM.config)

      expect(provider.batches?).to be(true)
      expect(provider.send(:batch_protocol_for, [{ model: 'gemini-2.5-flash', payload: {} }]))
        .to be < RubyLLM::Providers::VertexAI::Gemini
      expect(provider.send(:batch_protocol_for, [{ model: 'claude-haiku-4-5', payload: {} }]))
        .to be < RubyLLM::Providers::VertexAI::Anthropic
      expect(provider.send(:batch_protocol_for, [{ model: 'meta/llama-3.3-70b-instruct-maas', payload: {} }]))
        .to be < RubyLLM::Providers::VertexAI::ChatCompletions
      expect { provider.send(:batch_protocol_for, [{ model: 'mistral-small-2503', payload: {} }]) }
        .to raise_error(RubyLLM::Error, /Gemini, Anthropic, and MaaS/)
    end

    it 'passes rendered payloads and model ids to provider batch implementations' do
      chat = RubyLLM.chat(model: model_for(:mistral)).ask_later('Hi')
      allow(chat.provider).to receive(:create_batch) do |requests|
        expect(requests.first).to include(
          custom_id: '0',
          model: model_for(:mistral),
          payload: include(:model, :messages)
        )
        { id: 'batch_test', raw_status: 'RUNNING', completed: false }
      end

      RubyLLM.batch(chat)

      expect(chat.provider).to have_received(:create_batch)
    end
  end

  describe '.submit with a single chat' do
    it 'wraps it without decomposing the conversation' do
      chat = RubyLLM.chat(model: model).ask_later('Hi')
      allow(chat.provider).to receive(:create_batch)
        .and_return(id: 'msgbatch_test', raw_status: 'in_progress', completed: false)

      batch = RubyLLM.batch(chat)

      expect(batch.chats).to eq([chat])
    end
  end

  describe '.find' do
    it 'requires a provider' do
      expect { described_class.find('msgbatch_123', provider: nil) }.to raise_error(ArgumentError, /Provider/)
    end
  end

  describe '#messages' do
    it 'leaves failed slots nil and their chats awaiting a response' do
      chats = [
        RubyLLM.chat(model: model).ask_later('This one fails'),
        RubyLLM.chat(model: model).ask_later('This one succeeds')
      ]
      provider = chats.first.provider
      message = RubyLLM::Message.new(role: :assistant, content: '4', input_tokens: 1, output_tokens: 1)
      allow(provider).to receive(:batch_results).and_return([[0, nil, :failed], [1, message]])

      batch = described_class.new(provider:, chats:, id: 'msgbatch_test', raw_status: 'ended', completed: true)

      expect(batch.messages).to eq([nil, message])
      expect(batch.statuses).to eq(%i[failed succeeded])
      expect(batch.tokens.to_h).to eq(input_tokens: 1, output_tokens: 1)
      expect(batch.cost).to be_a(RubyLLM::Cost)
      expect(chats.first).not_to be_complete
      expect(chats.second.messages.last).to be(message)

      batch.messages
      expect(provider).to have_received(:batch_results).once
    end

    it 'delivers an answer to a chat whose instructions were set while the batch was in flight' do
      chat = RubyLLM.chat(model: model).ask_later('Hi')
      message = RubyLLM::Message.new(role: :assistant, content: 'Hello', input_tokens: 1, output_tokens: 1)
      allow(chat.provider).to receive(:batch_results).and_return([[0, message]])
      batch = described_class.new(provider: chat.provider, chats: [chat], id: 'msgbatch_test',
                                  raw_status: 'ended', completed: true)

      chat.with_instructions('Answer with one word.')
      batch.messages

      expect(chat.messages.last).to be(message)
      expect(chat).to be_complete
    end

    it 'retries an answer that a before_message callback prevented from being appended' do
      instrumenter = CaptureInstrumenter.new
      chat = RubyLLM.context { |config| config.instrumenter = instrumenter }.chat(model: model).ask_later('Hi')
      allow(chat.provider).to receive(:batch_results) do
        [[0, RubyLLM::Message.new(role: :assistant, content: 'Hello', model:, input_tokens: 1, output_tokens: 1)]]
      end
      batch = described_class.new(provider: chat.provider, chats: [chat], id: 'msgbatch_test',
                                  raw_status: 'ended', completed: true)
      attempts = 0
      chat.before_message do
        next unless (attempts += 1) == 1

        batch.messages
        raise 'try again'
      end

      expect { batch.messages }.to raise_error('try again')
      expect(chat).not_to be_complete
      2.times { batch.messages }

      expect(chat.messages.map(&:content)).to eq(%w[Hi Hello])
      expect(chat).to be_complete
      expect(chat.usage_entries.size).to eq(1)
      expect(instrumenter.events.count { |name, _payload| name == 'usage.ruby_llm' }).to eq(1)
    end

    it 'keeps the batch usage when the chat gets its answer another way after a failed handoff' do
      chat = RubyLLM.chat(model: model).ask_later('Hi')
      allow(chat.provider).to receive(:batch_results) do
        [[0, RubyLLM::Message.new(role: :assistant, content: 'Hello', model:, input_tokens: 1, output_tokens: 1)]]
      end
      batch = described_class.new(provider: chat.provider, chats: [chat], id: 'msgbatch_test',
                                  raw_status: 'ended', completed: true)
      attempts = 0
      chat.before_message { raise 'try again' if (attempts += 1) == 1 }

      expect { batch.messages }.to raise_error('try again')
      chat.add_message(role: :assistant, content: 'Recovered')
      batch.messages

      expect(chat.messages.map(&:content)).to eq(%w[Hi Recovered])
      expect(chat.usage_entries.size).to eq(1)
    end

    it 'keeps an appended answer when after_message stages another turn and raises' do
      chat = RubyLLM.chat(model: model).ask_later('Hi')
      allow(chat.provider).to receive(:batch_results) do
        [[0, RubyLLM::Message.new(role: :assistant, content: 'Hello', model:, input_tokens: 1, output_tokens: 1)]]
      end
      batch = described_class.new(provider: chat.provider, chats: [chat], id: 'msgbatch_test',
                                  raw_status: 'ended', completed: true)
      chat.after_message do
        chat.add_message(role: :user, content: 'Next')
        raise 'appended'
      end

      expect { batch.messages }.to raise_error('appended')
      batch.messages

      expect(chat.messages.map(&:content)).to eq(%w[Hi Hello Next])
      expect(chat.usage_entries.size).to eq(1)
    end

    it 'records successful responses at batch prices' do
      instrumenter = CaptureInstrumenter.new
      context = RubyLLM.context { |config| config.instrumenter = instrumenter }
      chat = context.chat(model: model).ask_later('Hi')
      provider = chat.provider
      batch_pricing = {
        text_tokens: {
          standard: { input_per_million: 1, output_per_million: 5 },
          batch: { input_per_million: 0.5, output_per_million: 2.5 }
        }
      }
      chat.instance_variable_set(:@model, RubyLLM::Model.new(chat.model.to_h.merge(pricing: batch_pricing)))
      message = RubyLLM::Message.new(role: :assistant, content: 'Hello', input_tokens: 1_000, output_tokens: 2_000)
      allow(provider).to receive(:batch_results).and_return([[0, message]])

      batch = described_class.new(provider:, chats: [chat], id: 'msgbatch_test', raw_status: 'ended', completed: true)

      batch.messages

      expect(instrumenter.events.sole).to match(
        ['usage.ruby_llm', include(
          operation: :chat,
          provider: 'anthropic',
          model: model,
          status: :succeeded,
          cost: satisfy { |cost| cost.total.then { |total| (total - 0.0055).abs < 1e-12 } }
        )]
      )
      expect(message.cost.total).to eq(0.0055)
      expect(chat.cost.total).to eq(0.0055)
      expect(chat.usage_entries).to eq(message.ruby_llm_usage_entries)
    end

    it 'returns results with unknown cost when a result names a model missing from the registry' do
      provider = RubyLLM::Provider.resolve!(:openai).new(RubyLLM.config)
      fine_tune = "ft:#{model_for(:openai)}:acme::abc123"
      message = RubyLLM::Message.new(role: :assistant, content: 'Paris', model: fine_tune,
                                     input_tokens: 10, output_tokens: 2)
      allow(provider).to receive(:batch_results).and_return([[0, message]])

      batch = described_class.new(provider:, id: 'batch_test', raw_status: 'completed', completed: true)

      expect(batch.messages).to eq([message])
      expect(message.ruby_llm_usage_entries.sole.model).to eq(fine_tune)
      expect(batch.tokens.to_h).to eq(input_tokens: 10, output_tokens: 2)
      expect(batch.cost.total).to be_nil
    end

    it 'applies the provider batch discount when the model has no batch tier' do
      chat = RubyLLM.chat(model: model).ask_later('Hi')
      provider = chat.provider
      message = RubyLLM::Message.new(role: :assistant, content: 'Hello', input_tokens: 1_000, output_tokens: 2_000)
      allow(provider).to receive(:batch_results).and_return([[0, message]])
      standard_cost = chat.model.cost_for(message.tokens).total

      batch = described_class.new(provider:, chats: [chat], id: 'msgbatch_test', raw_status: 'ended', completed: true)
      batch.messages

      expect(message.cost.total).to be_within(1e-12).of(standard_cost * 0.5)
    end

    it 'does not instrument an already-delivered response twice' do
      instrumenter = CaptureInstrumenter.new
      context = RubyLLM.context { |config| config.instrumenter = instrumenter }
      chat = context.chat(model: model).ask_later('Hi')
      provider = chat.provider
      first = RubyLLM::Message.new(role: :assistant, content: 'Hello', model:, input_tokens: 1, output_tokens: 1)
      second = RubyLLM::Message.new(role: :assistant, content: 'Hello', model:, input_tokens: 1, output_tokens: 1)
      allow(provider).to receive(:batch_results).and_return([[0, first]], [[0, second]])

      collect = lambda do
        described_class.new(
          provider:, chats: [chat], id: 'msgbatch_test', raw_status: 'ended', completed: true
        ).messages
      end

      collect.call
      collect.call

      expect(instrumenter.events.count { |name, _payload| name == 'usage.ruby_llm' }).to eq(1)
      expect(second.ruby_llm_usage_entries).not_to be_empty
    end

    it 'does not re-deliver a tool-call answer after its tools have run' do
      chat = RubyLLM.chat(model: model).ask_later('Look it up.')
      provider = chat.provider
      answer = RubyLLM::Message.new(
        role: :assistant, content: nil, input_tokens: 1, output_tokens: 1,
        tool_calls: { 'toolu_1' => RubyLLM::ToolCall.new(id: 'toolu_1', name: 'lookup', arguments: {}) }
      )
      allow(provider).to receive(:batch_results).and_return([[0, answer]])

      collect = lambda do
        described_class.new(
          provider:, chats: [chat], id: 'msgbatch_test', raw_status: 'ended', completed: true
        ).messages
      end

      collect.call # first delivery appends the tool-call answer
      # the app runs the tool, appending a result and moving the chat on
      call_id = chat.messages.last.tool_calls.keys.first
      chat.add_message(RubyLLM::Message.new(role: :tool, content: 'done', tool_call_id: call_id))
      collect.call # a redelivered poll re-collects the same batch

      expect(chat.messages.count(&:tool_call?)).to eq(1)
    end

    it 'distinguishes new batches when a provider reuses a tool call ID' do
      chat = RubyLLM.chat(model: model).ask_later('Look it up.')
      answer = RubyLLM::Message.new(
        role: :assistant, content: nil, input_tokens: 1, output_tokens: 1,
        tool_calls: { 'toolu_1' => RubyLLM::ToolCall.new(id: 'toolu_1', name: 'lookup') }
      )
      allow(chat.provider).to receive(:batch_results).and_return([[0, answer]])

      %w[first second].each do |id|
        described_class.new(provider: chat.provider, chats: [chat], id:, raw_status: 'ended', completed: true).messages
        call_id = chat.messages.last.tool_calls.keys.first
        chat.add_message(role: :tool, content: 'done', tool_call_id: call_id)
      end

      calls = chat.messages.select(&:tool_call?).flat_map { |message| message.tool_calls.values }
      expect(calls.map(&:id).uniq.size).to eq(2)
      expect(calls.map(&:provider_call_id)).to eq(%w[toolu_1 toolu_1])
    end

    it 'does not re-deliver a tool-call answer saved before RubyLLM assigned its own IDs' do
      chat = RubyLLM.chat(model: model).ask_later('Look it up.')
      answer = RubyLLM::Message.new(
        role: :assistant, content: nil, input_tokens: 1, output_tokens: 1,
        tool_calls: { 'toolu_1' => RubyLLM::ToolCall.new(id: 'toolu_1', name: 'lookup') }
      )
      chat.add_message(answer)
      chat.add_message(role: :tool, content: 'done', tool_call_id: 'toolu_1')
      allow(chat.provider).to receive(:batch_results).and_return([[0, answer]])

      described_class.new(provider: chat.provider, chats: [chat], id: 'old_batch',
                          raw_status: 'ended', completed: true).messages

      expect(chat.messages.count(&:tool_call?)).to eq(1)
    end
  end

  describe '#results' do
    it 'hydrates embeddings into their staged requests and leaves failed slots nil' do
      requests = [
        RubyLLM.embed_later('This one fails', model: model_for(:openai, :embedding)),
        RubyLLM.embed_later('This one succeeds', model: model_for(:openai, :embedding))
      ]
      provider = requests.first.provider
      embedding = RubyLLM::Embedding.new(vectors: [0.1, 0.2], model: model_for(:openai, :embedding), input_tokens: 3)
      standard_cost = embedding.cost.total
      allow(provider).to receive(:batch_results).and_return([[0, nil, :failed], [1, embedding]])

      batch = described_class.new(provider:, requests:, id: 'batch_test', raw_status: 'completed', completed: true)

      expect(batch.results).to eq([nil, embedding])
      expect(batch.statuses).to eq(%i[failed succeeded])
      expect(requests.first.result).to be_nil
      expect(requests.second.result).to be(embedding)
      expect(batch.tokens.input).to eq(3)
      expect(embedding.ruby_llm_usage_entries.sole.operation).to eq(:embedding)
      expect(embedding.cost.total).to be_within(1e-12).of(standard_cost * 0.5)
      expect(batch.cost.total).to eq(embedding.cost.total)
    end
  end

  # Not covered live: Azure batches need a Global-Batch deployment on the test
  # resource, and Bedrock/Vertex AI batches need real S3/GCS buckets and roles.
  # xAI is out until its batches finish again: on November 10, 2026 they stayed
  # pending for over 30 minutes without processing a request.
  [
    { provider: :gemini, model: model_for(:gemini) },
    { provider: :mistral, model: model_for(:mistral) },
    { provider: :openai, model: model_for(:openai) },
    { provider: :openrouter, model: model_for(:openrouter, :batch) },
    # Perplexity allows 1 request per second on its batch and file endpoints.
    { provider: :perplexity, model: model_for(:perplexity), max_retries: 4 }
  ].each do |model_info|
    context "with #{model_info[:provider]}/#{model_info[:model]}" do
      before { RubyLLM.config.max_retries = model_info.fetch(:max_retries, 0) }

      it 'answers staged chats and appends the answers to their conversations' do
        chats = [
          RubyLLM.chat(model: model_info[:model], provider: model_info[:provider])
                 .ask_later('What is 2 + 2? Just the number.'),
          RubyLLM.chat(model: model_info[:model], provider: model_info[:provider])
                 .ask_later('Name the largest planet in our solar system. One word.')
        ]

        batch = RubyLLM.batch(chats)

        expect(batch.id).to be_present

        wait_for batch

        expect(batch).to be_complete
        expect(batch.messages.first.content).to include('4')
        expect(batch.messages.second.content).to match(/jupiter/i)
        expect(chats.second.messages.map(&:role)).to eq(%i[user assistant])
      end
    end
  end

  context 'with moonshot/kimi-k2.6' do
    it 'answers a staged chat and appends the answer to its conversation' do
      chat = RubyLLM.chat(model: 'kimi-k2.6', provider: :moonshot).ask_later('What is 2 + 2? Just the number.')

      batch = wait_for RubyLLM.batch(chat)

      expect(batch).to be_complete
      expect(batch.messages.first.content).to include('4')
      expect(chat.messages.map(&:role)).to eq(%i[user assistant])
    end
  end

  context "with openrouter/#{model_for(:openrouter, :batch)} attachments" do
    it 'reads a public image URL' do
      image_url = 'https://raw.githubusercontent.com/crmne/ruby_llm/main/spec/fixtures/ruby.png'
      chat = RubyLLM.chat(model: model_for(:openrouter, :batch), provider: :openrouter)
                    .ask_later('What gemstone does this logo show? One word.', with: image_url)

      batch = wait_for RubyLLM.batch(chat)

      expect(batch).to be_complete
      expect(batch.messages.first.content).to match(/ruby/i)
    end
  end

  context "with openrouter/#{model_for(:openrouter, :batch_embedding)} embeddings" do
    it 'embeds staged texts and hydrates each request result' do
      model = model_for(:openrouter, :batch_embedding)
      requests = [
        RubyLLM.embed_later('Ruby is a programmer best friend', model:, provider: :openrouter),
        RubyLLM.embed_later('Batches come back within a day', model:, provider: :openrouter)
      ]

      batch = wait_for RubyLLM.batch(requests)

      expect(batch).to be_complete
      expect(batch.results.first.vectors).to all(be_a(Numeric))
      expect(batch.results.second.vectors).to all(be_a(Numeric))
      expect(batch.cost.total).to be_positive
    end
  end

  context "with openai/#{model_for(:openai, :embedding)} embeddings" do
    it 'embeds staged texts and hydrates each request result' do
      requests = [
        RubyLLM.embed_later('Ruby is a programmer best friend', model: model_for(:openai, :embedding)),
        RubyLLM.embed_later('Batches come back within a day', model: model_for(:openai, :embedding), dimensions: 256)
      ]

      batch = RubyLLM.batch(requests)

      expect(batch.id).to be_present

      wait_for batch

      expect(batch).to be_complete
      expect(batch.results.first.vectors.length).to eq(1536)
      expect(batch.results.second.vectors.length).to eq(256)
      expect(requests.first.result).to be(batch.results.first)
      expect(requests.first.result.tokens.input).to be_positive
    end
  end

  context "with anthropic/#{model_for(:anthropic)}" do
    it 'answers staged chats and appends the answers to their conversations' do
      chats = [
        RubyLLM.chat(model: model).with_instructions('Be terse.').ask_later('What is 2 + 2?'),
        RubyLLM.chat(model: model).ask_later('Name the largest planet in our solar system. One word.')
      ]

      batch = RubyLLM.batch(chats)

      expect(batch.id).to start_with('msgbatch_')
      expect(batch.status).to eq(:pending)
      expect(batch.raw_status).to eq('in_progress')

      wait_for batch

      expect(batch).to be_complete
      expect(batch.messages.first.content).to include('4')
      expect(batch.messages.second.content).to match(/jupiter/i)
      expect(batch.messages.first.tokens.input).to be_positive
      expect(chats.first.messages.map(&:role)).to eq(%i[system user assistant])
    end

    it 'reloads a batch by id and collects messages without the chats' do
      submitted = RubyLLM.batch([RubyLLM.chat(model: model).ask_later('What is 3 + 3? Just the number.')])
      wait_for submitted

      batch = described_class.find(submitted.id, provider: :anthropic)

      expect(batch).to be_complete
      expect(batch.messages.first.content).to include('6')
    end

    it 'cancels a running batch' do
      batch = RubyLLM.batch([RubyLLM.chat(model: model).ask_later('What is 5 + 5?')])

      batch.cancel

      expect(batch.status).to be_in(%i[pending succeeded cancelled])
      expect(batch.raw_status).to be_in(%w[canceling ended canceled])
    end
  end
end
