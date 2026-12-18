# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'RubyLLM::Accounting::Usage::Tracker' do
  include_context 'with configured RubyLLM'

  let(:provider) { instance_double(RubyLLM::Providers::OpenAI, slug: :openai) }
  let(:model) { RubyLLM::Model.new(id: 'test-model', name: 'Test Model', provider: 'openai') }

  def build_tracker
    RubyLLM::Accounting::Usage::Tracker.new(
      operation: :chat,
      provider: provider,
      model: model,
      config: RubyLLM.config
    )
  end

  it 'records zero tokens for attempts that never reached the provider' do
    tracker = build_tracker
    entry = tracker.start

    tracker.fail_attempt(entry, Faraday::ConnectionFailed.new(Errno::ECONNREFUSED.new))

    expect(entry.status).to eq(:failed)
    expect(entry.tokens.to_h).to eq(input_tokens: 0, output_tokens: 0)
    expect(entry).to be_usage_available
  end

  it 'records zero tokens when the refused connection arrives as a RubyLLM::ConnectionError' do
    tracker = build_tracker
    entry = tracker.start
    error = begin
      begin
        raise Faraday::ConnectionFailed, Errno::ECONNREFUSED.new
      rescue Faraday::ConnectionFailed
        raise RubyLLM::ConnectionError, 'refused'
      end
    rescue RubyLLM::ConnectionError => e
      e
    end

    tracker.fail_attempt(entry, error)

    expect(entry.tokens.to_h).to eq(input_tokens: 0, output_tokens: 0)
  end

  it 'records zero tokens for a failed TLS handshake' do
    tracker = build_tracker
    entry = tracker.start
    handshake = OpenSSL::SSL::SSLError.new('SSL_connect returned=1 errno=0 state=error: certificate verify failed')

    tracker.fail_attempt(entry, Faraday::SSLError.new(handshake))

    expect(entry.tokens.to_h).to eq(input_tokens: 0, output_tokens: 0)
  end

  it 'keeps usage unknown when the connection drops after the request was sent' do
    [Errno::ECONNRESET.new, Errno::EPIPE.new, EOFError.new('end of file reached')].each do |cause|
      tracker = build_tracker
      entry = tracker.start

      tracker.fail_attempt(entry, Faraday::ConnectionFailed.new(cause))

      expect(entry.status).to eq(:failed)
      expect(entry.tokens.to_h).to eq({})
      expect(entry).not_to be_usage_available
    end
  end

  it 'keeps usage unknown when a TLS connection breaks after the handshake' do
    tracker = build_tracker
    entry = tracker.start
    broken = OpenSSL::SSL::SSLError.new('SSL_read: unexpected eof while reading')

    tracker.fail_attempt(entry, Faraday::SSLError.new(broken))

    expect(entry).not_to be_usage_available
  end

  it 'keeps usage unknown once the stream delivered a chunk' do
    tracker = build_tracker
    entry = tracker.start
    tracker.observe(RubyLLM::Chunk.new(role: :assistant, content: 'Hello'))

    tracker.fail_attempt(entry, Faraday::ConnectionFailed.new(Errno::ECONNREFUSED.new))

    expect(entry).not_to be_usage_available
  end

  it 'retains absent model identity and unknown token accounting for model-free operations' do
    tracker = RubyLLM::Accounting::Usage::Tracker.new(
      operation: :moderation, provider: provider, model: nil, config: RubyLLM.config
    )
    entry = tracker.start
    result = RubyLLM::Moderation.new(id: 'request', model: nil, results: [])
    tracker.succeed(result)

    expect(entry.to_h).to include(model: nil, status: :succeeded, tokens: {})
    expect(result.ruby_llm_usage_entries).to eq([entry])
    expect(result.cost.total).to be_nil

    refused = tracker.start
    response = Struct.new(:status).new(403)
    tracker.fail_attempt(refused, RubyLLM::ForbiddenError.new('Not allowed', response:))
    expect(refused.to_h).to include(model: nil, status: :failed, tokens: {})
  end

  it 'keeps the usage a response reported when the attempt then fails' do
    tracker = build_tracker
    entry = tracker.start
    tracker.observe_tokens(RubyLLM::Tokens.new(input: 133, output: 0))
    response = Struct.new(:status, :body).new(200, {})

    tracker.fail_attempt(entry, RubyLLM::ContentFilterError.new('Blocked', response:))

    expect(entry.status).to eq(:failed)
    expect(entry.tokens.to_h).to eq(input_tokens: 133, output_tokens: 0)
  end

  it 'records zero tokens for attempts the provider refused' do
    tracker = build_tracker
    entry = tracker.start
    response = Struct.new(:status, :body).new(429, '')

    tracker.fail_attempt(entry, RubyLLM::RateLimitError.new('rate limit exceeded', response: response))

    expect(entry.status).to eq(:failed)
    expect(entry.tokens.to_h).to eq(input_tokens: 0, output_tokens: 0)
    expect(entry).to be_usage_available
  end

  it 'records usage another model ran up ahead of the attempt' do
    tracker = build_tracker
    attempt = tracker.start

    tracker.add(model: model_for(:openai), tokens: RubyLLM::Tokens.new(input: 8, output: 3))

    added, last = tracker.entries
    expect(last).to equal(attempt)
    expect(added.to_h).to include(model: model_for(:openai), status: :succeeded)
    expect(added.tokens.to_h).to eq(input_tokens: 8, output_tokens: 3)
  end

  it 'prices a call whose first attempt was rate limited' do
    tracker = RubyLLM::Accounting::Usage::Tracker.new(
      operation: :chat,
      provider: provider,
      model: RubyLLM.models.find(model_for(:openai, :temperature)),
      config: RubyLLM.config
    )
    refused = tracker.start
    response = Struct.new(:status, :body).new(429, '')
    tracker.fail_attempt(refused, RubyLLM::RateLimitError.new('rate limit exceeded', response: response))
    tracker.start
    result = RubyLLM::Message.new(role: :assistant, content: 'hi', model: model_for(:openai, :temperature),
                                  input_tokens: 10, output_tokens: 4)

    tracker.succeed(result)

    expect(result.cost.total).to be_positive
  end

  it 'prices a chat whose first attempt failed with a server error' do
    tracker = RubyLLM::Accounting::Usage::Tracker.new(
      operation: :chat,
      provider: provider,
      model: RubyLLM.models.find(model_for(:openai, :temperature)),
      config: RubyLLM.config
    )
    failed = tracker.start
    response = Struct.new(:status, :body).new(500, '')
    tracker.fail_attempt(failed, RubyLLM::ServerError.new('Internal server error', response:))
    tracker.start
    result = RubyLLM::Message.new(role: :assistant, content: 'hi', model: model_for(:openai, :temperature),
                                  input_tokens: 10, output_tokens: 4)
    tracker.succeed(result)
    chat = RubyLLM.chat(model: model_for(:openai, :temperature))
    chat.usage_entries = tracker.entries

    expect(failed.tokens.to_h).to eq(input_tokens: 0, output_tokens: 0)
    expect(chat.cost.total).to eq(result.cost.total).and be_positive
  end

  it 'keeps usage unknown for a server error after the stream delivered a chunk' do
    tracker = build_tracker
    entry = tracker.start
    tracker.observe(RubyLLM::Chunk.new(role: :assistant, content: 'Hello'))
    response = Struct.new(:status, :body).new(500, '')

    tracker.fail_attempt(entry, RubyLLM::ServerError.new('Internal server error', response:))

    expect(entry).not_to be_usage_available
  end

  it 'prices against the requested model when the provider echoes an unregistered id' do
    tracker = RubyLLM::Accounting::Usage::Tracker.new(
      operation: :chat,
      provider: provider,
      model: RubyLLM.models.find(model_for(:openai, :temperature)),
      config: RubyLLM.config
    )
    entry = tracker.start
    result = RubyLLM::Message.new(role: :assistant, content: 'hi', model: 'gpt-5.4-nano-2099-01-01',
                                  input_tokens: 10, output_tokens: 4)

    tracker.succeed(result)

    expect(entry.cost.total).to be_positive
    expect(result.cost.total).to eq(entry.cost.total)
  end

  it 'keeps tokens unknown for attempts that may have been billed' do
    tracker = build_tracker
    entry = tracker.start

    tracker.fail_attempt(entry, Faraday::TimeoutError.new('execution expired'))

    expect(entry.status).to eq(:failed)
    expect(entry.tokens.to_h).to be_empty
    expect(entry).not_to be_usage_available
  end

  describe 'provider-specific message pricing' do
    let(:provider) { instance_double(RubyLLM::Provider, slug: 'custom') }
    let(:other_model) do
      RubyLLM::Model.new(
        id: 'z-ai/glm-5.3-flash', provider: 'openrouter',
        pricing: { text_tokens: { standard: { input_per_million: 0.075, output_per_million: 0.25 } } }
      )
    end
    let(:model) do
      RubyLLM::Model.new(
        id: other_model.id, provider: 'custom',
        pricing: { text_tokens: { standard: { input_per_million: 0.2, output_per_million: 0.5 } } }
      )
    end
    let(:registry) { RubyLLM::Models.new([other_model, model]) }
    let(:result) do
      RubyLLM::Message.new(role: :assistant, content: 'ok', model: model.id, input_tokens: 19, output_tokens: 17)
    end

    before { allow(RubyLLM).to receive(:models).and_return(registry) }

    it 'replaces a providerless lookup before recording the cost' do
      expect(result.model_info).to eq(other_model)
      tracker = build_tracker
      entry = tracker.start

      tracker.succeed(result)

      expect(result.model_info).to eq(model)
      expect(entry.provider).to eq('custom')
      expect(entry.cost.total).to be_within(1e-12).of(0.0000123)
      expect(result.cost.total).to eq(entry.cost.total)
    end

    it 'falls back to the requested model when only another provider knows the echoed id' do
      result = RubyLLM::Message.new(role: :assistant, content: 'ok', model: 'gpt-4.1',
                                    input_tokens: 19, output_tokens: 17)
      registry.all_including_unlisted << RubyLLM::Model.new(other_model.to_h.merge(id: result.model))
      tracker = build_tracker
      entry = tracker.start

      tracker.succeed(result)

      expect(result.model).to eq('gpt-4.1')
      expect(result.model_info).to eq(model)
      expect(entry.cost.total).to be_within(1e-12).of(0.0000123)
    end

    it 'keeps the requested model when the configuration prices it, whatever id the provider echoes' do
      echoed_model = RubyLLM::Model.new(other_model.to_h.merge(id: 'gpt-4.1', provider: 'custom'))
      registry.all_including_unlisted << echoed_model
      RubyLLM.config.price model.id,
                           provider: :custom,
                           text_tokens: { standard: { input_per_million: 1, output_per_million: 2 } }
      result = RubyLLM::Message.new(role: :assistant, content: 'ok', model: echoed_model.id,
                                    input_tokens: 1_000_000, output_tokens: 1_000_000)
      tracker = build_tracker
      entry = tracker.start

      tracker.succeed(result)

      expect(result.model_info).to eq(model)
      expect(entry.cost.total).to eq(3)
    end

    it 'looks the echoed model up when no model was requested' do
      tracker = RubyLLM::Accounting::Usage::Tracker.new(operation: :chat, provider:, model: nil,
                                                        config: RubyLLM.config)
      tracker.start

      tracker.succeed(result)

      expect(result.model_info).to eq(model)
    end

    it 'uses a different echoed model when it belongs to the same provider' do
      echoed_model = RubyLLM::Model.new(other_model.to_h.merge(id: 'gpt-4.1', provider: 'custom'))
      registry.all_including_unlisted << echoed_model
      result = RubyLLM::Message.new(role: :assistant, content: 'ok', model: echoed_model.id,
                                    input_tokens: 19, output_tokens: 17)
      tracker = build_tracker
      entry = tracker.start

      tracker.succeed(result)

      expect(result.model_info).to eq(echoed_model)
      expect(entry.cost.total).to eq(echoed_model.cost_for(result.tokens).total)
    end

    [0.0, 0.0042].each do |amount|
      it "preserves a provider-reported cost of #{amount}" do
        result = RubyLLM::Message.new(role: :assistant, content: 'ok', model: model.id,
                                      input_tokens: 19, output_tokens: 17, reported_cost: amount)
        tracker = build_tracker
        entry = tracker.start

        tracker.succeed(result)

        expect(result.model_info).to eq(model)
        expect(entry.cost.total).to eq(amount)
        expect(result.cost.total).to eq(amount)
      end
    end

    it 'preserves an explicitly supplied cost' do
      result = RubyLLM::Message.new(role: :assistant, content: 'ok', model: model.id,
                                    input_tokens: 19, output_tokens: 17, cost: { total: 0.003 })
      tracker = build_tracker
      entry = tracker.start

      tracker.succeed(result)

      expect(entry.cost.total).to eq(0.003)
      expect(result.cost.total).to eq(0.003)
    end

    it 'preserves a detailed image cost when output pricing is incomplete' do
      image_model = RubyLLM::Model.new(
        id: 'gemini-3.1-flash-lite-image', name: 'Nano Banana 2 Lite', provider: 'gemini',
        pricing: {
          text_tokens: { standard: { input_per_million: 0.5 } },
          images: { standard: { output_per_million: 30.0 } }
        }
      )
      result = RubyLLM::Image.new(
        data: 'aW1hZ2U=', model: image_model.id,
        usage: {
          'input_tokens' => 10,
          'output_tokens' => 9,
          'output_tokens_details' => { 'text_tokens' => 4, 'image_tokens' => 5 }
        }
      )
      tracker = RubyLLM::Accounting::Usage::Tracker.new(
        operation: :image,
        provider: instance_double(RubyLLM::Provider, slug: :gemini),
        model: image_model,
        config: RubyLLM.config
      )
      entry = tracker.start

      tracker.succeed(result)

      expect(entry.cost.output).to be_nil
      expect(entry.cost.total).to be_nil
    end

    it 'leaves missing provider pricing unknown' do
      unpriced_model = RubyLLM::Model.new(model.to_h.merge(pricing: {}))
      registry.all_including_unlisted.replace([other_model, unpriced_model])
      tracker = RubyLLM::Accounting::Usage::Tracker.new(
        operation: :chat, provider: provider, model: unpriced_model, config: RubyLLM.config
      )
      entry = tracker.start

      tracker.succeed(result)

      expect(result.model_info).to eq(unpriced_model)
      expect(entry.cost.total).to be_nil
      expect(result.cost.total).to be_nil
    end
  end

  describe 'provider-specific operation pricing' do
    def priced_model(id, provider, rate)
      price = { standard: { input_per_million: rate, output_per_million: rate * 4 } }
      pricing = %i[text_tokens audio_tokens embeddings images].to_h { |category| [category, price] }
      RubyLLM::Model.new(id:, provider:, pricing:)
    end

    def track(operation, result, provider:, other:)
      id = Array(result).first.model
      model = priced_model(id, provider, 1.0)
      allow(RubyLLM).to receive(:models).and_return(RubyLLM::Models.new([priced_model(id, other, 0.5), model]))
      tracker = RubyLLM::Accounting::Usage::Tracker.new(
        operation:, provider: instance_double(RubyLLM::Provider, slug: provider), model:, config: RubyLLM.config
      )
      entry = tracker.start
      tracker.succeed(result)
      [entry, model]
    end

    it 'prices a transcription with the model of the provider that transcribed it' do
      result = RubyLLM::Transcription.new(text: 'ok', model: model_for(:vertexai, :transcription),
                                          input_tokens: 1000, output_tokens: 500)

      entry, model = track(:transcription, result, provider: 'vertexai', other: 'gemini')

      expect(result.model_info).to eq(model)
      expect(entry.cost.total).to be_within(1e-12).of(0.003)
      expect(result.cost.total).to eq(entry.cost.total)
    end

    it 'prices an embedding with the model of the provider that embedded it' do
      result = RubyLLM::Embedding.new(vectors: [0.1, 0.2], model: model_for(:gemini, :embedding), input_tokens: 1000)

      entry, model = track(:embedding, result, provider: 'vertexai', other: 'gemini')

      expect(result.model_info).to eq(model)
      expect(entry.cost.total).to be_within(1e-12).of(0.001)
      expect(result.cost.total).to eq(entry.cost.total)
    end

    it 'prices speech with the model of the provider that generated it' do
      result = RubyLLM::Speech.new(data: 'audio', model: model_for(:azure, :azure_speech),
                                   input_tokens: 1000, output_tokens: 500)

      entry, model = track(:speech, result, provider: 'azure', other: 'openai')

      expect(result.model_info).to eq(model)
      expect(entry.cost.total).to be_within(1e-12).of(0.003)
      expect(result.cost.total).to eq(entry.cost.total)
    end

    it 'prices every image with the model of the provider that generated it' do
      images = [
        RubyLLM::Image.new(data: 'aW1hZ2U=', model: model_for(:vertexai, :image),
                           usage: { 'input_tokens' => 1000, 'output_tokens' => 500 }),
        RubyLLM::Image.new(data: 'aW1hZ2U=', model: model_for(:vertexai, :image))
      ]

      entry, model = track(:image, images, provider: 'vertexai', other: 'gemini')

      expect(images.map(&:model_info)).to eq([model, model])
      expect(entry.cost.total).to be_within(1e-12).of(0.003)
      expect(images.first.cost.total).to eq(entry.cost.total)
    end

    it 'prices a rerank with the model of the provider that ranked it' do
      result = RubyLLM::Rerank.new(results: [], model: model_for(:cohere, :rerank), input_tokens: 1000)

      entry, model = track(:rerank, result, provider: 'custom', other: 'cohere')

      expect(result.model_info).to eq(model)
      expect(entry.cost.total).to be_within(1e-12).of(0.001)
      expect(result.cost.total).to eq(entry.cost.total)
    end
  end

  it 'recognizes an exact cost even when token counts are unavailable' do
    entry = RubyLLM::Accounting::Usage::Entry.new(
      operation: :chat,
      provider: 'openrouter',
      model: 'test-model',
      cost: RubyLLM::Cost.from_h({ total: 0.0042 })
    )
    message = RubyLLM::Message.new(role: :assistant, content: 'hi', usage_entries: [entry])
    chat = RubyLLM.chat(model: model_for(:openai, :temperature))
    chat.usage_entries = [entry]

    expect(entry).to be_cost_available
    expect(entry).not_to be_usage_available
    expect(message.cost.total).to eq(0.0042)
    expect(chat.cost.total).to eq(0.0042)
  end

  it 'keeps aggregate cost unknown when any potentially billed attempt is unknown' do
    known = RubyLLM::Accounting::Usage::Entry.new(
      operation: :chat,
      provider: 'openrouter',
      model: 'test-model',
      cost: RubyLLM::Cost.from_h({ total: 0.0042 })
    )
    unknown = RubyLLM::Accounting::Usage::Entry.new(
      operation: :chat,
      provider: 'openrouter',
      model: 'test-model',
      status: :failed
    )
    chat = RubyLLM.chat(model: model_for(:openai, :temperature))
    chat.usage_entries = [known, unknown]

    expect(chat.cost.total).to be_nil
  end

  it 'keeps stream tokens observed before a never-sent classification' do
    tracker = build_tracker
    entry = tracker.start
    tracker.observe(RubyLLM::Chunk.new(role: :assistant, content: 'partial', input_tokens: 7))

    tracker.fail_attempt(entry, Faraday::ConnectionFailed.new('reset'))

    expect(entry.tokens.to_h).to eq(input_tokens: 7)
  end

  it 'prices a streaming attempt only when its cost is read' do
    tracker = build_tracker
    entry = tracker.start
    allow(RubyLLM::Cost).to receive(:new).and_call_original

    3.times { tracker.observe(RubyLLM::Chunk.new(role: :assistant, content: 'part', output_tokens: 4)) }

    expect(RubyLLM::Cost).not_to have_received(:new)
    expect(entry.cost.total).to be_nil
    expect(RubyLLM::Cost).to have_received(:new).with(tokens: entry.tokens).once
  end

  it 'refuses an unknown operation or status' do
    expect do
      RubyLLM::Accounting::Usage::Entry.new(operation: :telepathy, provider: 'openai', model: 'm')
    end.to raise_error(ArgumentError, 'Unknown usage operation: :telepathy')

    expect do
      RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model: 'm', status: :maybe)
    end.to raise_error(ArgumentError, 'Unknown usage status: :maybe')
  end

  it 'summarizes an entry for inspection' do
    entry = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai',
                                                  model: model_for(:openai, :temperature))

    expect(entry.inspect).to include('chat', 'openai', model_for(:openai, :temperature), 'pending')
    expect(entry.to_h).to include(operation: :chat, provider: 'openai', model: model_for(:openai, :temperature),
                                  status: :pending)
  end

  it 'records a cancelled attempt as cancelled' do
    tracker = build_tracker
    entry = tracker.start

    tracker.fail_attempt(entry, RubyLLM::CancelledError.new('stopped'))

    expect(entry).to be_cancelled
  end

  it 'records an attempt that a non-StandardError interrupts as cancelled' do
    stub_request(:post, /api\.openai\.com/).to_raise(Interrupt)
    chat = RubyLLM.chat(model: model_for(:openai), provider: :openai)

    expect { chat.ask('Hello') }.to raise_error(Interrupt)
    expect(chat.usage_entries.map(&:status)).to eq([:cancelled])
    expect(chat.usage_entries.first.tokens.to_h).to be_empty
  end

  it 'records one cancelled usage event when an async task stops during a request' do
    instrumenter = CaptureInstrumenter.new
    context = RubyLLM.context { |config| config.instrumenter = instrumenter }
    chat = context.chat(model: model_for(:openai), provider: :openai)

    in_reactor do |task|
      task.with_timeout(2) do
        stub_request(:post, /api\.openai\.com/).to_raise(Async::Stop)
        child = task.async { chat.ask('Hello') }
        child.wait

        expect(child).to be_stopped
      ensure
        child&.stop
      end
    end

    usages = instrumenter.events.filter_map { |name, payload| payload if name == 'usage.ruby_llm' }
    expect(usages.map { |event| event[:status] }).to eq([:cancelled])
    expect(chat.usage_entries.map(&:status)).to eq([:cancelled])
    expect(chat.messages.map(&:role)).to eq([:user])
    expect(a_request(:post, /api\.openai\.com/)).to have_been_made.once
  end

  it 'ignores a second failure for an attempt that already finished' do
    tracker = build_tracker
    entry = tracker.start
    tracker.fail_attempt(entry, Faraday::ConnectionFailed.new('reset'))

    expect { tracker.fail_attempt(entry, Faraday::TimeoutError.new('late')) }.not_to change(entry, :status)
    expect { tracker.fail_attempt(nil, Faraday::TimeoutError.new('late')) }.not_to raise_error
  end

  it 'fails every attempt still in flight' do
    tracker = build_tracker
    first = tracker.start
    second = tracker.start

    tracker.fail_pending(Faraday::ConnectionFailed.new('reset'))

    expect([first, second]).to all(be_failed)
  end

  it 'ignores a chunk when nothing is in flight' do
    tracker = build_tracker

    expect { tracker.observe(RubyLLM::Chunk.new(role: :assistant, content: 'x')) }.not_to raise_error
  end

  it 'ignores an observation that carries no tokens' do
    tracker = build_tracker
    entry = tracker.start

    tracker.observe(Object.new)

    expect(entry.tokens.to_h).to be_empty
  end

  it 'attaches the ledger to a result even when no attempt was recorded' do
    tracker = build_tracker
    result = RubyLLM::Message.new(role: :assistant, content: 'hi')

    expect(tracker.succeed(result)).to equal(result)
    expect(result.ruby_llm_usage_entries).to be_empty
  end

  it 'credits only the last attempt with the tokens the call used' do
    tracker = build_tracker
    retried = tracker.start
    final = tracker.start
    result = RubyLLM::Message.new(role: :assistant, content: 'hi', input_tokens: 10, output_tokens: 4)

    tracker.succeed(result)

    expect(retried.tokens.to_h).to be_empty
    expect(final.tokens.input).to eq(10)
    expect(result.ruby_llm_usage_entries).to eq([retried, final])
  end
end
