# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Anthropic::InlineSources do
  subject(:protocol) { Object.new.extend(described_class) }

  let(:png) { File.binread(File.expand_path('../../../fixtures/ruby.png', __dir__)) }
  let(:remote) { { type: 'image', source: { type: 'url', url: 'https://example.com/ruby.png' } } }
  let(:inline) do
    { type: 'image', source: { type: 'base64', media_type: 'image/png', data: Base64.strict_encode64(png) } }
  end

  before do
    stub_request(:get, 'https://example.com/ruby.png').to_return(body: png, headers: { 'Content-Type' => 'image/png' })
  end

  it 'inlines remote sources in messages, nested tool results and the system prompt' do
    payload = {
      messages: [
        { role: 'user', content: [remote, 'plain'] },
        { role: 'user', content: [{ type: 'tool_result', content: [remote] }] }
      ],
      system: [remote]
    }

    result = protocol.send(:inline_payload_sources, payload)

    expect(result[:messages][0][:content]).to eq([inline, 'plain'])
    expect(result[:messages][1][:content]).to eq([{ type: 'tool_result', content: [inline] }])
    expect(result[:system]).to eq([inline])
  end

  it 'leaves text content and a text system prompt alone' do
    payload = { messages: [{ role: 'user', content: 'Hello' }], system: 'Be terse.' }

    expect(protocol.send(:inline_payload_sources, payload))
      .to eq(messages: [{ role: 'user', content: 'Hello' }], system: 'Be terse.')
  end

  it 'leaves a payload without a system prompt alone' do
    payload = { messages: [{ role: 'user', content: 'Hello' }] }

    expect(protocol.send(:inline_payload_sources, payload)).to eq(payload)
  end
end
