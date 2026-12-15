# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Configuration, '#price' do
  let(:standard) do
    { input_per_million: 0.2, output_per_million: 1.2, cache_read_input_per_million: 0.02,
      cache_write_input_per_million: 0.25 }
  end
  let(:pricing) do
    { text_tokens: { standard:, batch: { input_per_million: 0.1, output_per_million: 0.6 },
                     long_context: { input_per_million: 0.4, output_per_million: 1.8 },
                     long_context_threshold: 272_000 } }
  end
  let(:model) { priced_model('gpt-5.6-luna') }

  def priced_model(id, provider: 'azure', **attributes)
    RubyLLM::Model.new(id:, name: id, provider:, pricing:, **attributes)
  end

  it 'replaces the prices it names and keeps the others' do
    RubyLLM.config.price 'gpt-5.6-luna',
                         provider: :azure,
                         text_tokens: { standard: { input_per_million: 0.24, output_per_million: 1.44 } }

    expect(model.pricing.text_tokens.standard.to_h).to eq(standard.merge(input_per_million: 0.24,
                                                                         output_per_million: 1.44))
  end

  def cost(model, tier: :standard, category: :text_tokens, input_details: nil, **tokens)
    RubyLLM::Cost.new(tokens: RubyLLM::Tokens.new(**tokens), model:, tier:, category:, input_details:)
  end

  it 'sets every token price' do
    prices = { input_per_million: 1, output_per_million: 2, cache_read_input_per_million: 3,
               cache_write_input_per_million: 4 }
    RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: prices }

    expect(%i[input output cache_read cache_write].map { |kind| model.price(kind) }).to eq([1, 2, 3, 4])
  end

  it 'prices a model the registry has no price for' do
    reranker = RubyLLM::Model.new(id: 'Cohere-rerank-v4.0-fast', name: 'Rerank', provider: 'azure')

    RubyLLM.config.price 'Cohere-rerank-v4.0-fast',
                         provider: :azure,
                         search_units: { standard: { input_per_million: 2000 } }

    expect(cost(reranker, search_units: 1000).total).to eq(2)
  end

  it 'reaches every cost of the model' do
    RubyLLM.config.price 'gpt-5.6-luna',
                         provider: :azure,
                         text_tokens: { standard: { input_per_million: 0.24, output_per_million: 1.44 } }

    expect(model.cost_for(RubyLLM::Tokens.new(input: 100_000, output: 100_000)).total).to be_within(1e-9).of(0.168)
  end

  it 'keeps the batch and long-context rates of the registry' do
    RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.24 } }

    expect(cost(model, tier: :batch, input: 1_000_000).input).to eq(0.1)
    expect(cost(model, input: 1_000_000).input).to eq(0.4)
  end

  describe 'on the invoice' do
    it 'prices text tokens' do
      prices = { input_per_million: 1, output_per_million: 2, cache_read_input_per_million: 3,
                 cache_write_input_per_million: 4, reasoning_output_per_million: 5 }
      RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: prices }

      expect(cost(model, input: 50_000, output: 50_000, cache_read: 50_000, cache_write: 50_000, thinking: 50_000))
        .to have_attributes(input: 0.05, output: 0.1, cache_read: 0.15, cache_write: 0.2, thinking: 0.25)
    end

    it 'prices text tokens above the long-context threshold' do
      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           text_tokens: { long_context: { input_per_million: 0.5, output_per_million: 2 },
                                          long_context_threshold: 100_000 }

      expect(cost(model, input: 200_000, output: 1_000_000)).to have_attributes(input: 0.1, output: 2)
      expect(cost(model, input: 50_000).input).to eq(0.01)
      expect(model.pricing.text_tokens.long_context_threshold).to eq(100_000)
    end

    describe 'on a model with several context tiers' do
      let(:tiered) do
        tier = ->(size, input) { { input:, output: input, tier: { type: 'context', size: } } }
        RubyLLM::Model.new(
          id: 'tiered', name: 'Tiered', provider: 'openrouter',
          pricing: { text_tokens: { standard: { input_per_million: 0.03 }, long_context: { input_per_million: 0.1 },
                                    long_context_threshold: 32_000 } },
          metadata: { cost: { tiers: [tier.call(32_000, 0.1), tier.call(256_000, 0.2)] } }
        )
      end

      def rates(model)
        [50_000, 300_000, 2_000_000].map { |tokens| model.pricing.text_tokens.tier_for(tokens).input_per_million }
      end

      it 'keeps every tier while the long-context prices stay' do
        RubyLLM.config.price 'tiered', provider: :openrouter, text_tokens: { standard: { input_per_million: 0.04 } }

        expect(rates(tiered)).to eq([0.1, 0.2, 0.2])
      end

      it 'replaces every tier with the one it sets' do
        RubyLLM.config.price 'tiered',
                             provider: :openrouter,
                             text_tokens: { long_context: { input_per_million: 0.5 },
                                            long_context_threshold: 100_000 }

        expect(rates(tiered)).to eq([0.03, 0.5, 0.5])
      end

      it 'moves every tier above a threshold it sets alone' do
        RubyLLM.config.price 'tiered', provider: :openrouter, text_tokens: { long_context_threshold: 1_000_000 }

        expect(rates(tiered)).to eq([0.03, 0.03, 0.1])
      end
    end

    it 'prices text tokens in a batch' do
      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           text_tokens: { batch: { input_per_million: 0.05, output_per_million: 0.3 } }

      expect(cost(model, tier: :batch, input: 1_000_000, output: 1_000_000))
        .to have_attributes(input: 0.05, output: 0.3)
      expect(cost(model, input: 1_000).input).to eq(0.0002)
    end

    it 'prices image tokens' do
      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           images: { standard: { input_per_million: 8, output_per_million: 30 } }
      tokens = { input: 200_000, output: 1_000_000, category: :images,
                 input_details: { 'text_tokens' => 100_000, 'image_tokens' => 100_000 } }

      expect(cost(model, **tokens)).to have_attributes(input: be_within(1e-9).of(0.82), output: 30)
      expect(cost(model, input: 100_000, output: 1_000_000)).to have_attributes(input: 0.02, output: 1.2)
    end

    it 'prices audio tokens' do
      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           audio_tokens: { standard: { input_per_million: 10, output_per_million: 20 } }

      expect(cost(model, category: :audio_tokens, input: 1_000_000, output: 1_000_000))
        .to have_attributes(input: 10, output: 20)
    end

    it 'prices embeddings' do
      RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, embeddings: { standard: { input_per_million: 0.02 } }

      expect(cost(model, category: :embeddings, input: 1_000_000).input).to eq(0.02)
    end

    it 'prices characters, seconds of audio, and search units' do
      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           characters: { standard: { input_per_million: 15 } },
                           audio_seconds: { standard: { input_per_million: 100 } },
                           search_units: { standard: { input_per_million: 2000 } }

      expect(cost(model, characters: 1_000_000, audio_seconds: 1_000_000, search_units: 1_000_000))
        .to have_attributes(characters: 15, audio_seconds: 100, search_units: 2000)
    end

    it 'prices search units in a batch' do
      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           search_units: { standard: { input_per_million: 2000 }, batch: { input_per_million: 1000 } }

      expect(cost(model, tier: :batch, search_units: 1_000_000).search_units).to eq(1000)
    end
  end

  describe 'a model priced for text and audio' do
    let(:pricing) do
      { text_tokens: { standard: }, audio_tokens: { standard: { input_per_million: 32, output_per_million: 64 } } }
    end

    it 'prices audio tokens at the audio prices when the text prices change' do
      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           text_tokens: { standard: { input_per_million: 4, output_per_million: 24 } }

      expect(cost(model, category: :audio_tokens, input: 1_000_000, output: 1_000_000))
        .to have_attributes(input: 32, output: 64)
    end

    it 'prices text tokens at the text prices when the audio prices change' do
      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           audio_tokens: { standard: { input_per_million: 30, output_per_million: 60 } }

      expect(cost(model, input: 1_000_000, output: 1_000_000)).to have_attributes(input: 0.2, output: 1.2)
      expect(cost(model, category: :audio_tokens, input: 1_000_000).input).to eq(30)
    end
  end

  it 'reaches a model that was loaded before' do
    registered = RubyLLM.models.find('gpt-5.6-luna', provider: :azure)
    listed = registered.price(:input)

    RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: listed * 2 } }

    expect(registered.price(:input)).to eq(listed * 2)
    expect(RubyLLM.models.find('gpt-5.6-luna', provider: :azure).price(:input)).to eq(listed * 2)
  end

  it 'declares prices without loading the registry' do
    allow(RubyLLM::Models).to receive(:instance)

    RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.24 } }

    expect(RubyLLM::Models).not_to have_received(:instance)
  end

  it 'adds the prices of a later call to the earlier ones, and the later call wins' do
    RubyLLM.config.price 'gpt-5.6-luna',
                         provider: :azure,
                         text_tokens: { standard: { input_per_million: 0.24, output_per_million: 1.44 } }
    RubyLLM.config.price 'gpt-5.6-luna', provider: 'azure', text_tokens: { standard: { output_per_million: 1.5 } }

    expect([model.price(:input), model.price(:output)]).to eq([0.24, 1.5])
  end

  it 'prices one model on one provider' do
    RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.24 } }

    expect(priced_model('gpt-5.6-luna', provider: 'openai').price(:input)).to eq(0.2)
    expect(priced_model('gpt-5.6-terra').price(:input)).to eq(0.2)
  end

  it 'prices a model on a provider RubyLLM does not know' do
    RubyLLM.config.price 'house-model', provider: :house, text_tokens: { standard: { input_per_million: 1 } }
    RubyLLM.config.price 'other-model',
                         provider: :house,
                         text_tokens: { standard: { input_per_million: 2, output_per_million: 3 } }

    expect(%i[input output].map { |kind| priced_model('house-model', provider: 'house').price(kind) }).to eq([1, 1.2])
  end

  describe 'under an alias' do
    let(:haiku) { RubyLLM.models.find('claude-haiku-4-5', provider: :anthropic) }

    it 'prices the model the alias names' do
      RubyLLM.config.price 'claude-haiku-4-5', provider: :anthropic, text_tokens: { standard: { input_per_million: 9 } }

      expect(haiku).to have_attributes(id: 'claude-haiku-4-5-20251001')
      expect(haiku.price(:input)).to eq(9)
    end

    it 'gives way to prices under the id itself' do
      RubyLLM.config.price 'claude-haiku-4-5-20251001',
                           provider: :anthropic,
                           text_tokens: { standard: { input_per_million: 8 } }
      RubyLLM.config.price 'claude-haiku-4-5',
                           provider: :anthropic,
                           text_tokens: { standard: { input_per_million: 9, output_per_million: 7 } }

      expect([haiku.price(:input), haiku.price(:output)]).to eq([8, 7])
    end

    it 'prices the provider it names only' do
      RubyLLM.config.price 'claude-haiku-4-5', provider: :azure, text_tokens: { standard: { input_per_million: 9 } }
      listed = haiku.registry_pricing.text_tokens.input

      expect(haiku.price(:input)).to eq(listed)
    end
  end

  describe 'under an id the provider stores under another one' do
    before { RubyLLM.config.bedrock_region = 'us-east-1' }

    let(:profile) { RubyLLM.models.find('claude-haiku-4-5', provider: :bedrock) }

    it 'prices the model lookup resolves an alias to' do
      RubyLLM.config.price 'claude-haiku-4-5', provider: :bedrock, text_tokens: { standard: { input_per_million: 9 } }

      expect(profile).to have_attributes(id: 'us.anthropic.claude-haiku-4-5-20251001-v1:0')
      expect(profile.price(:input)).to eq(9)
    end

    it 'prices the model lookup resolves an id to' do
      RubyLLM.config.price 'anthropic.claude-haiku-4-5-20251001-v1:0',
                           provider: :bedrock,
                           text_tokens: { standard: { input_per_million: 9 } }

      expect(profile.price(:input)).to eq(9)
    end

    it 'follows a region set after the model was last read' do
      RubyLLM.config.price 'anthropic.claude-haiku-4-5-20251001-v1:0',
                           provider: :bedrock,
                           text_tokens: { standard: { input_per_million: 9 } }
      listed = profile.registry_pricing.text_tokens.input
      RubyLLM.config.bedrock_region = 'eu-west-1'
      elsewhere = profile.price(:input)

      RubyLLM.config.bedrock_region = 'us-east-1'

      expect([elsewhere, profile.price(:input)]).to eq([listed, 9])
    end

    it 'leaves a model with another id at its registry price' do
      RubyLLM.config.price 'claude-haiku-5-5', provider: :bedrock, text_tokens: { standard: { input_per_million: 9 } }

      expect(profile.price(:input)).to eq(profile.registry_pricing.text_tokens.input)
    end
  end

  it 'prices a model the registry does not list' do
    RubyLLM.config.price 'house-model', provider: :azure, text_tokens: { standard: { input_per_million: 1 } }

    expect(RubyLLM::Model.default('house-model', 'azure').price(:input)).to eq(1)
  end

  it 'follows a price set after the model was last read' do
    RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.24 } }
    model.pricing

    RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.3 } }

    expect(model.price(:input)).to eq(0.3)
  end

  it 'follows the prices of another global configuration' do
    RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.24 } }
    model.pricing
    revision = RubyLLM.config.revision
    other = described_class.new
    (revision - other.revision - 1).times { other.request_timeout = 1 }
    other.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.3 } }
    allow(RubyLLM).to receive(:config).and_return(other)

    expect(other.revision).to eq(revision)
    expect(model.price(:input)).to eq(0.3)
  end

  it 'builds the pricing of a model once per state of the configuration' do
    RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.24 } }
    other = priced_model('gpt-5.6-terra')

    expect(model.pricing).to equal(model.pricing)
    expect(other.pricing).to equal(other.registry_pricing)
  end

  it 'reads the registry pricing as it is while no price is set' do
    allow(RubyLLM::Provider).to receive(:resolve).and_call_original

    expect(model.pricing).to equal(model.registry_pricing)
    expect(RubyLLM::Provider).not_to have_received(:resolve)
  end

  it 'keeps the registry prices in what a registry store writes' do
    RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.24 } }

    expect(model.to_h.dig(:pricing, :text_tokens, :standard, :input_per_million)).to eq(0.2)
  end

  describe 'a thinking price' do
    def thinking_model(thinking)
      thinking_pricing = { text_tokens: { standard: standard.merge(reasoning_output_per_million: thinking) } }
      RubyLLM::Model.new(id: 'gpt-5.6-luna', name: 'Luna', provider: 'azure', pricing: thinking_pricing)
    end

    it 'follows a new output price when it was the output price' do
      RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { output_per_million: 1.44 } }

      expect(thinking_model(1.2).pricing.text_tokens.reasoning_output).to eq(1.44)
    end

    it 'stays when the model prices thinking apart' do
      RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { output_per_million: 1.44 } }

      expect(thinking_model(3).pricing.text_tokens.reasoning_output).to eq(3)
    end

    it 'stays when the output price does not change' do
      RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.24 } }

      expect(thinking_model(1.2).pricing.text_tokens.reasoning_output).to eq(1.2)
    end

    it 'stays absent on a model without one' do
      RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { output_per_million: 1.44 } }

      expect(model.pricing.text_tokens.reasoning_output).to be_nil
    end

    it 'takes a price of its own over the output price' do
      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           text_tokens: { standard: { output_per_million: 1.44, reasoning_output_per_million: 2 } }

      expect(thinking_model(1.2).pricing.text_tokens.reasoning_output).to eq(2)
    end

    it 'follows a new output price in a long-context tier' do
      tiered = { standard:, long_context: { output_per_million: 1.8, reasoning_output_per_million: 1.8 },
                 long_context_threshold: 272_000 }
      tiered_model = RubyLLM::Model.new(id: 'gpt-5.6-luna', name: 'Luna', provider: 'azure',
                                        pricing: { text_tokens: tiered })

      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           text_tokens: { long_context: { output_per_million: 2 }, long_context_threshold: 272_000 }

      expect(tiered_model.pricing.text_tokens.long_context.reasoning_output_per_million).to eq(2)
    end
  end

  describe 'a deployment' do
    before { RubyLLM.config.azure_deployments = { 'invoice-reader' => 'gpt-5.6-luna' } }

    it 'costs what its model costs' do
      RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.24 } }

      expect(priced_model('invoice-reader').price(:input)).to eq(0.24)
    end

    it 'takes prices of its own over the prices of its model' do
      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           text_tokens: { standard: { input_per_million: 0.24, output_per_million: 1.44 } }
      RubyLLM.config.price 'invoice-reader', provider: :azure, text_tokens: { standard: { input_per_million: 0.3 } }

      expect(%i[input output].map { |kind| priced_model('invoice-reader').price(kind) }).to eq([0.3, 1.44])
    end

    it 'costs what the model it deploys now costs' do
      RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.24 } }
      deployment = priced_model('invoice-reader')
      deployment.pricing

      RubyLLM.config.price 'gpt-5.6-terra', provider: :azure, text_tokens: { standard: { output_per_million: 1.5 } }
      deployment.pricing
      RubyLLM.config.azure_deployments = { 'invoice-reader' => 'gpt-5.6-terra' }

      expect(%i[input output].map { |kind| deployment.price(kind) }).to eq([0.2, 1.5])
    end

    it 'costs what its model costs when a context declares it' do
      context = RubyLLM.context { |config| config.azure_deployments = { 'ledger-reader' => 'gpt-5.6-luna' } }
      listed = RubyLLM.models.find('gpt-5.6-luna', provider: :azure).price(:input)
      RubyLLM.config.price 'gpt-5.6-luna',
                           provider: :azure,
                           text_tokens: { standard: { input_per_million: listed * 2 } }

      deployment = RubyLLM.models.find('ledger-reader', provider: :azure, config: context.config)

      expect(deployment).to have_attributes(id: 'ledger-reader')
      expect(deployment.price(:input)).to eq(listed * 2)
    end
  end

  describe 'invalid prices' do
    def price(**prices)
      RubyLLM.config.price('gpt-5.6-luna', provider: :azure, **prices)
    end

    it 'raises on flat prices, and names their form in Model#pricing' do
      expect { price(input: 0.24, output: 1.44, characters: 15) }
        .to raise_error(ArgumentError, 'Prices take the shape of Model#pricing: pass text_tokens: { standard: ' \
                                       '{ input_per_million: 0.24, output_per_million: 1.44 } }, characters: ' \
                                       '{ standard: { input_per_million: 15 } } in place of input: 0.24, ' \
                                       'output: 1.44, characters: 15')
    end

    it 'raises on a flat unit price, and names its form in Model#pricing' do
      expect { price(search_units: 2000) }
        .to raise_error(ArgumentError, 'Prices take the shape of Model#pricing: pass search_units: { standard: ' \
                                       '{ input_per_million: 2000 } } in place of search_units: 2000')
    end

    it 'raises on a flat cache price, and names its form in Model#pricing' do
      expect { price(cache_read: 0.03, cache_write: 0.3) }
        .to raise_error(ArgumentError, /pass text_tokens: \{ standard: \{ cache_read_input_per_million: 0\.03, \
cache_write_input_per_million: 0\.3 \} \} in place/)
    end

    it 'raises on a category it does not know, and names the ones it does' do
      expect { price(video: { standard: { input_per_million: 1 } }) }
        .to raise_error(ArgumentError, 'Unknown price category: video. Valid price categories: text_tokens, ' \
                                       'images, audio_tokens, embeddings, characters, audio_seconds, search_units')
    end

    it 'raises on a tier a category does not take, and names the ones it does' do
      expect { price(text_tokens: { input: 1 }) }
        .to raise_error(ArgumentError, 'Unknown text_tokens key: input. Valid text_tokens keys: standard, batch, ' \
                                       'long_context, long_context_threshold')
      expect { price(images: { batch: { input_per_million: 1 } }) }
        .to raise_error(ArgumentError, 'Unknown images key: batch. Valid images keys: standard')
    end

    it 'raises on a price a tier does not take, and names the ones it does' do
      expect { price(audio_tokens: { standard: { input_per_million: 1, cache_read_input_per_million: 1 } }) }
        .to raise_error(ArgumentError, 'Unknown audio_tokens standard price: cache_read_input_per_million. ' \
                                       'Valid audio_tokens standard prices: input_per_million, output_per_million')
      expect { price(text_tokens: { batch: { input: 1 } }) }
        .to raise_error(ArgumentError, 'Unknown text_tokens batch price: input. Valid text_tokens batch prices: ' \
                                       'input_per_million, output_per_million, cache_read_input_per_million, ' \
                                       'cache_write_input_per_million, reasoning_output_per_million')
    end

    it 'raises on a category or tier that is not a Hash' do
      expect { price(images: 40) }
        .to raise_error(ArgumentError, 'The images prices must be a Hash of standard, got 40')
      expect { price(text_tokens: { long_context: 4, long_context_threshold: 1 }) }
        .to raise_error(ArgumentError, /\AThe text_tokens long_context prices must be a Hash of input_per_million, /)
    end

    it 'raises without a price' do
      expect { RubyLLM.config.price 'gpt-5.6-luna', provider: :azure }
        .to raise_error(ArgumentError, /\ANo price given\. Valid price categories: text_tokens, /)
      expect { price(text_tokens: {}) }
        .to raise_error(ArgumentError, /\ANo price given\. Valid text_tokens keys: standard, /)
      expect { price(text_tokens: { standard: {} }) }
        .to raise_error(ArgumentError, /\ANo price given\. Valid text_tokens standard prices: input_per_million, /)
    end

    it 'raises on a price that is not a number, and sets nothing' do
      expect { price(text_tokens: { standard: { input_per_million: 0.24, output_per_million: '1.44' } }) }
        .to raise_error(ArgumentError, 'The text_tokens standard output_per_million must be a number, got "1.44"')
      expect { price(text_tokens: { batch: { input_per_million: nil } }) }
        .to raise_error(ArgumentError, 'The text_tokens batch input_per_million must be a number, got nil')
      [Float::NAN, Float::INFINITY, -Float::INFINITY, Complex(1, 2)].each do |invalid|
        expect { price(text_tokens: { standard: { input_per_million: invalid } }) }
          .to raise_error(ArgumentError,
                          "The text_tokens standard input_per_million must be a number, got #{invalid.inspect}")
      end
      expect(model.price(:input)).to eq(0.2)
    end

    it 'raises on a negative price, and allows zero' do
      expect { price(text_tokens: { standard: { input_per_million: -0.5 } }) }
        .to raise_error(ArgumentError, 'The text_tokens standard input_per_million must not be negative, got -0.5')
      expect(model.price(:input)).to eq(0.2)

      price(text_tokens: { standard: { input_per_million: 0 } })
      expect(model.price(:input)).to eq(0)
    end

    it 'raises on long-context prices without their threshold' do
      expect { price(text_tokens: { long_context: { input_per_million: 4 } }) }
        .to raise_error(ArgumentError, 'Give text_tokens long_context_threshold with long_context: ' \
                                       'the prompt size in tokens above which its prices apply')
    end

    it 'raises on a threshold that is not a positive Integer' do
      [0, 2.5, '200000'].each do |threshold|
        expect { price(text_tokens: { long_context_threshold: threshold }) }
          .to raise_error(ArgumentError, 'The text_tokens long_context_threshold must be a positive Integer of ' \
                                         "tokens, got #{threshold.inspect}")
      end
    end

    it 'sets a threshold on its own' do
      price(text_tokens: { long_context_threshold: 1_000_000 })

      expect(cost(model, input: 500_000).input).to eq(0.1)
    end
  end

  it 'raises on a context, whose costs could not all follow it' do
    prices = { text_tokens: { standard: { input_per_million: 0.24 } } }

    expect { RubyLLM.context { |config| config.price 'gpt-5.6-luna', provider: :azure, **prices } }
      .to raise_error(RubyLLM::ConfigurationError, /Set prices in RubyLLM\.configure/)
  end

  it 'reaches the costs of a context' do
    RubyLLM.config.price 'gpt-5.6-luna', provider: :azure, text_tokens: { standard: { input_per_million: 0.24 } }
    context = RubyLLM.context

    expect(context.config.prices).to equal(RubyLLM.config.prices)
    expect(model.price(:input)).to eq(0.24)
  end
end
