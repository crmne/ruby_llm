# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Model do
  subject(:model) { described_class.new(data) }

  let(:data) do
    {
      id: 'gpt-5',
      name: 'GPT-5',
      provider: 'openai',
      family: 'gpt',
      created_at: '2026-02-20 00:00:00 UTC',
      context_window: 400_000,
      max_output_tokens: 128_000,
      knowledge_cutoff: '2025-10-01',
      modalities: { input: %w[text image], output: %w[text] },
      capabilities: %w[function_calling streaming vision structured_output],
      pricing: { text_tokens: { standard: { input: 2.50, output: 10.00 } } },
      metadata: {
        description: 'A test model',
        reasoning_options: [
          { type: 'effort', values: %w[low medium high] },
          { type: 'budget_tokens', min: 1024 }
        ]
      }
    }
  end

  describe '#initialize' do
    it 'assigns basic attributes' do
      expect(model).to have_attributes(
        id: 'gpt-5',
        name: 'GPT-5',
        provider: 'openai',
        family: 'gpt',
        context_window: 400_000,
        max_output_tokens: 128_000
      )
    end

    it 'parses created_at and knowledge_cutoff' do
      expect(model.created_at).to be_a(Time)
      expect(model.knowledge_cutoff).to be_a(Date)
    end

    it 'normalizes time to UTC' do
      model = described_class.new(created_at: '2026-02-20 00:00:00 +0700')
      expect(model.created_at).to be_utc
      expect(model.created_at).to eq Time.new(2026, 2, 19, 17, 0, 0, '+00:00')
    end

    it 'builds modalities' do
      expect(model.modalities).to be_a(RubyLLM::Model::Modalities)
      expect(model.modalities.input).to eq(%w[text image])
      expect(model.modalities.output).to eq(%w[text])
    end

    it 'builds pricing' do
      expect(model.pricing).to be_a(RubyLLM::Model::Pricing)
    end

    it 'defaults missing optional fields' do
      minimal = described_class.new(id: 'test', name: 'Test', provider: 'openai')

      expect(minimal.capabilities).to eq([])
      expect(minimal.metadata).to eq({})
      expect(minimal.reasoning_options).to eq([])
      expect(minimal.modalities.input).to eq([])
    end
  end

  describe '.default' do
    subject(:default_model) { described_class.default('my-custom-model', 'openai') }

    it 'creates a model with assumed capabilities' do
      expect(default_model).to have_attributes(
        id: 'my-custom-model',
        provider: 'openai'
      )
      expect(default_model.capabilities).to include('function_calling', 'streaming')
      expect(default_model.metadata).to have_key(:warning)
    end
  end

  describe '#supports?' do
    it 'returns true for included capabilities, as symbol or string' do
      expect(model.supports?(:function_calling)).to be true
      expect(model.supports?('streaming')).to be true
      expect(model.supports?(:vision)).to be true
    end

    it 'returns false for capabilities absent from the registry data' do
      expect(model.supports?(:batch)).to be false

      text_only = described_class.new(data.merge(capabilities: %w[function_calling streaming structured_output]))
      expect(text_only.supports?(:vision)).to be false
    end
  end

  describe '#unlisted?' do
    it 'returns false for a model the provider still lists' do
      expect(model.unlisted?).to be false
      expect(model.to_h).not_to have_key(:unlisted_at)
    end

    it 'returns true once the registry reports the time the provider stopped listing it' do
      gone = described_class.new(data.merge(unlisted_at: '2026-02-20 00:00:00 +0700'))

      expect(gone.unlisted?).to be true
      expect(gone.unlisted_at).to eq(Time.utc(2026, 2, 19, 17))
      expect(gone.to_h[:unlisted_at]).to eq(gone.unlisted_at)
    end
  end

  describe '#deprecated?' do
    it 'returns false without a shutdown date or a deprecated status' do
      expect(model.deprecated?).to be false
      expect(model.shutdown_date).to be_nil
    end

    it 'returns true with the shutdown date the provider announced' do
      retiring = described_class.new(data.merge(metadata: { shutdown_date: '2026-12-11' }))

      expect(retiring.deprecated?).to be true
      expect(retiring.shutdown_date).to eq(Date.new(2026, 12, 11))
    end

    it 'reads a shutdown date that is not a date as none' do
      odd = described_class.new(data.merge(metadata: { shutdown_date: 'unknown' }))

      expect(odd.shutdown_date).to be_nil
      expect(odd.deprecated?).to be false
    end

    it 'returns true when models.dev marks the model deprecated' do
      expect(described_class.new(data.merge(metadata: { status: 'deprecated' })).deprecated?).to be true
      expect(described_class.new(data.merge(metadata: { status: 'beta' })).deprecated?).to be false
    end
  end

  describe '#reasoning_options' do
    it 'normalizes metadata reasoning options' do
      expect(model.reasoning_options).to eq(
        [
          { type: 'effort', values: %w[low medium high] },
          { type: 'budget_tokens', min: 1024 }
        ]
      )
    end

    it 'accepts top-level reasoning options and stores them in metadata' do
      top_level_model = described_class.new(
        data.merge(
          reasoning_options: [
            { 'type' => 'effort', 'values' => %i[low high] }
          ],
          metadata: {}
        )
      )

      expect(top_level_model.reasoning_options).to eq([{ type: 'effort', values: %w[low high] }])
      expect(top_level_model.metadata[:reasoning_options]).to eq([{ type: 'effort', values: %w[low high] }])
    end

    it 'accepts string-keyed metadata reasoning options' do
      string_keyed_model = described_class.new(
        data.merge(
          metadata: {
            'reasoning_options' => [
              { 'type' => 'effort', 'values' => %i[low high] }
            ]
          }
        )
      )

      expect(string_keyed_model.reasoning_options).to eq([{ type: 'effort', values: %w[low high] }])
    end

    it 'prefers top-level reasoning options over metadata when both are present' do
      model = described_class.new(
        data.merge(
          reasoning_options: [
            { 'type' => 'effort', 'values' => %w[low high] }
          ],
          metadata: {
            reasoning_options: [
              { 'type' => 'budget_tokens', 'min' => 1024 }
            ]
          }
        )
      )

      expect(model.reasoning_options).to eq([{ type: 'effort', values: %w[low high] }])
    end

    it 'normalizes option values to strings' do
      symbol_model = described_class.new(
        data.merge(
          metadata: {
            reasoning_options: [
              { 'type' => 'effort', 'values' => %i[low high] }
            ]
          }
        )
      )

      expect(symbol_model.reasoning_options).to eq([{ type: 'effort', values: %w[low high] }])
    end

    it 'returns option values by type' do
      expect(model.reasoning_option_values(:effort)).to eq(%w[low medium high])
      expect(model.reasoning_option_values(:budget_tokens)).to eq([])
    end
  end

  describe '#type' do
    it 'returns chat for text output models' do
      expect(model.type).to eq(:chat)
    end

    it 'returns embedding for output models that include embeddings' do
      embedding = described_class.new(data.merge(modalities: { input: %w[text], output: %w[embeddings] }))
      expect(embedding.type).to eq(:embedding)
    end

    it 'returns image for output models that include image' do
      image = described_class.new(data.merge(modalities: { input: %w[text], output: %w[image] }))
      expect(image.type).to eq(:image)
    end

    it 'returns image for mixed text+image output models' do
      image = described_class.new(data.merge(modalities: { input: %w[text], output: %w[text image] }))
      expect(image.type).to eq(:image)
    end

    it 'returns audio for mixed text+audio output models' do
      audio = described_class.new(data.merge(modalities: { input: %w[text], output: %w[text audio] }))
      expect(audio.type).to eq(:audio)
    end

    it 'returns embedding for mixed text+embeddings output models' do
      embedding = described_class.new(data.merge(modalities: { input: %w[text], output: %w[text embeddings] }))
      expect(embedding.type).to eq(:embedding)
    end

    it 'returns moderation for mixed text+moderation output models' do
      moderation = described_class.new(data.merge(modalities: { input: %w[text], output: %w[text moderation] }))
      expect(moderation.type).to eq(:moderation)
    end

    it 'returns video for video output models' do
      video = described_class.new(data.merge(modalities: { input: %w[text], output: %w[video] }))
      expect(video.type).to eq(:video)
    end

    it 'returns rerank for rerank output models' do
      reranker = described_class.new(data.merge(modalities: { input: %w[text], output: %w[rerank] }))
      expect(reranker.type).to eq(:rerank)
    end
  end

  describe '#label' do
    it 'returns the provider and model name' do
      expect(model.label).to eq('OpenAI - GPT-5')
    end
  end

  describe '#price' do
    it 'returns the standard text-token price for a kind' do
      expect(model.price(:input)).to eq(model.pricing.text_tokens.input)
      expect(model.price(:output)).to eq(model.pricing.text_tokens.output)
    end

    it 'reads cache read and write prices' do
      cached = described_class.new(
        data.merge(
          pricing: {
            text_tokens: {
              standard: {
                cache_read_input_per_million: 0.5,
                cache_write_input_per_million: 2.5
              }
            }
          }
        )
      )

      expect(cached.price(:cache_read)).to eq(0.5)
      expect(cached.price(:cache_write)).to eq(2.5)
    end

    it 'raises for an unknown kind' do
      expect { model.price(:bogus) }.to raise_error(ArgumentError, /Unknown price kind/)
    end
  end

  describe '#cost_for' do
    it 'builds a Cost for the supplied tokens' do
      model = described_class.new(
        data.merge(
          pricing: {
            text_tokens: {
              standard: {
                input_per_million: 2.50,
                output_per_million: 10.00
              }
            }
          }
        )
      )
      tokens = RubyLLM::Tokens.new(input: 1_000, output: 2_000)

      expect(model.cost_for(tokens).total).to eq(0.0225)
    end

    it 'builds a Cost from batch pricing when requested' do
      model = described_class.new(
        data.merge(
          pricing: {
            text_tokens: {
              standard: { input_per_million: 2.50, output_per_million: 10.00 },
              batch: { input_per_million: 1.25, output_per_million: 5.00 }
            }
          }
        )
      )
      tokens = RubyLLM::Tokens.new(input: 1_000, output: 2_000)

      expect(model.cost_for(tokens, tier: :batch).total).to eq(0.01125)
    end

    it 'leaves batch amounts unknown when the model has no batch price' do
      model = described_class.new(
        data.merge(pricing: { text_tokens: { standard: { input_per_million: 2.50, output_per_million: 10.00 } } })
      )
      cost = model.cost_for(RubyLLM::Tokens.new(input: 1_000, output: 2_000), tier: :batch)

      expect(cost.input).to be_nil
      expect(cost.output).to be_nil
      expect(cost.total).to be_nil
    end

    it 'prices each request of a chat at its own context tier' do
      model = described_class.new(
        data.merge(
          pricing: {
            text_tokens: {
              standard: { input_per_million: 1.0, output_per_million: 2.0 },
              long_context: { input_per_million: 10.0, output_per_million: 20.0 },
              long_context_threshold: 1_000
            }
          }
        )
      )
      entries = [600, 600].map do |input|
        RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model: 'gpt-5', status: :succeeded,
                                              tokens: RubyLLM::Tokens.new(input:, output: 0))
      end
      chat = RubyLLM.context { |config| config.openai_api_key = 'test' }
                    .chat(model: 'gpt-5', provider: :openai, assume_model_exists: true)
      chat.usage_entries = entries

      expect(model.cost_for(chat).total).to be_within(1e-12).of(0.0012)
    end

    it 'keeps a chat total unknown when one request has unknown usage' do
      model = described_class.new(
        data.merge(pricing: { text_tokens: { standard: { input_per_million: 1.0, output_per_million: 2.0 } } })
      )
      known = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model: 'gpt-5',
                                                    status: :succeeded, tokens: RubyLLM::Tokens.new(input: 10))
      unknown = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model: 'gpt-5',
                                                      status: :failed)
      chat = RubyLLM.context { |config| config.openai_api_key = 'test' }
                    .chat(model: 'gpt-5', provider: :openai, assume_model_exists: true)
      chat.usage_entries = [unknown, known]

      expect(model.cost_for(chat).total).to be_nil
    end

    it 'keeps a chat total unknown when a request has only a recorded cost it cannot reprice' do
      model = described_class.new(
        data.merge(pricing: { text_tokens: { standard: { input_per_million: 1.0, output_per_million: 2.0 } } })
      )
      known = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model: 'gpt-5',
                                                    status: :succeeded, tokens: RubyLLM::Tokens.new(input: 10))
      recorded = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openai', model: 'gpt-5',
                                                       cost: RubyLLM::Cost.from_h({ total: 0.0042 }))
      chat = RubyLLM.context { |config| config.openai_api_key = 'test' }
                    .chat(model: 'gpt-5', provider: :openai, assume_model_exists: true)
      chat.usage_entries = [recorded, known]

      expect(model.cost_for(chat).total).to be_nil
    end

    it 'leaves the total unknown without tokens' do
      model = described_class.new(
        data.merge(pricing: { text_tokens: { standard: { input_per_million: 1.0, output_per_million: 2.0 } } })
      )

      expect(model.cost_for(nil).total).to be_nil
    end

    context 'when a provider reported what it charged' do
      let(:model) do
        described_class.new(
          data.merge(pricing: { text_tokens: { standard: { input_per_million: 1.0, output_per_million: 2.0 } } })
        )
      end

      def message_with(*tokens)
        entries = tokens.map do |counts|
          RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'openrouter', model: 'gpt-5',
                                                status: :succeeded, tokens: counts)
        end
        RubyLLM::Message.new(role: :assistant, content: 'Hi', usage_entries: entries)
      end

      it 'prices the tokens with its own rates' do
        tokens = RubyLLM::Tokens.new(input: 1_000_000, reported_cost: 9.99)

        expect(model.cost_for(tokens).total).to eq(1.0)
        expect(model.cost_for(message_with(tokens)).total).to eq(1.0)
      end

      it 'keeps the total unknown when a request has no tokens to price' do
        message = message_with(RubyLLM::Tokens.new(input: 10), RubyLLM::Tokens.new(reported_cost: 1.0))

        expect(model.cost_for(message).total).to be_nil
      end
    end

    it 'hydrates long_context pricing from metadata.cost when pricing lacks it' do
      model = described_class.new(
        data.merge(
          pricing: {
            text_tokens: {
              standard: {
                input_per_million: 5.0,
                output_per_million: 30.0
              }
            }
          },
          metadata: {
            cost: {
              input: 5.0,
              output: 30.0,
              tiers: [
                {
                  input: 10.0,
                  output: 45.0,
                  tier: { type: 'context', size: 272_000 }
                }
              ]
            }
          }
        )
      )

      expect(model.pricing.to_h[:text_tokens]).to include(
        long_context: {
          input_per_million: 10.0,
          output_per_million: 45.0
        },
        long_context_threshold: 272_000
      )
      expect(model.cost_for(RubyLLM::Tokens.new(input: 500_000, output: 10_000)).total)
        .to be_within(0.0000000001).of(5.45)
    end
  end

  describe '#to_h' do
    it 'returns a hash representation' do
      hash = model.to_h

      expect(hash[:id]).to eq('gpt-5')
      expect(hash[:provider]).to eq('openai')
      expect(hash[:modalities]).to be_a(Hash)
      expect(hash[:pricing]).to be_a(Hash)
      expect(hash[:capabilities]).to include('function_calling')
      expect(hash).not_to have_key(:reasoning_options)
      expect(hash[:metadata][:reasoning_options]).to eq(
        [
          { type: 'effort', values: %w[low medium high] },
          { type: 'budget_tokens', min: 1024 }
        ]
      )
    end
  end
end
