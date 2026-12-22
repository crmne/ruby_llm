# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Anthropic::Chat do
  let(:protocol) { RubyLLM::Protocols::Anthropic.allocate }
  let(:blocks) do
    [
      { 'type' => 'thinking', 'thinking' => 'First.', 'signature' => 'sig-one' },
      { 'type' => 'redacted_thinking', 'data' => 'encrypted' },
      { 'type' => 'thinking', 'thinking' => '', 'signature' => 'sig-two' }
    ]
  end

  def parse_message(content)
    protocol.send(:parse_completion_body,
                  { 'model' => model_for(:anthropic), 'content' => content, 'usage' => {} }, raw: nil)
  end

  def rendered_content(message)
    JSON.parse(JSON.generate(protocol.send(:render_message, message))).fetch('content')
  end

  it 'replays every signed and redacted block in order' do
    content = blocks + [{ 'type' => 'text', 'text' => 'Done.' }]
    message = parse_message(content)

    expect(rendered_content(message)).to eq(content)
    expect(message.thinking.text).to eq('First.')
    expect(message.thinking.signature).to eq('sig-one')
  end

  it 'keeps the complete thinking sequence before local tool calls' do
    content = blocks + [{ 'type' => 'tool_use', 'id' => 'call-1', 'name' => 'lookup', 'input' => {} }]

    expect(rendered_content(parse_message(content))).to eq(content)
  end

  def stream_message(content)
    events = [{ 'type' => 'message_start', 'message' => { 'model' => model_for(:anthropic) } }]
    content.each_with_index do |block, index|
      start = block['type'] == 'thinking' ? { 'type' => 'thinking', 'thinking' => '' } : block
      events << { 'type' => 'content_block_start', 'index' => index, 'content_block' => start }
      if block['type'] == 'thinking'
        events << { 'type' => 'content_block_delta', 'index' => index,
                    'delta' => { 'type' => 'thinking_delta', 'thinking' => block['thinking'] } }
        events << { 'type' => 'content_block_delta', 'index' => index,
                    'delta' => { 'type' => 'signature_delta', 'signature' => block['signature'] } }
      end
      events << { 'type' => 'content_block_stop', 'index' => index }
    end
    events << { 'type' => 'message_stop' }
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    events.each { |event| accumulator.add(protocol.send(:build_chunk, event)) }
    accumulator.to_message(nil)
  end

  it 'replays thinking assembled from multiple streamed blocks' do
    expect(rendered_content(stream_message(blocks))).to eq(blocks)
  end

  describe 'thinking between other blocks' do
    let(:update) { { 'type' => 'thinking', 'thinking' => 'Paris is clear. Berlin next.', 'signature' => 'sig-three' } }
    let(:paris) { { 'type' => 'tool_use', 'id' => 'call-1', 'name' => 'lookup', 'input' => { 'city' => 'Paris' } } }
    let(:berlin) { { 'type' => 'tool_use', 'id' => 'call-2', 'name' => 'lookup', 'input' => { 'city' => 'Berlin' } } }

    it 'replays a progress update between two tool calls where Claude wrote it' do
      content = [blocks.first, paris, update, berlin]
      message = parse_message(content)

      expect(rendered_content(message)).to eq(content)
      expect(message.tool_calls.keys).to eq(%w[call-1 call-2])
    end

    it 'replays a progress update after text where Claude wrote it' do
      content = [blocks.first, { 'type' => 'text', 'text' => 'Checking.' }, update, paris]

      expect(rendered_content(parse_message(content))).to eq(content)
    end

    it 'replays a streamed progress update where Claude wrote it' do
      content = [blocks.first, paris.merge('input' => {}), update, berlin.merge('input' => {})]

      expect(rendered_content(stream_message(content))).to eq(content)
    end

    it 'keeps no native blocks for a turn that thinks first' do
      content = blocks + [{ 'type' => 'text', 'text' => 'Checking.' }, paris]

      expect(parse_message(content).raw_content).to be_nil
      expect(stream_message(content).raw_content).to be_nil
    end
  end

  describe 'a cache boundary' do
    it 'leaves a reply that holds only thinking unmarked' do
      message = parse_message(blocks).cache_until_here

      expect(rendered_content(message)).to eq(blocks)
    end

    it 'marks the last block that is not thinking' do
      content = [{ 'type' => 'text', 'text' => 'Checking.' }, blocks.first]
      message = parse_message(content).cache_until_here

      expect(rendered_content(message)).to eq([content.first.merge('cache_control' => { 'type' => 'ephemeral' }),
                                               blocks.first])
    end

    it 'marks the tool call of a turn that thinks first' do
      call = { 'type' => 'tool_use', 'id' => 'call-1', 'name' => 'lookup', 'input' => {} }
      message = parse_message(blocks + [call]).cache_until_here

      expect(rendered_content(message)).to eq(blocks + [call.merge('cache_control' => { 'type' => 'ephemeral' })])
    end
  end

  it 'does not replay another protocol\'s native thinking blocks' do
    message = RubyLLM::Message.new(role: :assistant, content: 'Done.',
                                   raw_reasoning: { 'converse' => [{ 'reasoningContent' => {} }] })

    expect(rendered_content(message)).to eq([{ 'type' => 'text', 'text' => 'Done.' }])
  end

  it 'clears the previous stream\'s thinking before a new response' do
    protocol.send(:build_chunk, { 'type' => 'content_block_start', 'index' => 0, 'content_block' => blocks.first })
    protocol.send(:build_chunk, { 'type' => 'message_start' })

    expect(protocol.send(:build_chunk, { 'type' => 'message_stop' }).raw_reasoning).to be_nil
  end

  it 'retains the thinking in the final segment of a paused server-tool turn' do
    first = [blocks.first, { 'type' => 'server_tool_use', 'id' => 'server-1', 'name' => 'web_search', 'input' => {} }]
    last = blocks.drop(1) + [{ 'type' => 'text', 'text' => 'Done.' }]

    message = protocol.send(:merge_turn_segments, [parse_message(first), parse_message(last)])

    expect(rendered_content(message)).to eq(first + last)
  end

  it 'joins the thinking of every segment of a paused server-tool turn' do
    first = [{ 'type' => 'thinking', 'thinking' => 'Search first. ', 'signature' => 'sig-one' },
             { 'type' => 'server_tool_use', 'id' => 'server-1', 'name' => 'web_search', 'input' => {} }]
    last = [{ 'type' => 'thinking', 'thinking' => 'Now answer.', 'signature' => 'sig-two' },
            { 'type' => 'text', 'text' => 'Done.' }]

    message = protocol.send(:merge_turn_segments, [parse_message(first), parse_message(last)])

    expect(message.thinking.text).to eq('Search first. Now answer.')
    expect(message.thinking.signature).to be_nil
    expect(rendered_content(message)).to eq(first + last)
  end

  it 'keeps redacted-only thinking without text across paused segments' do
    first = [{ 'type' => 'redacted_thinking', 'data' => 'encrypted' },
             { 'type' => 'server_tool_use', 'id' => 'server-1', 'name' => 'web_search', 'input' => {} }]
    last = [{ 'type' => 'text', 'text' => 'Done.' }]

    message = protocol.send(:merge_turn_segments, [parse_message(first), parse_message(last)])

    expect(message.thinking.text).to be_nil
    expect(message.thinking.signature).to eq('encrypted')
  end

  it 'turns an unmapped finish reason into a lowercase Symbol' do
    expect(protocol.send(:normalize_finish_reason, 'Refusal_Pending')).to eq(:refusal_pending)
  end
end
