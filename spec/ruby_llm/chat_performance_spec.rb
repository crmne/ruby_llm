# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:instrumenter) { CaptureInstrumenter.new }
  let(:model) { model_for(:openai, :temperature) }
  let(:chat) { RubyLLM.context { |config| config.instrumenter = instrumenter }.chat(model:) }

  def reply(output_tokens: 8)
    RubyLLM::Message.new(role: :assistant, content: 'Hello', model:, input_tokens: 3, output_tokens:)
  end

  def chat_event
    instrumenter.events.filter_map { |name, payload| payload if name == 'chat.ruby_llm' }.sole
  end

  it 'reports time to first chunk and output speed for a streamed reply' do
    allow(chat.provider).to receive(:complete) do |*, **, &block|
      block.call(RubyLLM::Chunk.new(role: :assistant, content: ''))
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Hello'))
      reply
    end

    chat.ask('Hi') { |_chunk| nil }

    expect(chat_event[:time_to_first_chunk]).to be_a(Float).and(be >= 0)
    expect(chat_event[:output_tokens_per_second]).to be_a(Float).and(be_positive)
  end

  it 'reports output speed but no time to first chunk for a buffered reply' do
    allow(chat.provider).to receive(:complete).and_return(reply)

    chat.ask('Hi')

    expect(chat_event).not_to have_key(:time_to_first_chunk)
    expect(chat_event[:output_tokens_per_second]).to be_a(Float).and(be_positive)
  end

  def scripted_clock
    clock = [100.0]
    allow(Process).to receive(:clock_gettime).and_wrap_original do |original, id, *rest|
      id == Process::CLOCK_MONOTONIC ? clock.first : original.call(id, *rest)
    end
    ->(seconds) { clock[0] += seconds }
  end

  it 'stops timing the output speed when the response arrives, before message callbacks run' do
    advance = scripted_clock
    allow(chat.provider).to receive(:complete) do
      advance.call(2.0)
      reply(output_tokens: 1000)
    end
    chat.before_message { advance.call(30.0) }
    chat.after_message { advance.call(50.0) }

    chat.ask('Hi')

    expect(chat_event[:output_tokens_per_second]).to eq(500.0)
  end

  it 'starts timing a streamed reply after the message callbacks that announce it' do
    advance = scripted_clock
    allow(chat.provider).to receive(:complete) do |*, **, &block|
      advance.call(1.0)
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Hello'))
      advance.call(1.0)
      reply(output_tokens: 100)
    end
    chat.before_message { advance.call(30.0) }

    chat.ask('Hi') { |_chunk| nil }

    expect(chat_event).to include(time_to_first_chunk: 1.0, output_tokens_per_second: 50.0)
  end

  it 'leaves out the message callbacks that report progress between continuation requests' do
    advance = scripted_clock
    order = []
    allow(chat.provider).to receive(:complete) do |*, progress_recorder:, **|
      advance.call(1.0)
      progress_recorder.call(RubyLLM::Message.new(role: :assistant, content: 'Hel', model:, continuation: 'token'))
      progress_recorder.call(RubyLLM::Message.new(role: :assistant, content: 'Hello', model:, continuation: 'next'))
      advance.call(1.0)
      order << :response
      reply(output_tokens: 100)
    end
    chat.before_message do
      order << :before_message
      advance.call(30.0)
    end

    chat.ask('Hi')

    expect(chat_event[:output_tokens_per_second]).to eq(50.0)
    expect(order).to eq(%i[before_message response])
  end

  it 'times a resumed response by the output of the call that resumed it' do
    advance = scripted_clock
    chat.add_message(role: :user, content: 'Write a long story')
    chat.add_message(RubyLLM::Message.new(role: :assistant, content: 'Once', model:, continuation: 'token',
                                          output_tokens: 1000))
    allow(chat.provider).to receive(:complete) do |*, usage_recorder:, **|
      advance.call(2.0)
      tokens = RubyLLM::Tokens.new(output: 100)
      entry = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model:, tokens:)
      usage_recorder.call(entry)
      RubyLLM::Message.new(role: :assistant, content: 'Once upon a time', model:, output_tokens: 1100)
    end

    chat.complete

    expect(chat_event[:output_tokens_per_second]).to eq(50.0)
  end

  it 'leaves out usage that message callbacks record after the response' do
    advance = scripted_clock
    allow(chat.provider).to receive(:complete) do
      advance.call(2.0)
      reply(output_tokens: 100)
    end
    later = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model:,
                                                  tokens: RubyLLM::Tokens.new(output: 900))
    chat.after_message { chat.send(:record_usage_entry, later) }

    chat.ask('Hi')

    expect(chat_event[:output_tokens_per_second]).to eq(50.0)
  end

  it 'leaves out usage that message callbacks record before a streamed request' do
    advance = scripted_clock
    allow(chat.provider).to receive(:complete) do |*, usage_recorder:, **, &block|
      advance.call(1.0)
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Hello'))
      advance.call(1.0)
      tokens = RubyLLM::Tokens.new(output: 100)
      usage_recorder.call(RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model:, tokens:))
      reply(output_tokens: 100)
    end
    earlier = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model:,
                                                    tokens: RubyLLM::Tokens.new(output: 900))
    chat.before_message { chat.send(:record_usage_entry, earlier) }

    chat.ask('Hi') { |_chunk| nil }

    expect(chat_event[:output_tokens_per_second]).to eq(50.0)
  end

  it 'counts a response the provider did not record when a message callback recorded usage' do
    advance = scripted_clock
    allow(chat.provider).to receive(:complete) do |*, **, &block|
      advance.call(1.0)
      block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Hello'))
      advance.call(1.0)
      reply(output_tokens: 100)
    end
    earlier = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model:,
                                                    tokens: RubyLLM::Tokens.new(output: 900))
    chat.before_message { chat.send(:record_usage_entry, earlier) }

    chat.ask('Hi') { |_chunk| nil }

    expect(chat_event[:output_tokens_per_second]).to eq(50.0)
    expect(chat.usage_entries.map { |entry| entry.tokens.output }).to eq([900, 100])
  end

  it 'leaves the figures out when a stream carries no output and no usage' do
    allow(chat.provider).to receive(:complete) do |*, **, &block|
      block.call(RubyLLM::Chunk.new(role: :assistant, content: ''))
      reply(output_tokens: nil)
    end

    chat.ask('Hi') { |_chunk| nil }

    expect(chat_event.keys).not_to include(:time_to_first_chunk, :output_tokens_per_second)
  end

  context 'when the stream fails after its first chunk' do
    let(:instrumenter) do
      Class.new do
        attr_reader :payloads

        def initialize = @payloads = []

        def instrument(name, payload)
          payloads << payload if name == 'chat.ruby_llm'
          yield if block_given?
        end
      end.new
    end

    it 'keeps the time to first chunk' do
      allow(chat.provider).to receive(:complete) do |*, **, &block|
        block.call(RubyLLM::Chunk.new(role: :assistant, content: 'Hel'))
        raise RubyLLM::ServerError, 'stream broke'
      end

      expect { chat.ask('Hi') { |_chunk| nil } }.to raise_error(RubyLLM::ServerError)
      expect(instrumenter.payloads.last[:time_to_first_chunk]).to be_a(Float)
    end
  end
end
