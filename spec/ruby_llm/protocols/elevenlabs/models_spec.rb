# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::ElevenLabs::Models do
  describe '.models_url' do
    it 'lists models rather than voices' do
      expect(described_class.models_url).to eq('v1/models')
    end
  end

  describe '.parse_list_models_response' do
    it 'reads the bare array ElevenLabs returns' do
      response = Struct.new(:body).new(
        [
          {
            'model_id' => 'eleven_v3',
            'name' => 'Eleven v3',
            'can_do_text_to_speech' => true,
            'description' => 'Our most emotionally rich model.'
          },
          {
            'model_id' => 'eleven_multilingual_sts_v2',
            'name' => 'Eleven Multilingual v2 (STS)',
            'can_do_voice_conversion' => true
          }
        ]
      )

      models = described_class.parse_list_models_response(response, 'elevenlabs')
      speech = models.find { |model| model.id == 'eleven_v3' }
      conversion = models.find { |model| model.id == 'eleven_multilingual_sts_v2' }

      expect(speech.name).to eq('Eleven v3')
      expect(speech.provider).to eq('elevenlabs')
      expect(speech.family).to eq('eleven')
      expect(speech.modalities.to_h).to eq(input: ['text'], output: ['audio'])
      expect(speech.capabilities).to eq(['speech_generation'])
      expect(speech.metadata).to eq(description: 'Our most emotionally rich model.')
      expect(conversion.modalities.to_h).to eq(input: ['audio'], output: ['audio'])
    end

    it 'appends the Scribe models the list endpoint leaves out' do
      response = Struct.new(:body).new([{ 'model_id' => 'eleven_v3', 'name' => 'Eleven v3' }])

      models = described_class.parse_list_models_response(response, 'elevenlabs')
      scribe = models.find { |model| model.id == 'scribe_v2' }

      expect(scribe.name).to eq('Scribe v2')
      expect(scribe.family).to eq('scribe')
      expect(scribe.capabilities).to eq(['transcription'])
      expect(scribe.modalities.to_h).to eq(input: ['audio'], output: ['text'])
    end

    it 'keeps the listed entry when the endpoint does return a Scribe model' do
      response = Struct.new(:body).new([{ 'model_id' => 'scribe_v2', 'name' => 'Scribe v2 (listed)' }])

      models = described_class.parse_list_models_response(response, 'elevenlabs')

      expect(models.map(&:id).first(2)).to eq(%w[scribe_v2 scribe_v2_realtime])
      expect(models.count { |model| model.id == 'scribe_v2' }).to eq(1)
      expect(models.first.name).to eq('Scribe v2 (listed)')
    end

    it 'appends the music and sound effect models the list endpoint leaves out' do
      response = Struct.new(:body).new([{ 'model_id' => 'eleven_v3', 'name' => 'Eleven v3' }])

      models = described_class.parse_list_models_response(response, 'elevenlabs')
      music = models.find { |model| model.id == 'music_v1' }
      sound = models.find { |model| model.id == 'eleven_text_to_sound_v2' }

      expect(music).to have_attributes(provider: 'elevenlabs', family: 'eleven_music', type: :audio)
      expect(sound).to have_attributes(family: 'eleven_sound', type: :audio)
      expect(sound.modalities.to_h).to eq(input: ['text'], output: ['audio'])
    end

    it 'falls back to a formatted name when the entry has none' do
      response = Struct.new(:body).new([{ 'model_id' => 'eleven_flash_v2_5' }])

      models = described_class.parse_list_models_response(response, 'elevenlabs')

      expect(models.first.name).to eq('eleven_flash_v2_5')
    end
  end
end
