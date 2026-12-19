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
