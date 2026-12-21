# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::CompositionChunk do
  it 'holds binary audio with its format' do
    chunk = described_class.new(data: 'abc', format: 'opus')

    expect(chunk.to_blob.encoding).to eq(Encoding::BINARY)
    expect(chunk).to have_attributes(to_blob: 'abc', format: 'opus', mime_type: 'audio/opus')
    expect(chunk.inspect).to eq('#<RubyLLM::CompositionChunk format: "opus", data: "3 bytes">')
  end
end
