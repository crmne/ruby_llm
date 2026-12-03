# frozen_string_literal: true

require 'spec_helper'
require 'tempfile'

RSpec.describe RubyLLM::Models do
  include_context 'with configured RubyLLM'

  # Reset Models singleton after tests that modify it
  after do
    described_class.instance_variable_set(:@instance, nil)
  end

  describe '.instance' do
    it 'loads the registry once when threads ask for it together' do
      described_class.instance_variable_set(:@instance, nil)
      loads = 0
      allow(described_class).to receive(:load_models) do
        loads += 1
        sleep 0.05
        []
      end

      registries = Array.new(8) { Thread.new { described_class.instance } }.map(&:value)

      expect(registries.map(&:object_id).uniq.size).to eq(1)
      expect(loads).to eq(1)
    end
  end

  describe 'filtering and chaining' do
    it 'filters models by provider' do
      openai_models = RubyLLM.models.by_provider('openai')
      expect(openai_models.all).to all(have_attributes(provider: 'openai'))

      # Can chain other filters and methods
      expect(openai_models.chat_models).to be_a(described_class)
    end

    it 'chains filters in any order with same result' do
      # These two filters should be equivalent
      openai_chat_models = RubyLLM.models.by_provider('openai').chat_models
      chat_openai_models = RubyLLM.models.chat_models.by_provider('openai')

      # Both return same model IDs
      expect(openai_chat_models.map(&:id).sort).to eq(chat_openai_models.map(&:id).sort)
    end

    it 'supports Enumerable methods' do
      # Count models by provider
      provider_counts = RubyLLM.models.group_by(&:provider)
                               .transform_values(&:count)

      # There should be models from at least OpenAI and Anthropic
      expect(provider_counts.keys).to include('openai', 'anthropic')
    end

    it 'preserves class-level Enumerable delegation' do
      openai_models = described_class.select { |model| model.provider == 'openai' }

      expect(openai_models).to all(have_attributes(provider: 'openai'))
      expect(described_class.count).to eq(RubyLLM.models.count)
    end

    it 'leaves unlisted models out of every listing method but still finds them' do
      live = RubyLLM::Model.new(id: 'live-model', name: 'Live Model', provider: 'openai')
      gone = RubyLLM::Model.new(id: 'gone-model', name: 'Gone Model', provider: 'openai',
                                unlisted_at: Time.now.utc)
      registry = described_class.new([live, gone])

      expect(registry.all.map(&:id)).to eq(['live-model'])
      expect(registry.map(&:id)).to eq(['live-model'])
      expect(registry.by_provider(:openai).chat_models.map(&:id)).to eq(['live-model'])
      expect(registry.unlisted.map(&:id)).to eq(['gone-model'])
      expect(registry.by_provider(:openai).unlisted.map(&:id)).to eq(['gone-model'])
      expect(registry.find('gone-model').id).to eq('gone-model')
      expect(registry.find('gone-model', provider: :openai).id).to eq('gone-model')
      expect(RubyLLM.models.unlisted).to be_empty
    end

    it 'prefers a listed model over an unlisted one when no provider is given' do
      gone = RubyLLM::Model.new(id: 'shared-model', name: 'Gone', provider: 'openai', unlisted_at: Time.now.utc)
      live = RubyLLM::Model.new(id: 'shared-model', name: 'Live', provider: 'openrouter')

      expect(described_class.new([gone, live]).find('shared-model').provider).to eq('openrouter')
    end

    it 'filters by vision support' do
      vision_models = RubyLLM.models.select { |m| m.supports?(:vision) }
      expect(vision_models).not_to be_empty
      expect(vision_models).to all(satisfy { |m| m.supports?(:vision) })
    end

    it 'filters by video support' do
      video_models = RubyLLM.models.select { |m| m.supports?(:video) }
      expect(video_models).to all(satisfy { |m| m.supports?(:video) })
    end

    it 'finds transcription support in the bundled registry' do
      expect(RubyLLM.models.find('whisper-1', provider: 'openai').supports?(:transcription)).to be(true)
      expect(RubyLLM.models.find('gemini-2.5-flash', provider: 'gemini').supports?(:transcription)).to be(true)
    end
  end

  describe 'finding models' do
    it 'finds models by ID' do
      # Find the default model
      model_id = RubyLLM.config.default_model
      model = RubyLLM.models.find(model_id)
      expect(model.id).to eq(model_id)

      # Find a model with chaining
      if RubyLLM.models.by_provider('openai').chat_models.any?
        openai_chat_id = RubyLLM.models.by_provider('openai').chat_models.first.id
        found = RubyLLM.models.by_provider('openai').find(openai_chat_id)
        expect(found.id).to eq(openai_chat_id)
        expect(found.provider).to eq('openai')
      end
    end

    it 'raises ModelNotFoundError for unknown models' do
      expect do
        RubyLLM.models.find('nonexistent-model-12345')
      end.to raise_error(RubyLLM::ModelNotFoundError) { |error|
        expect(error.message).to include('Unknown model: "nonexistent-model-12345"')
        expect(error.message).to include('RubyLLM.models.refresh')
        expect(error.message).not_to include('save_to_json')
        expect(error.message).not_to include('Model.refresh')
        expect(error.message).not_to include('Known')
      }
    end

    it 'includes provider-specific refresh guidance for unknown models' do
      expect do
        RubyLLM.models.find('nonexistent-model-12345', provider: 'openai')
      end.to raise_error(RubyLLM::ModelNotFoundError) { |error|
        expect(error.message).to include('Unknown model: "nonexistent-model-12345" for provider: "openai"')
        expect(error.message).to include('RubyLLM.models.refresh')
        expect(error.message).not_to include('Model.refresh')
        expect(error.message).not_to include('Known')
      }
    end
  end

  describe '#find' do
    it 'prioritizes exact matches over aliases' do
      chat_model = RubyLLM.chat(model: 'gemini-2.5-flash')
      expect(chat_model.model.id).to eq('gemini-2.5-flash')

      chat_model = RubyLLM.chat(model: 'gemini-2.5-flash', provider: 'gemini')
      expect(chat_model.model.id).to eq('gemini-2.5-flash')

      # Only use alias when exact match isn't found
      chat_model = RubyLLM.chat(model: 'gemini-flash')
      expect(chat_model.model.id).to eq('gemini-flash-latest')
    end

    it 'prefers the first-party provider when an aggregator serves the same name' do
      expect(RubyLLM.models.find('claude-haiku-4-5').provider).to eq('anthropic')
      expect(RubyLLM.models.find('mistral-medium-3').provider).to eq('mistral')
      expect(RubyLLM.models.find('gemini-2.5-flash').provider).to eq('gemini')
      expect(RubyLLM.models.find('grok-4.3').provider).to eq('xai')
    end

    it 'prefers bedrock region-resolved inference profile IDs over exact unprefixed IDs' do
      unprefixed = RubyLLM::Model.new(
        id: 'meta.llama4-maverick-17b-instruct-v1:0',
        name: 'Llama 4 Maverick',
        provider: 'bedrock',
        metadata: {}
      )
      prefixed = RubyLLM::Model.new(
        id: 'us.meta.llama4-maverick-17b-instruct-v1:0',
        name: 'Llama 4 Maverick',
        provider: 'bedrock',
        metadata: { inference_types: ['INFERENCE_PROFILE'] }
      )

      models = described_class.new([unprefixed, prefixed])
      allow(RubyLLM).to receive(:config).and_return(
        instance_double(RubyLLM::Configuration, bedrock_region: 'us-west-2')
      )

      found = models.find('meta.llama4-maverick-17b-instruct-v1:0', provider: 'bedrock')
      expect(found.id).to eq('us.meta.llama4-maverick-17b-instruct-v1:0')
    end
  end

  describe '#refresh' do
    before do
      published = RubyLLM::Models::Registry.read(described_class.bundled_registry_file)
      allow(described_class).to receive_messages(
        fetch_published_registry: RubyLLM::Models::Registry::PublishedSource::Result.new(published, 'test-etag', false),
        fetch_provider_models: {
          models: [],
          fetched_providers: [],
          configured_names: [],
          failed: []
        },
        fetch_models_dev_models: { models: [], fetched: true }
      )
      allow_any_instance_of(described_class).to receive(:persist_registry!) # rubocop:disable RSpec/AnyInstance
    end

    it 'updates models and returns a chainable Models instance' do
      # Refresh and chain immediately
      chat_models = RubyLLM.models.refresh.chat_models

      # Verify we got results
      expect(chat_models).to be_a(described_class)
      expect(chat_models.all).to all(have_attributes(type: :chat))

      # Verify we got models from at least OpenAI and Anthropic
      providers = chat_models.map(&:provider).uniq
      expect(providers).to include('openai', 'anthropic')
    end

    it 'works as a class method too' do
      described_class.refresh

      # Verify singleton instance was updated
      expect(RubyLLM.models.all.size).to be_positive
    end
  end

  describe '.models_dev_model_attributes' do
    let(:model_data) do
      {
        id: 'gpt-test-1',
        name: 'GPT Test 1',
        family: 'gpt-test',
        last_updated: '2025-02-01',
        knowledge: '2024-01-01',
        modalities: { input: %w[text image], output: %w[text pdf] },
        tool_call: true,
        structured_output: true,
        reasoning: false,
        reasoning_options: [
          { type: 'effort', values: %w[low high] },
          { type: 'budget_tokens', min: 1024 }
        ],
        cost: {
          input: 1.25,
          output: 5.0,
          cache_read: 0.5,
          cache_write: 2.5,
          reasoning: 10.0
        },
        limit: {
          context: 128_000,
          output: 4096
        }
      }
    end

    it 'converts models.dev payload into a Model attributes hash' do
      data = described_class.models_dev_model_attributes(model_data, 'openai', 'openai')

      expect(data).to include(
        id: 'gpt-test-1',
        name: 'GPT Test 1',
        provider: 'openai',
        family: 'gpt-test',
        context_window: 128_000,
        max_output_tokens: 4096,
        knowledge_cutoff: Date.parse('2024-01-01')
      )

      expect(data[:modalities]).to eq(input: %w[text image], output: ['text'])
      expect(data[:capabilities]).to match_array(
        %w[function_calling tool_choice parallel_tool_calls reasoning structured_output vision]
      )
      expect(data).not_to have_key(:reasoning_options)
      expect(data[:pricing]).to eq(
        text_tokens: {
          standard: {
            input_per_million: 1.25,
            output_per_million: 5.0,
            cache_read_input_per_million: 0.5,
            cache_write_input_per_million: 2.5,
            reasoning_output_per_million: 10.0
          }
        }
      )
      expect(data[:metadata]).to include(
        source: 'models.dev',
        provider_id: 'openai',
        last_updated: '2025-02-01'
      )
      expect(data[:metadata][:cost]).to eq(model_data[:cost])
      expect(data[:metadata][:limit]).to eq(model_data[:limit])
      expect(data[:metadata][:knowledge]).to eq(model_data[:knowledge])
      expect(data[:metadata][:reasoning_options]).to eq(
        [
          { type: 'effort', values: %w[low high] },
          { type: 'budget_tokens', min: 1024 }
        ]
      )
    end

    it 'derives transcription from audio input and text output' do
      data = described_class.models_dev_model_attributes(
        model_data.merge(modalities: { input: %w[text audio], output: ['text'] }),
        'gemini',
        'google'
      )

      expect(data[:capabilities]).to include('transcription')
    end

    it 'does not mark audio-output models as transcription models' do
      data = described_class.models_dev_model_attributes(
        model_data.merge(modalities: { input: ['text'], output: ['audio'] }),
        'gemini',
        'google'
      )

      expect(data[:capabilities]).not_to include('transcription')
    end

    it 'does not infer transcription for other providers' do
      data = described_class.models_dev_model_attributes(
        model_data.merge(modalities: { input: ['audio'], output: ['text'] }),
        'openrouter',
        'openrouter'
      )

      expect(data[:capabilities]).not_to include('transcription')
    end

    it 'recognizes explicitly named OpenAI transcription models' do
      data = described_class.models_dev_model_attributes(
        model_data.merge(id: 'gpt-4o-transcribe', modalities: { input: ['audio'], output: ['text'] }),
        'openai',
        'openai'
      )

      expect(data[:capabilities]).to include('transcription')
    end

    it 'does not mark multimodal embedding models as transcription models' do
      data = described_class.models_dev_model_attributes(
        model_data.merge(id: 'gemini-embedding-2', modalities: { input: ['audio'], output: ['text'] }),
        'gemini',
        'google'
      )

      expect(data[:capabilities]).not_to include('transcription')
    end

    it 'maps models.dev context tiers into text_tokens.long_context' do
      model_data_with_tiers = model_data.merge(
        cost: {
          input: 5.0,
          output: 30.0,
          cache_read: 0.5,
          cache_write: 6.25,
          tiers: [
            {
              input: 10.0,
              output: 45.0,
              cache_read: 1.0,
              cache_write: 12.5,
              tier: { type: 'context', size: 272_000 }
            }
          ]
        }
      )

      data = described_class.models_dev_model_attributes(model_data_with_tiers, 'openai', 'openai')

      expect(data[:pricing]).to eq(
        text_tokens: {
          standard: {
            input_per_million: 5.0,
            output_per_million: 30.0,
            cache_read_input_per_million: 0.5,
            cache_write_input_per_million: 6.25
          },
          long_context: {
            input_per_million: 10.0,
            output_per_million: 45.0,
            cache_read_input_per_million: 1.0,
            cache_write_input_per_million: 12.5
          },
          long_context_threshold: 272_000
        }
      )
    end

    it 'prices a prompt at the highest context tier it passes' do
      tier = ->(size, input) { { input:, output: input, tier: { type: 'context', size: } } }
      model = RubyLLM::Model.new(
        id: 'tiered', provider: 'openrouter',
        pricing: {
          text_tokens: {
            standard: { input_per_million: 0.03 },
            long_context: { input_per_million: 0.1 },
            long_context_threshold: 32_000
          }
        },
        metadata: { cost: { tiers: [tier.call(32_000, 0.1), tier.call(256_000, 0.2)] } }
      )
      rate = ->(tokens) { model.pricing.text_tokens.tier_for(tokens).input_per_million }

      expect([rate.call(1_000), rate.call(100_000), rate.call(300_000)]).to eq([0.03, 0.1, 0.2])
      expect(model.to_h[:pricing][:text_tokens].keys).not_to include(:context_tiers)
    end

    it 'keeps explicit long context rates over a metadata tier at the same size' do
      tier = ->(size, input) { { input:, output: input, tier: { type: 'context', size: } } }
      model = RubyLLM::Model.new(
        id: 'tiered', provider: 'openrouter',
        pricing: {
          text_tokens: {
            standard: { input_per_million: 0.03 },
            long_context: { input_per_million: 0.12 },
            long_context_threshold: 32_000
          }
        },
        metadata: { cost: { tiers: [tier.call(32_000, 0.1), tier.call(256_000, 0.2)] } }
      )

      expect(model.pricing.text_tokens.tier_for(100_000).input_per_million).to eq(0.12)
    end

    it 'falls back to context_over_200k when models.dev omits structured tiers' do
      model_data_with_over = model_data.merge(
        cost: {
          input: 1.25,
          output: 10.0,
          cache_read: 0.125,
          context_over_200k: {
            input: 2.5,
            output: 15.0,
            cache_read: 0.25
          }
        }
      )

      data = described_class.models_dev_model_attributes(model_data_with_over, 'google', 'google')

      expect(data[:pricing][:text_tokens]).to include(
        long_context: {
          input_per_million: 2.5,
          output_per_million: 15.0,
          cache_read_input_per_million: 0.25
        },
        long_context_threshold: 200_000
      )
    end

    it 'keeps models.dev authoritative for the capabilities it reports on when merging provider metadata' do
      models_dev_model = RubyLLM::Model.new(
        id: 'test-model',
        name: 'Test Model',
        provider: 'xai',
        context_window: 1000,
        max_output_tokens: 100,
        modalities: { input: ['text'], output: ['text'] },
        capabilities: ['function_calling'],
        metadata: { source: 'models.dev', tool_call: true, reasoning: false }
      )
      provider_model = RubyLLM::Model.new(
        id: 'test-model',
        name: 'Test Model',
        provider: 'xai',
        context_window: 1000,
        max_output_tokens: 100,
        capabilities: %w[streaming function_calling reasoning vision structured_output]
      )

      merged = described_class.add_provider_metadata(models_dev_model, provider_model)

      expect(merged.capabilities).to contain_exactly('function_calling', 'streaming', 'structured_output')
    end

    it 'uses release_date cast to midnight as created_at' do
      model_data_with_release_date = model_data.merge(release_date: '2025-03-01')
      data = described_class.models_dev_model_attributes(model_data_with_release_date, 'openai', 'openai')
      expect(data[:created_at]).to eq('2025-03-01 00:00:00 UTC')
    end

    it 'normalizes month-only release dates to the first day of the month' do
      model_data_with_release_date = model_data.merge(release_date: '2025-09')
      data = described_class.models_dev_model_attributes(model_data_with_release_date, 'openai', 'openai')

      expect(data[:created_at]).to eq('2025-09-01 00:00:00 UTC')
      expect { RubyLLM::Model.new(data) }.not_to raise_error
    end

    it 'falls back to last_updated cast to midnight as created_at when release_date is missing' do
      model_data_with_release_date = model_data.merge(release_date: nil, last_updated: '2025-03-01')
      data = described_class.models_dev_model_attributes(model_data_with_release_date, 'openai', 'openai')
      expect(data[:created_at]).to eq('2025-03-01 00:00:00 UTC')
    end

    it 'keeps created_at nil when both release_date and last_updated are missing' do
      model_data_without_dates = model_data.merge(release_date: nil, last_updated: nil)
      data = described_class.models_dev_model_attributes(model_data_without_dates, 'openai', 'openai')

      expect(data[:created_at]).to be_nil
    end
  end

  describe '#embedding_models' do
    it 'filters to models that are embedding-capable' do
      embedding_models = RubyLLM.models.embedding_models

      expect(embedding_models).to be_a(described_class)
      expect(embedding_models.all).not_to be_empty

      expect(embedding_models.all).to all(
        satisfy('has type=embedding or output includes embeddings') { |m|
          m.type == 'embedding' || Array(m.modalities&.output).include?('embeddings')
        }
      )
    end
  end

  describe '#chat_models' do
    it 'excludes models with non-text output modalities' do
      chat_models = RubyLLM.models.chat_models

      expect(chat_models).to be_a(described_class)
      expect(chat_models.all).to all(
        satisfy('has no non-text output modality') { |m|
          !Array(m.modalities&.output).intersect?(%w[embeddings moderation image audio video])
        }
      )
    end
  end

  describe '#audio_models' do
    it 'filters to models that are audio-capable' do
      audio_models = RubyLLM.models.audio_models

      expect(audio_models).to be_a(described_class)
      expect(audio_models.all).not_to be_empty

      expect(audio_models.all).to all(
        satisfy('has type=audio or output includes audio') { |m|
          m.type == 'audio' || Array(m.modalities&.output).include?('audio')
        }
      )
    end
  end

  describe '#image_models' do
    it 'filters to models that are image-capable' do
      image_models = RubyLLM.models.image_models

      expect(image_models).to be_a(described_class)
      expect(image_models.all).not_to be_empty

      expect(image_models.all).to all(
        satisfy('has type=image or output includes image') { |m|
          m.type == 'image' || Array(m.modalities&.output).include?('image')
        }
      )
    end
  end

  describe '#by_family' do
    it 'filters models by family' do
      # Use a family we know exists
      family = RubyLLM.models.all.first.family
      family_models = RubyLLM.models.by_family(family)

      expect(family_models).to be_a(described_class)
      expect(family_models.all).to all(have_attributes(family: family.to_s))
      expect(family_models.all).not_to be_empty
    end
  end

  describe '#resolve' do
    before do
      chat_completions = Class.new(RubyLLM::Protocols::ChatCompletions)
      dynamic_provider = Class.new(RubyLLM::Provider) do
        const_set(:ChatCompletions, chat_completions)

        protocol :chat_completions, chat_completions

        def api_base
          'https://dynamic.example.test/v1'
        end

        class << self
          def assume_models_exist?
            true
          end

          def configuration_options
            []
          end

          def configuration_requirements
            []
          end
        end
      end

      stub_const('RubyLLM::Providers::RemoteDynamic', dynamic_provider)
      RubyLLM::Provider.register :remote_dynamic, RubyLLM::Providers::RemoteDynamic
    end

    after do
      RubyLLM::Provider.providers.delete(:remote_dynamic)
    end

    it 'delegates to the class method when called on instance' do
      model_id = 'gpt-4o'
      provider = 'openai'

      model_info, provider_instance = RubyLLM.models.resolve(model_id, provider: provider)

      expect(model_info).to be_a(RubyLLM::Model)
      expect(model_info.id).to eq(model_id)
      expect(model_info.provider).to eq(provider)
      expect(provider_instance).to be_a(RubyLLM::Provider)
    end

    it 'resolves model without provider' do
      model_id = 'gpt-4o'

      model_info, provider_instance = RubyLLM.models.resolve(model_id)

      expect(model_info).to be_a(RubyLLM::Model)
      expect(model_info.id).to eq(model_id)
      expect(provider_instance).to be_a(RubyLLM::Provider)
    end

    it 'resolves to a configured provider when a preferred one is not configured' do
      config = RubyLLM::Configuration.new
      config.openrouter_api_key = 'test'

      model_info, provider_instance = described_class.resolve('openai/gpt-5.6-luna', config:)

      expect(model_info.provider).to eq('openrouter')
      expect(provider_instance).to be_a(RubyLLM::Providers::OpenRouter)
    end

    it 'resolves an alias to the Bedrock model when only Bedrock is configured' do
      config = RubyLLM::Configuration.new
      config.bedrock_api_key = 'test'
      config.bedrock_secret_key = 'test'
      config.bedrock_region = 'us-east-1'

      model_info, provider_instance = described_class.resolve('claude-haiku-4-5', config:)

      expect(model_info.id).to eq(described_class.find('claude-haiku-4-5', provider: :bedrock, config:).id)
      expect(provider_instance).to be_a(RubyLLM::Providers::Bedrock)
    end

    it 'names the preferred provider when no configured provider carries the model' do
      expect { described_class.resolve('openai/gpt-5.6-luna', config: RubyLLM::Configuration.new) }
        .to raise_error(RubyLLM::ConfigurationError, /Perplexity provider is not configured/)
    end

    it 'resolves with assume_model_exists option' do
      model_id = 'custom-model'
      provider = 'openai'

      model_info, provider_instance = RubyLLM.models.resolve(
        model_id,
        provider: provider,
        assume_model_exists: true
      )

      expect(model_info).to be_a(RubyLLM::Model)
      expect(model_info.id).to eq(model_id)
      expect(model_info.provider).to eq(provider)
      expect(provider_instance).to be_a(RubyLLM::Provider)
    end

    it 'uses registry metadata before dynamic-provider fallback models' do
      registry_model = RubyLLM::Model.new(
        id: 'remote-dynamic-chat',
        name: 'Remote Dynamic Chat',
        provider: 'remote_dynamic',
        context_window: 128_000,
        max_output_tokens: 4096,
        capabilities: %w[function_calling streaming],
        pricing: {
          text_tokens: {
            standard: {
              input_per_million: 0.1,
              output_per_million: 0.2
            }
          }
        },
        metadata: { source: 'models.dev' }
      )
      described_class.instance_variable_set(:@instance, described_class.new([registry_model]))

      model_info, provider_instance = described_class.resolve('remote-dynamic-chat', provider: :remote_dynamic)

      expect(model_info).to eq(registry_model)
      expect(model_info.context_window).to eq(128_000)
      expect(model_info.metadata).to eq(source: 'models.dev')
      expect(provider_instance).to be_a(RubyLLM::Providers::RemoteDynamic)
    end

    it 'reports a deprecated model it resolves' do
      retiring = RubyLLM::Model.new(
        id: 'remote-dynamic-chat', provider: 'remote_dynamic', metadata: { shutdown_date: '2999-01-01' }
      )
      described_class.instance_variable_set(:@instance, described_class.new([retiring]))
      config = RubyLLM::Configuration.new
      config.model_deprecation_behavior = :raise

      expect { described_class.resolve('remote-dynamic-chat', provider: :remote_dynamic, config:) }
        .to raise_error(RubyLLM::DeprecationError, /remote-dynamic-chat is deprecated and shuts down on 2999-01-01/)
    end

    it 'falls back for unknown dynamic-provider model ids' do
      described_class.instance_variable_set(:@instance, described_class.new([]))

      model_info, provider_instance = described_class.resolve('unlisted-dynamic-chat', provider: :remote_dynamic)

      expect(model_info.id).to eq('unlisted-dynamic-chat')
      expect(model_info.provider).to eq('remote_dynamic')
      expect(model_info.metadata).to include(warning: 'Assuming model exists, capabilities may not be accurate')
      expect(provider_instance).to be_a(RubyLLM::Providers::RemoteDynamic)
    end
  end

  describe '#save_to_json' do
    it 'saves models to the models.json file' do
      temp_file = Tempfile.new(['models', '.json'])
      temp_file.close

      models = RubyLLM.models
      models.save_to_json(temp_file)

      # Verify file was written with valid JSON
      saved_content = File.read(temp_file.path)
      expect { JSON.parse(saved_content) }.not_to raise_error

      # Verify model data was saved
      parsed_models = JSON.parse(saved_content)
      expect(parsed_models).to be_an(Array)
      expect(parsed_models.size).to eq(models.all.size)

      temp_file.unlink
    end

    it 'saves and loads from a custom file path' do
      temp_file = Tempfile.new(['custom_models', '.json'])
      temp_file.close

      models = RubyLLM.models
      models.save_to_json(temp_file.path)

      # Load from custom path
      reloaded_models = described_class.models_from_file(temp_file.path)

      expect(reloaded_models.size).to eq(models.all.size)
      expect(reloaded_models.first.id).to eq(models.all.first.id)

      temp_file.unlink
    end
  end
end
