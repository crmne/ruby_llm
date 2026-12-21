# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Tools::ProviderTools do
  it 'passes raw tool hashes with mixed key types through unchanged' do
    raw_tool = { 'type' => 'custom', name: 'mixed_keys' }

    expect(described_class.normalize([raw_tool], {})).to eq([{ raw: raw_tool }])
  end

  it 'turns nil options into none' do
    expect(described_class.normalize([], { web_search: nil })).to eq([{ name: :web_search, options: {} }])
  end

  it 'turns stores given under a String key into ids' do
    store = RubyLLM::VectorStore.new(id: 'vs_1')

    expect(described_class.normalize([], { file_search: { 'stores' => store } }))
      .to eq([{ name: :file_search, options: { 'stores' => ['vs_1'] } }])
  end

  it 'moves stores to the wire key from String or nil options' do
    expect(described_class.store_ids({ 'stores' => ['vs_1'], 'max_num_results' => 2 }, :vector_store_ids))
      .to eq(vector_store_ids: ['vs_1'], max_num_results: 2)
    expect(described_class.store_ids(nil, :vector_store_ids)).to eq({})
  end
end
