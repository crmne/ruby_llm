# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Composition do
  include_context 'with configured RubyLLM'

  describe 'basic functionality', :live do
    it 'composes a clip with Gemini' do
      clip = RubyLLM.compose('A short cheerful ukulele jingle, instrumental only.',
                             model: model_for(:gemini, :composition), provider: :gemini)

      expect(clip.data.bytesize).to be > 1000
      expect(clip.model).to eq(model_for(:gemini, :composition))
      expect(clip.format).to eq('mp3')
      expect(clip.mime_type).to eq('audio/mpeg')
      expect(clip.text).to be_a(String)
      expect(clip.tokens.output).to be_positive
    end

    it 'composes a clip on Vertex AI' do
      clip = RubyLLM.compose('A short cheerful ukulele jingle, instrumental only.',
                             model: model_for(:vertexai, :composition), provider: :vertexai,
                             assume_model_exists: true)

      expect(clip.data.bytesize).to be > 1000
      expect(clip.mime_type).to eq('audio/mpeg')
      expect(clip.text).to be_a(String)
    end

    it 'composes a sound effect of the requested length with ElevenLabs' do
      effect = RubyLLM.compose('A wooden door creaking open', model: model_for(:elevenlabs, :sound_effect),
                                                              provider: :elevenlabs, assume_model_exists: true,
                                                              duration: 2)

      expect(effect.data.bytesize).to be > 1000
      expect(effect.format).to eq('mp3')
      expect(effect.duration).to eq(2)
      expect(effect.tokens.audio_seconds).to eq(2)
    end
  end

  describe '.compose' do
    let(:model) { instance_double(RubyLLM::Model, id: 'lyria-3.5', provider: 'gemini') }
    let(:provider) { instance_double(RubyLLM::Provider, slug: 'gemini', name: 'Gemini') }
    let(:composition) { described_class.new(data: 'audio bytes', model: 'lyria-3.5') }

    before do
      allow(provider).to receive_messages(compose: composition)
      allow(RubyLLM::Models).to receive(:resolve).and_return([model, provider])
    end

    it 'uses the configured default composition model' do
      expect(RubyLLM.compose('A lo-fi beat')).to eq(composition)
      expect(RubyLLM::Models).to have_received(:resolve).with(
        'lyria-3.5', provider: nil, assume_model_exists: false, config: RubyLLM.config
      )
      expect(provider).to have_received(:compose).with(
        'A lo-fi beat', model:, duration: nil, format: nil, with: nil, provider_options: {}
      )
    end

    it 'works from a context with its own default composition model' do
      context = RubyLLM.context { |config| config.default_composition_model = 'lyria-3-clip-preview' }

      context.compose('A lo-fi beat', duration: 30, format: 'wav')

      expect(RubyLLM::Models).to have_received(:resolve).with(
        'lyria-3-clip-preview', provider: nil, assume_model_exists: false, config: context.config
      )
      expect(provider).to have_received(:compose).with(
        'A lo-fi beat', model:, duration: 30, format: 'wav', with: nil, provider_options: {}
      )
    end

    it 'reports the format and size on the instrumentation event' do
      instrumenter = CaptureInstrumenter.new
      RubyLLM.context { |config| config.instrumenter = instrumenter }.compose('A lo-fi beat')

      event = instrumenter.events.find { |name, _| name == 'composition.ruby_llm' }.last
      expect(event).to include(model: 'lyria-3.5', format: 'mp3', audio_bytes: 11, prompt: 'A lo-fi beat')
    end

    it 'rejects unknown keyword arguments' do
      expect { RubyLLM.compose('A lo-fi beat', lyrics: 'la la') }.to raise_error(ArgumentError, /unknown keyword/)
    end
  end

  describe 'usage' do
    let(:instrumenter) { CaptureInstrumenter.new }
    let(:context) { RubyLLM.context { |config| config.instrumenter = instrumenter } }

    before do
      allow(RubyLLM::Accounting::Usage).to receive(:ledger).and_return(nil)
      stub_request(:post, 'https://api.elevenlabs.io/v1/sound-generation')
        .to_return(status: 200, headers: { 'Content-Type' => 'audio/mpeg' }, body: 'mp3')
    end

    it 'reports the seconds it generated to the usage ledger, attributed to its owner' do
      context.compose('A wooden door creaking open', model: 'eleven_text_to_sound_v2', provider: :elevenlabs,
                                                     assume_model_exists: true, duration: 2, owner: 'account-1')

      usage = instrumenter.events.find { |name, _| name == 'usage.ruby_llm' }.last
      expect(usage).to include(operation: :composition, provider: 'elevenlabs', model: 'eleven_text_to_sound_v2',
                               status: :succeeded, owner: 'account-1')
      expect(usage[:tokens].audio_seconds).to eq(2)
    end

    it 'prices the seconds at the rate set with config.price' do
      RubyLLM.config.price 'eleven_text_to_sound_v2', provider: :elevenlabs,
                                                      audio_seconds: { standard: { input_per_million: 2_000 } }

      effect = RubyLLM.compose('Rain on a tin roof', model: 'eleven_text_to_sound_v2', provider: :elevenlabs,
                                                     assume_model_exists: true, duration: 10)

      expect(effect.cost.total).to be_within(1e-9).of(0.02)
    end
  end

  describe 'tracked usage' do
    it 'sums the usage and cost of every provider attempt' do
      composition = described_class.new(data: 'audio bytes', model: 'music_v1', duration: 30)
      composition.ruby_llm_usage_entries = Array.new(2) do
        instance_double(RubyLLM::Accounting::Usage::Entry, tokens: RubyLLM::Tokens.new(audio_seconds: 30),
                                                           cost: RubyLLM::Cost.new(total: 0.075),
                                                           cost_available?: true)
      end

      expect(composition.tokens.audio_seconds).to eq(60)
      expect(composition.cost.total).to be_within(1e-9).of(0.15)
    end
  end

  describe '#cost' do
    it 'prices the requested seconds at the model price per second' do
      composition = described_class.new(data: 'audio bytes', model: 'music_v1', duration: 30)
      composition.model_info = RubyLLM::Model.new(
        id: 'music_v1', provider: 'elevenlabs',
        pricing: { audio_seconds: { standard: { input_per_million: 2500 } } }
      )

      expect(composition.cost.total).to be_within(1e-9).of(0.075)
    end

    it 'leaves the cost unknown when the model chose the length' do
      composition = described_class.new(data: 'audio bytes', model: 'music_v1')
      composition.model_info = RubyLLM::Model.new(
        id: 'music_v1', provider: 'elevenlabs',
        pricing: { audio_seconds: { standard: { input_per_million: 2500 } } }
      )

      expect(composition.cost.total).to be_nil
    end
  end

  describe '#format' do
    it 'names the format of the MIME type the provider returned' do
      expect(described_class.new(data: '', model: 'lyria-3.5', mime_type: 'audio/wav').format).to eq('wav')
      expect(described_class.new(data: '', model: 'lyria-3.5', mime_type: 'audio/mpeg').format).to eq('mp3')
      expect(described_class.new(data: '', model: 'lyria-3.5', mime_type: 'audio/x-flac').format).to eq('flac')
    end

    it 'defaults to MP3' do
      composition = described_class.new(data: '', model: 'music_v1')

      expect(composition).to have_attributes(format: 'mp3', mime_type: 'audio/mpeg')
    end
  end

  describe '#save' do
    it 'writes the audio bytes and returns the path' do
      composition = described_class.new(data: 'audio bytes', model: 'music_v1')

      Dir.mktmpdir do |dir|
        path = File.join(dir, 'theme.mp3')

        expect(composition.save(path)).to eq(path)
        expect(File.binread(path)).to eq('audio bytes')
        expect(composition.to_blob).to eq('audio bytes')
      end
    end
  end

  describe '#inspect' do
    it 'summarizes the audio instead of printing it' do
      composition = described_class.new(data: 'audio bytes', model: 'music_v1', duration: 10)

      expect(composition.inspect).to eq(
        '#<RubyLLM::Composition model: "music_v1", format: "mp3", duration: 10, data: "11 bytes">'
      )
    end
  end
end
