# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Support::Deprecator do
  around do |example|
    original_behavior = RubyLLM.config.deprecation_behavior
    example.run
  ensure
    RubyLLM.config.deprecation_behavior = original_behavior
  end

  describe '#warn' do
    it 'can raise deprecations for strict test suites' do
      RubyLLM.config.deprecation_behavior = :raise

      expect { described_class.new.warn('old API') }.to raise_error(RubyLLM::DeprecationError, 'old API')
    end

    it 'can silence deprecations' do
      allow(RubyLLM.logger).to receive(:warn)
      RubyLLM.config.deprecation_behavior = :silence

      described_class.new.warn('old API')

      expect(RubyLLM.logger).not_to have_received(:warn)
    end
  end

  describe '#deprecated_model' do
    subject(:deprecator) { described_class.new }

    let(:config) { RubyLLM::Configuration.new }

    before { allow(RubyLLM.logger).to receive(:warn) }

    def model(id: 'gpt-5-mini', **metadata)
      RubyLLM::Model.new(id:, provider: 'openai', metadata:)
    end

    it 'warns once per model with the shutdown date' do
      2.times { deprecator.deprecated_model(model(shutdown_date: '2999-12-11'), config:) }
      deprecator.deprecated_model(model(id: 'gpt-5-nano', shutdown_date: '2999-12-11'), config:)

      expect(RubyLLM.logger).to have_received(:warn).with(
        'OpenAI model gpt-5-mini is deprecated and shuts down on 2999-12-11. Move to a current model before then.'
      ).once
      expect(RubyLLM.logger).to have_received(:warn).with(/gpt-5-nano/).once
    end

    it 'says a model whose shutdown date has passed was shut down' do
      deprecator.deprecated_model(model(shutdown_date: '2026-10-23'), config:)

      expect(RubyLLM.logger).to have_received(:warn)
        .with('OpenAI model gpt-5-mini was shut down on 2026-10-23. Requests to it are expected to fail.')
    end

    it 'warns without a date when models.dev marks the model deprecated' do
      deprecator.deprecated_model(model(status: 'deprecated'), config:)

      expect(RubyLLM.logger).to have_received(:warn).with(
        'OpenAI model gpt-5-mini is deprecated. Move to a current model before the provider shuts it down.'
      )
    end

    it 'writes to the logger of the configuration it is given' do
      config.logger = instance_double(Logger, warn: nil)

      deprecator.deprecated_model(model(status: 'deprecated'), config:)

      expect(config.logger).to have_received(:warn).with(/gpt-5-mini is deprecated/)
      expect(RubyLLM.logger).not_to have_received(:warn)
    end

    it 'names an unregistered provider by its slug' do
      gone = RubyLLM::Model.new(id: 'old-model', provider: 'unregistered', metadata: { status: 'deprecated' })

      deprecator.deprecated_model(gone, config:)

      expect(RubyLLM.logger).to have_received(:warn).with(/\Aunregistered model old-model is deprecated/)
    end

    it 'ignores current models and a missing model' do
      deprecator.deprecated_model(model(status: 'beta'), config:)
      deprecator.deprecated_model(nil, config:)

      expect(RubyLLM.logger).not_to have_received(:warn)
    end

    it 'can raise for strict test suites' do
      config.model_deprecation_behavior = :raise

      expect { deprecator.deprecated_model(model(status: 'deprecated'), config:) }
        .to raise_error(RubyLLM::DeprecationError, /gpt-5-mini is deprecated/)
    end

    it 'can be silenced' do
      config.model_deprecation_behavior = :silence

      deprecator.deprecated_model(model(status: 'deprecated'), config:)

      expect(RubyLLM.logger).not_to have_received(:warn)
    end
  end
end
