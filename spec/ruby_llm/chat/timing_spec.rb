# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat::Timing do
  def chunk(**attributes)
    RubyLLM::Chunk.new(role: :assistant, **attributes)
  end

  def timing_at(*times)
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(*times)
    described_class.new
  end

  it 'measures the first output chunk from the start and output tokens over the whole call' do
    timing = timing_at(10.0, 10.5, 12.0)
    event = {}

    timing.chunk(chunk(content: 'Hel'))
    timing.chunk(chunk(content: 'lo'))
    timing.finish
    timing.record(event, RubyLLM::Tokens.new(output: 40))

    expect(event).to eq(time_to_first_chunk: 0.5, output_tokens_per_second: 20.0)
  end

  it 'skips chunks without output when timing the first one' do
    timing = timing_at(1.0, 1.25, 1.5)
    event = {}
    call = RubyLLM::ToolCall.new(id: 'call_1', name: 'lookup', arguments: {})

    timing.chunk(chunk(content: ''))
    timing.chunk(chunk(thinking: RubyLLM::Thinking.build(signature: 'sig')))
    timing.chunk(chunk(tool_calls: { call.id => call }))
    timing.record(event, RubyLLM::Tokens.new(output: 0))

    expect(event).to eq(time_to_first_chunk: 0.25)
  end

  it 'counts thinking text as output' do
    timing = timing_at(0.0, 0.1, 1.0)
    event = {}

    timing.chunk(chunk(thinking: RubyLLM::Thinking.build(text: 'Let me see')))
    timing.record(event, nil)

    expect(event).to eq(time_to_first_chunk: 0.1)
  end

  it 'counts a streamed file as output' do
    timing = timing_at(0.0, 0.2, 1.0)
    event = {}

    timing.chunk(chunk(attachments: [RubyLLM::Attachment.new(StringIO.new('png'), filename: 'a.png')]))
    timing.record(event, nil)

    expect(event).to eq(time_to_first_chunk: 0.2)
  end

  it 'counts a provider-run tool call as output' do
    timing = timing_at(0.0, 0.3, 1.0)
    event = {}

    timing.chunk(chunk(server_tool_calls: [RubyLLM::ServerToolCall.new(type: 'server_tool_use', raw: {})]))
    timing.record(event, nil)

    expect(event).to eq(time_to_first_chunk: 0.3)
  end

  it 'measures from a restart, leaving out what ran before it' do
    timing = timing_at(0.0, 4.0, 4.5, 5.0)
    event = {}

    timing.start
    timing.chunk(chunk(content: 'Hi'))
    timing.finish
    timing.record(event, RubyLLM::Tokens.new(output: 10))

    expect(event).to eq(time_to_first_chunk: 0.5, output_tokens_per_second: 10.0)
  end

  it 'leaves paused time out of both figures' do
    timing = timing_at(0.0, 1.0, 31.0, 32.0, 33.0, 40.0, 41.0)
    event = {}

    timing.pause { nil }
    timing.chunk(chunk(content: 'Hi'))
    timing.pause { nil }
    timing.finish
    timing.record(event, RubyLLM::Tokens.new(output: 40))

    expect(event).to eq(time_to_first_chunk: 2.0, output_tokens_per_second: 10.0)
  end

  it 'leaves both figures out without chunks or output tokens' do
    timing = timing_at(5.0, 5.0)
    event = {}

    timing.record(event, RubyLLM::Tokens.new(output: 12))

    expect(event).to be_empty
  end
end
