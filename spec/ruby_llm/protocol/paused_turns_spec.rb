# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocol::PausedTurns do
  include_context 'with configured RubyLLM'

  let(:protocol) { RubyLLM::Protocols::Responses.new(RubyLLM::Providers::OpenAI.new(RubyLLM.config)) }

  def merge(*segments)
    protocol.send(:merge_turn_segments, segments)
  end

  def segment(**attributes)
    RubyLLM::Message.new(role: :assistant, finish_reason: 'pause_turn', **attributes)
  end

  it 'returns a turn that never paused as it is' do
    message = segment(content: 'Done')

    expect(merge(message)).to be(message)
  end

  it 'keeps no thinking text when the segments thought without showing it' do
    merged = merge(segment(thinking: RubyLLM::Thinking.build(text: nil, signature: 'a')),
                   segment(thinking: RubyLLM::Thinking.build(text: nil, signature: 'b')))

    expect(merged.thinking).to be_nil
  end

  it 'keeps the signed thinking of the one segment that thought' do
    thinking = RubyLLM::Thinking.build(text: 'Checking stock', signature: 'sig_1')

    merged = merge(segment(thinking:), segment(content: 'Done'))

    expect([merged.thinking.text, merged.thinking.signature]).to eq(['Checking stock', 'sig_1'])
  end

  it 'keeps the content filter verdicts of every segment' do
    verdict = RubyLLM::ContentFilter.new(source: :completion, category: 'hate', severity: 'medium', filtered: true)

    merged = merge(segment(content: 'A'), segment(content: '', content_filters: [verdict]))

    expect(merged.content_filters.map(&:category)).to eq(['hate'])
  end

  it 'leaves a citation without a position where it is' do
    citation = RubyLLM::Citation.new(title: 'ruby.pdf')

    merged = merge(segment(content: 'Ruby. '), segment(content: 'Yes.', citations: [citation]))

    expect(merged.citations.map(&:to_h)).to eq([citation.to_h])
  end

  it 'keeps no raw content when no segment has any' do
    merged = merge(segment(content: 'A'), segment(content: 'B'))

    expect([merged.raw_content, merged.tool_calls]).to eq([nil, {}])
  end

  it 'keeps the tool calls a later segment makes' do
    call = RubyLLM::ToolCall.new(id: 'call_1', name: 'get_inventory', arguments: { 'sku' => 'sku_123' })

    merged = merge(segment(content: 'Checking. '), segment(tool_calls: { 'call_1' => call }))

    expect(merged.tool_calls.values.map(&:name)).to eq(['get_inventory'])
  end

  it 'renders the items of a segment without raw content beside the raw items of the others' do
    output = [{ 'type' => 'program_output', 'call_id' => 'call_prog_123', 'result' => '{}', 'status' => 'completed' }]

    merged = merge(segment(raw_content: output), segment(content: 'No shortage.'))

    expect(merged.raw_content).to eq(output + [{ role: 'assistant',
                                                 content: [{ type: 'output_text', text: 'No shortage.' }] }])
  end
end
