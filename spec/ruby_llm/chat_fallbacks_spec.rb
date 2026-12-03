# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  class FallbackSpecProvider # rubocop:disable Lint/ConstantDefinitionInBlock,RSpec/LeakyConstantDeclaration
    attr_reader :slug, :name, :connection

    def initialize(slug)
      @slug = slug
      @name = 'Fallback Spec Provider'
      @connection = Object.new
    end

    def preprocess_messages(messages, **)
      messages
    end

    def discard_missing_uploads(*, **)
      []
    end
  end

  before do
    allow(RubyLLM::Models).to receive(:resolve).and_call_original
    allow(RubyLLM::Provider).to receive(:resolve!).and_call_original
    stub_model_resolution('primary-model', nil, primary_model, primary_provider)
    stub_model_resolution('fallback-model', nil, fallback_model, fallback_provider)
    stub_model_resolution('fallback-model', :anthropic, fallback_model, fallback_provider)
    stub_model_resolution('second-fallback-model', nil, second_fallback_model, second_fallback_provider)
    stub_provider_resolution('anthropic', fallback_provider)
    stub_provider_resolution('openrouter', second_fallback_provider)
  end

  def model_info(id, provider)
    RubyLLM::Model.new(id: id, name: id, provider: provider)
  end

  def primary_provider
    @primary_provider ||= FallbackSpecProvider.new(:openai)
  end

  def fallback_provider
    @fallback_provider ||= FallbackSpecProvider.new(:anthropic)
  end

  def second_fallback_provider
    @second_fallback_provider ||= FallbackSpecProvider.new(:openrouter)
  end

  def primary_model
    @primary_model ||= model_info('primary-model', 'openai')
  end

  def fallback_model
    @fallback_model ||= model_info('fallback-model', 'anthropic')
  end

  def second_fallback_model
    @second_fallback_model ||= model_info('second-fallback-model', 'openrouter')
  end

  def stub_model_resolution(id, provider, model, provider_instance)
    allow(RubyLLM::Models).to receive(:resolve)
      .with(id, provider: provider, assume_model_exists: false, config: anything)
      .and_return([model, provider_instance])
  end

  def stub_provider_resolution(provider, provider_instance)
    provider_class = Class.new
    allow(provider_class).to receive(:new).and_return(provider_instance)
    allow(RubyLLM::Provider).to receive(:resolve!).with(provider).and_return(provider_class)
  end

  def raise_after_reply(error)
    instrumenter = CaptureInstrumenter.new
    allow(instrumenter).to receive(:instrument).and_wrap_original do |original, name, payload, &block|
      result = original.call(name, payload, &block)
      raise error if name == 'chat.ruby_llm' && payload[:response]

      result
    end
    RubyLLM.config.instrumenter = instrumenter
  end

  it 'stores ordered fallback models' do
    chat = described_class.new(model: 'primary-model')

    chat.with_fallbacks('fallback-model', second_fallback_model)

    expect(chat.fallbacks.map(&:id)).to eq(%w[fallback-model second-fallback-model])
    expect(chat.fallbacks.last.provider).to eq('openrouter')
    expect(chat.fallback_errors).to eq(RubyLLM::Fallback::DEFAULT_ERRORS)
  end

  it 'clears fallback models with with_fallbacks(nil)' do
    chat = described_class.new(model: 'primary-model')
                          .with_fallbacks('fallback-model', on: [RubyLLM::RateLimitError])

    chat.with_fallbacks(nil)

    expect(chat.fallbacks).to be_empty
    expect(chat.fallback_errors).to eq(RubyLLM::Fallback::DEFAULT_ERRORS)
  end

  it 'falls back on transient errors and restores the primary model' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model')
    allow(primary_provider).to receive(:complete)
      .and_raise(RubyLLM::ServiceUnavailableError.new('primary down'))
    allow(fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'from fallback', model: 'fallback-model'))

    chat.ask_later('Hello')
    response = chat.generate

    expect(response.content).to eq('from fallback')
    expect(chat.model).to eq(primary_model)
    expect(chat.provider).to eq(primary_provider)
    expect(chat.messages.last.model).to eq('fallback-model')
  end

  it 'links failed fallback attempts to the response they ultimately produce' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model')
    error = RubyLLM::ServiceUnavailableError.new('primary down')
    allow(primary_provider).to receive(:complete) do |_messages, usage_recorder:, **|
      tracker = RubyLLM::Accounting::Usage::Tracker.new(
        operation: :chat,
        provider: primary_provider,
        model: primary_model,
        config: RubyLLM.config,
        on_finish: usage_recorder
      )
      entry = tracker.start
      tracker.fail_attempt(entry, error)
      raise error
    end
    allow(fallback_provider).to receive(:complete) do |_messages, **|
      RubyLLM::Message.new(
        role: :assistant, content: 'from fallback', model: 'fallback-model', input_tokens: 4, output_tokens: 2
      )
    end

    response = chat.ask('Hello')

    entries = response.ruby_llm_usage_entries
    expect(entries.map(&:status)).to eq(%i[failed succeeded])
    expect(entries.map(&:model)).to eq(%w[primary-model fallback-model])
    expect(entries.map(&:message)).to all(equal(response))
    expect(chat.usage_entries).to eq(entries)
    expect(response.tokens.to_h).to eq(input_tokens: 4, output_tokens: 2)
    expect(response).not_to respond_to(:usage)
    expect(chat.tokens.to_h).to eq(input_tokens: 4, output_tokens: 2)
    expect(chat).not_to respond_to(:usage)
  end

  it 'tries fallback models in order' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model', 'second-fallback-model')
    allow(primary_provider).to receive(:complete)
      .and_raise(RubyLLM::RateLimitError.new('primary rate limited'))
    allow(fallback_provider).to receive(:complete)
      .and_raise(RubyLLM::OverloadedError.new('fallback overloaded'))
    allow(second_fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'second fallback'))

    chat.ask_later('Hello')
    response = chat.generate

    expect(response.content).to eq('second fallback')
    expect(primary_provider).to have_received(:complete).once
    expect(fallback_provider).to have_received(:complete).once
    expect(second_fallback_provider).to have_received(:complete).once
  end

  it 'reports a deprecated fallback given as a Model' do
    retiring = RubyLLM::Model.new(id: 'retiring-fallback-model', provider: 'anthropic',
                                  metadata: { shutdown_date: '2999-01-01' })
    chat = described_class.new(model: 'primary-model').with_fallbacks(retiring)
    allow(primary_provider).to receive(:complete).and_raise(RubyLLM::RateLimitError.new('primary rate limited'))
    allow(fallback_provider).to receive(:complete)
    RubyLLM.config.model_deprecation_behavior = :raise

    chat.ask_later('Hello')

    expect { chat.generate }.to raise_error(RubyLLM::DeprecationError, /retiring-fallback-model is deprecated/)
    expect(fallback_provider).not_to have_received(:complete)
  ensure
    RubyLLM.config.model_deprecation_behavior = :silence
  end

  it 'skips a fallback it cannot use and tries the next one' do
    allow(RubyLLM::Models).to receive(:resolve).with('missing-model', any_args)
                                               .and_raise(RubyLLM::ModelNotFoundError, 'Unknown model')
    chat = described_class.new(model: 'primary-model').with_fallbacks('missing-model', 'second-fallback-model')
    allow(primary_provider).to receive(:complete).and_raise(RubyLLM::ServerError, 'first down')
    allow(second_fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'second answer', model: 'second-fallback-model'))

    expect(chat.ask('Hello').content).to eq('second answer')
  end

  it 'skips a fallback it cannot ask to think and tries the next one' do
    chat = described_class.new(model: 'primary-model').with_thinking
                          .with_fallbacks('fallback-model', 'second-fallback-model')
    [primary_model, second_fallback_model].each do |model|
      allow(model).to receive(:reasoning_options).and_return([{ type: 'toggle' }])
    end
    allow(primary_provider).to receive(:complete).and_raise(RubyLLM::ServerError, 'first down')
    allow(fallback_provider).to receive(:complete)
    allow(second_fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'second answer', model: 'second-fallback-model'))

    expect(chat.ask('Hello').content).to eq('second answer')
    expect(chat.model).to eq(primary_model)
    expect(fallback_provider).not_to have_received(:complete)
  end

  it 'raises the provider error when no fallback is usable' do
    allow(RubyLLM::Models).to receive(:resolve).with('unkeyed-model', any_args)
                                               .and_raise(RubyLLM::ConfigurationError, 'Missing key')
    chat = described_class.new(model: 'primary-model').with_fallbacks('unkeyed-model')
    allow(primary_provider).to receive(:complete).and_raise(RubyLLM::ServerError, 'first down')

    expect { chat.ask('Hello') }.to raise_error(RubyLLM::ServerError, 'first down')
    expect(chat.model.id).to eq('primary-model')
  end

  it 'does not fallback on non-transient errors' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model')
    allow(primary_provider).to receive(:complete)
      .and_raise(RubyLLM::BadRequestError.new('bad request'))
    allow(fallback_provider).to receive(:complete)

    chat.ask_later('Hello')

    expect { chat.generate }.to raise_error(RubyLLM::BadRequestError)
    expect(fallback_provider).not_to have_received(:complete)
  end

  it 'falls back on configured errors' do
    chat = described_class.new(model: 'primary-model')
                          .with_fallbacks('fallback-model', on: RubyLLM::BadRequestError)
    allow(primary_provider).to receive(:complete)
      .and_raise(RubyLLM::BadRequestError.new('bad request'))
    allow(fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'ok'))

    chat.ask_later('Hello')
    response = chat.generate

    expect(response.content).to eq('ok')
    expect(chat.fallback_errors).to eq([RubyLLM::BadRequestError])
  end

  it 'does not fall back when the chat is cancelled' do
    chat = described_class.new(model: 'primary-model')
                          .with_fallbacks('fallback-model', on: StandardError)
    allow(primary_provider).to receive(:complete) do |_messages, **_kwargs, &block|
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'primary partial', model: 'primary-model'))
      RubyLLM::Message.new(role: :assistant, content: 'primary partial', model: 'primary-model')
    end
    allow(fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'from fallback', model: 'fallback-model'))

    replies = []
    chat.after_message { |message| replies << message }
    chat.ask_later('Hello')

    expect { chat.generate { chat.cancel } }.to raise_error(RubyLLM::CancelledError)
    expect(fallback_provider).not_to have_received(:complete)
    expect(chat.messages.select(&:cancelled?).map(&:content)).to eq(['primary partial'])
    expect(replies.map(&:content)).to eq(['primary partial'])
  end

  it 'does not fall back when the streaming block raises' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model', on: StandardError)
    allow(primary_provider).to receive(:complete) do |_messages, **_options, &block|
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'partial', model: 'primary-model'))
    end
    allow(fallback_provider).to receive(:complete)
    chunks = []

    chat.ask_later('Hello')

    expect do
      chat.generate do |chunk|
        chunks << chunk.content
        raise Faraday::TimeoutError, 'the page went away'
      end
    end.to raise_error(Faraday::TimeoutError, 'the page went away')
    expect(chunks).to eq(['partial'])
    expect(fallback_provider).not_to have_received(:complete)
  end

  it 'does not fall back when a message callback raises' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model')
    allow(primary_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'answer', model: 'primary-model'))
    allow(fallback_provider).to receive(:complete)
    chat.after_message { |message| raise RubyLLM::RateLimitError, 'audit' if message.role == :assistant }

    expect { chat.ask('Hello') }.to raise_error(RubyLLM::RateLimitError, 'audit')
    expect(chat.messages.map(&:content)).to eq(%w[Hello answer])
    expect(fallback_provider).not_to have_received(:complete)
  end

  it 'reports a fallback as succeeded when after_message raises on its reply' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model', 'second-fallback-model')
    allow(primary_provider).to receive(:complete).and_raise(RubyLLM::ServerError, 'down')
    allow(fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'fallback answer', model: 'fallback-model'))
    allow(second_fallback_provider).to receive(:complete)
    after_events = []
    chat.after_message { |message| raise RubyLLM::RateLimitError, 'audit' if message.role == :assistant }
    chat.after_fallback { |event| after_events << event }

    expect { chat.ask('Hello') }.to raise_error(RubyLLM::RateLimitError, 'audit')
    expect(chat.messages.map(&:content)).to eq(['Hello', 'fallback answer'])
    expect(after_events.size).to eq(1)
    expect(after_events.first).to be_succeeded
    expect(after_events.first).not_to be_failed
    expect(after_events.first.response.content).to eq('fallback answer')
    expect(after_events.first.fallback_error).to be_nil
    expect(second_fallback_provider).not_to have_received(:complete)
  end

  it 'reports a failed fallback as failed after an earlier request succeeded' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model')
    primary_calls = 0
    allow(primary_provider).to receive(:complete) do
      primary_calls += 1
      raise RubyLLM::ServerError, 'down' if primary_calls > 1

      RubyLLM::Message.new(role: :assistant, content: 'first answer', model: 'primary-model')
    end
    allow(fallback_provider).to receive(:complete).and_raise(RubyLLM::ServerError, 'also down')
    after_events = []
    chat.after_fallback { |event| after_events << event }

    chat.ask('Hello')
    expect { chat.ask('Again') }.to raise_error(RubyLLM::ServerError, 'also down')
    expect(after_events.size).to eq(1)
    expect(after_events.first).to be_failed
    expect(after_events.first.response).to be_nil
  end

  it 'keeps a recorded fallback reply when a subscriber raises after it' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model', 'second-fallback-model')
    allow(primary_provider).to receive(:complete).and_raise(RubyLLM::ServerError, 'down')
    allow(fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'fallback answer', model: 'fallback-model'))
    allow(second_fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'second answer', model: 'second-fallback-model'))
    after_events = []
    chat.after_fallback { |event| after_events << event }
    raise_after_reply(RubyLLM::RateLimitError.new('subscriber'))

    expect { chat.ask('Hello') }.to raise_error(RubyLLM::RateLimitError, 'subscriber')
    expect(chat.messages.map(&:content)).to eq(['Hello', 'fallback answer'])
    expect(after_events.map { |event| event.response&.content }).to eq(['fallback answer'])
    expect(after_events.first).to be_succeeded
    expect(second_fallback_provider).not_to have_received(:complete)
  end

  it 'does not fall back when a subscriber raises after the primary model replied' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model')
    allow(primary_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'answer', model: 'primary-model'))
    allow(fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'second answer', model: 'fallback-model'))
    raise_after_reply(RubyLLM::RateLimitError.new('subscriber'))

    expect { chat.ask('Hello') }.to raise_error(RubyLLM::RateLimitError, 'subscriber')
    expect(chat.messages.map(&:content)).to eq(%w[Hello answer])
    expect(fallback_provider).not_to have_received(:complete)
  end

  it 'does not retry without a parameter when a subscriber raises after the reply' do
    chat = described_class.new(model: 'primary-model').with_temperature(0.2).with_fallbacks(drop_unsupported: true)
    allow(primary_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'answer', model: 'primary-model'))
    raise_after_reply(RubyLLM::UnsupportedParameterError.new('subscriber', parameter: :temperature))

    expect { chat.ask('Hello') }.to raise_error(RubyLLM::UnsupportedParameterError, 'subscriber')
    expect(chat.messages.map(&:content)).to eq(%w[Hello answer])
    expect(primary_provider).to have_received(:complete).once
  end

  it 'forgets a recorded reply once the request ends with an error' do
    chat = described_class.new(model: 'primary-model').with_fallbacks(drop_unsupported: true)
    allow(primary_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'answer', model: 'primary-model'))
    raise_after_reply(RubyLLM::RateLimitError.new('subscriber'))

    expect { chat.ask('Hello') }.to raise_error(RubyLLM::RateLimitError, 'subscriber')
    expect(chat.instance_variable_get(:@generated_response)).to be_nil
  end

  it 'falls back after a reply recorded before fallbacks were configured' do
    chat = described_class.new(model: 'primary-model')
    primary_replies = [RubyLLM::Message.new(role: :assistant, content: 'first answer', model: 'primary-model')]
    allow(primary_provider).to receive(:complete) do
      primary_replies.shift || raise(RubyLLM::ServerError, 'down')
    end
    allow(fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'fallback answer', model: 'fallback-model'))

    chat.ask('Hello')
    chat.with_fallbacks('fallback-model')

    expect(chat.ask('Again').content).to eq('fallback answer')
  end

  it 'reports a fallback once and does not fall back again when after_fallback raises' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model', 'second-fallback-model')
    allow(primary_provider).to receive(:complete).and_raise(RubyLLM::ServerError, 'down')
    allow(fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'answer', model: 'fallback-model'))
    allow(second_fallback_provider).to receive(:complete)
    reported = []
    chat.after_fallback do |fallback|
      reported << fallback.id
      raise RubyLLM::RateLimitError, 'audit'
    end

    expect { chat.ask('Hello') }.to raise_error(RubyLLM::RateLimitError, 'audit')
    expect(reported).to eq(['fallback-model'])
    expect(second_fallback_provider).not_to have_received(:complete)
  end

  it 'leaves the retries of requests made in callbacks and streaming blocks as configured' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model')
    ready = -> { Fiber[RubyLLM::Transport::Connection::FALLBACK_KEY] }
    in_request = []
    in_application = []
    allow(primary_provider).to receive(:complete) do |*, **, &stream|
      stream.call(RubyLLM::Chunk.new(role: :assistant, content: 'answer', model: 'primary-model'))
      in_request << ready.call
      RubyLLM::Message.new(role: :assistant, content: 'answer', model: 'primary-model')
    end
    chat.before_message { in_application << ready.call }.after_message { in_application << ready.call }

    chat.ask('Hello') { in_application << ready.call }

    expect(in_application).to eq([nil, nil, nil])
    expect(in_request).to contain_exactly(respond_to(:call))
  end

  it 'does not fall back on an error its run reports as an interruption' do
    claim_lost = Class.new(StandardError)
    chat = described_class.new(model: 'primary-model')
                          .with_fallbacks('fallback-model', on: StandardError)
    run = RubyLLM::Chat::Run.new
    allow(run).to receive(:interrupted_by?) { |error| error.is_a?(claim_lost) }
    chat.run = run
    allow(primary_provider).to receive(:complete).and_raise(claim_lost)
    allow(fallback_provider).to receive(:complete)

    chat.ask_later('Hello')

    expect { chat.generate }.to raise_error(claim_lost)
    expect(fallback_provider).not_to have_received(:complete)
  end

  it 'runs fallback callbacks before retrying' do
    chat = described_class.new(model: 'primary-model')
                          .with_fallbacks(fallback_model)
    allow(primary_provider).to receive(:complete)
      .and_raise(RubyLLM::ServerError.new('primary failed'))
    allow(fallback_provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: 'ok'))
    before_events = []
    after_events = []
    chat.before_fallback { |event| before_events << event }
        .after_fallback { |event| after_events << event }

    chat.ask_later('Hello')
    chat.generate

    expect(before_events.size).to eq(1)
    expect(before_events.first).to be_a(RubyLLM::Fallback)
    expect(before_events.first.error).to be_a(RubyLLM::ServerError)
    expect(before_events.first.from.id).to eq('primary-model')
    expect(before_events.first.to.id).to eq('fallback-model')
    expect(before_events.first.to.provider).to eq('anthropic')
    expect(before_events.first.attempt).to eq(1)
    expect(before_events.first).not_to be_streaming
    expect(before_events.first).not_to be_chunks_yielded

    expect(after_events.size).to eq(1)
    expect(after_events.first.response.content).to eq('ok')
    expect(after_events.first).to be_succeeded
    expect(after_events.first).not_to be_failed
  end

  it 'runs fallback callbacks when the attempt fails with a non-fallback error' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model')
    allow(primary_provider).to receive(:complete)
      .and_raise(RubyLLM::ServerError.new('primary failed'))
    allow(fallback_provider).to receive(:complete)
      .and_raise(RubyLLM::BadRequestError.new('bad request'))
    after_events = []
    chat.after_fallback { |event| after_events << event }

    chat.ask_later('Hello')

    expect { chat.generate }.to raise_error(RubyLLM::BadRequestError)
    expect(after_events.size).to eq(1)
    expect(after_events.first).to be_failed
    expect(after_events.first.fallback_error).to be_a(RubyLLM::BadRequestError)
  end

  it 'drops an explicit protocol override when the fallback changes provider' do
    chat = described_class.new(model: 'primary-model', protocol: :responses).with_fallbacks('fallback-model')
    allow(primary_provider).to receive(:complete)
      .and_raise(RubyLLM::ServerError.new('primary failed'))
    fallback_protocol = :unset
    allow(fallback_provider).to receive(:complete) do |_messages, **kwargs|
      fallback_protocol = kwargs[:protocol]
      RubyLLM::Message.new(role: :assistant, content: 'ok')
    end

    chat.ask_later('Hello')
    chat.generate

    expect(fallback_protocol).to be_nil
    expect(chat.instance_variable_get(:@protocol)).to eq(:responses)
  end

  it 'starts a new streaming message lifecycle when fallback follows yielded chunks' do
    chat = described_class.new(model: 'primary-model').with_fallbacks('fallback-model')
    allow(primary_provider).to receive(:complete) do |_messages, **_kwargs, &block|
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'primary partial', model: 'primary-model'))
      raise RubyLLM::ServiceUnavailableError, 'stream failed'
    end
    allow(fallback_provider).to receive(:complete) do |_messages, **_kwargs, &block|
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'fallback chunk', model: 'fallback-model'))
      RubyLLM::Message.new(role: :assistant, content: 'fallback final', model: 'fallback-model')
    end

    lifecycle = []
    chunks = []
    chat.before_message { lifecycle << [:before_message, chat.model.id] }
    chat.after_message { |message| lifecycle << [:after_message, chat.model.id, message.content] }
    chat.before_fallback do |event|
      lifecycle << [:before_fallback, event.from.id, event.to.id, event.chunks_yielded?]
    end
    chat.after_fallback do |event|
      lifecycle << [:after_fallback, event.to.id, event.succeeded?]
    end

    chat.ask_later('Hello')
    response = chat.generate { |chunk| chunks << [chat.model.id, chunk.content] }

    expect(response.content).to eq('fallback final')
    expect(chunks).to eq([
                           ['primary-model', 'primary partial'],
                           ['fallback-model', 'fallback chunk']
                         ])
    expect(lifecycle).to eq([
                              [:before_message, 'primary-model'],
                              [:before_fallback, 'primary-model', 'fallback-model', true],
                              [:before_message, 'fallback-model'],
                              [:after_message, 'fallback-model', 'fallback final'],
                              [:after_fallback, 'fallback-model', true]
                            ])
  end
end
