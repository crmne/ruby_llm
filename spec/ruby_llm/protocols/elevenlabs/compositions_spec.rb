# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::ElevenLabs::Compositions do
  let(:protocol) { Object.new.extend(RubyLLM::Protocols::ElevenLabs::Speech, described_class) }
  let(:music) { model_for(:elevenlabs, :music) }
  let(:sound_effect) { model_for(:elevenlabs, :sound_effect) }

  describe '#composition_url' do
    it 'sends music to the music endpoint and leaves the format to ElevenLabs' do
      expect(protocol.composition_url(model: music)).to eq('v1/music')
    end

    it 'streams music from the stream endpoint' do
      expect(protocol.composition_url(model: music, streaming: true)).to eq('v1/music/stream')
    end

    it 'sends sound effects to the sound generation endpoint' do
      expect(protocol.composition_url(model: sound_effect)).to eq('v1/sound-generation')
    end

    it 'maps a format onto an ElevenLabs output format' do
      expect(protocol.composition_url(model: music, format: 'pcm')).to eq('v1/music?output_format=pcm_44100')
      expect(protocol.composition_url(model: sound_effect, format: 'mp3_44100_192'))
        .to eq('v1/sound-generation?output_format=mp3_44100_192')
    end
  end

  describe '#render_composition_payload' do
    it 'asks for music of the requested length in milliseconds' do
      payload = protocol.render_composition_payload('A heroic theme', model: music, duration: 12.5)

      expect(payload).to eq(prompt: 'A heroic theme', model_id: music, music_length_ms: 12_500)
    end

    it 'asks for a sound effect of the requested length in seconds' do
      payload = protocol.render_composition_payload('A door creaking', model: sound_effect, duration: 2)

      expect(payload).to eq(text: 'A door creaking', model_id: sound_effect, duration_seconds: 2)
    end

    it 'leaves the length to the model when none is given, and merges provider options' do
      payload = protocol.render_composition_payload('A heroic theme', model: music,
                                                                      provider_options: { force_instrumental: true })

      expect(payload).to eq(prompt: 'A heroic theme', model_id: music, force_instrumental: true)
    end

    it 'renders the fields of the model that provider options send' do
      effect = protocol.render_composition_payload('A door creaking', model: music, duration: 2,
                                                                      provider_options: { model_id: sound_effect })
      song = protocol.render_composition_payload('A heroic theme', model: sound_effect, duration: 2,
                                                                   provider_options: { 'model_id' => music })

      expect(effect).to eq(text: 'A door creaking', model_id: sound_effect, duration_seconds: 2)
      expect(song).to eq(prompt: 'A heroic theme', model_id: music, music_length_ms: 2000)
    end
  end

  describe '#parse_composition_response' do
    it 'keeps the raw audio and the container that was requested' do
      response = instance_double(Faraday::Response, body: 'audio bytes')

      composition = protocol.parse_composition_response(response, model: music, duration: 10, format: 'opus')

      expect(composition).to have_attributes(data: 'audio bytes', model: music, duration: 10, format: 'opus')
    end

    it 'reports MP3 when ElevenLabs picked the format' do
      response = instance_double(Faraday::Response, body: 'audio bytes')

      expect(protocol.parse_composition_response(response, model: music).mime_type).to eq('audio/mpeg')
    end
  end

  describe 'composing' do
    include_context 'with configured RubyLLM'

    it 'streams music in chunks and still returns the whole recording' do
      stub_request(:post, 'https://api.elevenlabs.io/v1/music/stream')
        .with(body: { prompt: 'A heroic theme', model_id: music, music_length_ms: 3000 }.to_json)
        .to_return(status: 200, headers: { 'Content-Type' => 'audio/mpeg' }, body: 'mp3 bytes')
      chunks = []

      composition = RubyLLM.compose('A heroic theme', model: music, provider: :elevenlabs, assume_model_exists: true,
                                                      duration: 3) { |chunk| chunks << chunk }

      expect(chunks.map(&:data).join).to eq('mp3 bytes')
      expect(chunks).to all(have_attributes(format: 'mp3', mime_type: 'audio/mpeg'))
      expect(composition).to have_attributes(data: 'mp3 bytes', duration: 3)
    end

    it 'streams the format it asked for' do
      stub_request(:post, 'https://api.elevenlabs.io/v1/music/stream?output_format=pcm_44100')
        .to_return(status: 200, headers: { 'Content-Type' => 'audio/pcm' }, body: 'pcm bytes')
      chunks = []

      composition = RubyLLM.compose('A heroic theme', model: music, provider: :elevenlabs, assume_model_exists: true,
                                                      format: 'pcm') { |chunk| chunks << chunk }

      expect(chunks).to all(have_attributes(format: 'pcm', mime_type: 'audio/pcm'))
      expect(composition).to have_attributes(data: 'pcm bytes', format: 'pcm')
    end

    it 'refuses to stream a sound effect, which ElevenLabs returns whole' do
      expect do
        RubyLLM.compose('A door creaking', model: sound_effect, provider: :elevenlabs,
                                           assume_model_exists: true) { |chunk| chunk }
      end.to raise_error(RubyLLM::Error, /doesn't stream sound effects/)
    end

    it 'records the length and model that provider options sent' do
      stub_request(:post, 'https://api.elevenlabs.io/v1/sound-generation')
        .with(body: { text: 'A door creaking', model_id: 'eleven_text_to_sound_v3', duration_seconds: 5 }.to_json)
        .to_return(status: 200, headers: { 'Content-Type' => 'audio/mpeg' }, body: 'mp3')

      overrides = { 'model_id' => 'eleven_text_to_sound_v3', duration_seconds: 5 }
      effect = RubyLLM.compose('A door creaking', model: sound_effect, provider: :elevenlabs, assume_model_exists: true,
                                                  duration: 2, provider_options: overrides)

      expect(effect).to have_attributes(duration: 5, model: 'eleven_text_to_sound_v3')
    end

    it 'names the model that provider options sent in its usage' do
      instrumenter = CaptureInstrumenter.new
      context = RubyLLM.context { |config| config.instrumenter = instrumenter }
      allow(RubyLLM::Accounting::Usage).to receive(:ledger).and_return(nil)
      stub_request(:post, 'https://api.elevenlabs.io/v1/sound-generation')
        .to_return(status: 200, headers: { 'Content-Type' => 'audio/mpeg' }, body: 'mp3')

      context.compose('A door creaking', model: sound_effect, provider: :elevenlabs, assume_model_exists: true,
                                         provider_options: { model_id: 'eleven_text_to_sound_v3' })

      usage = instrumenter.events.find { |name, _| name == 'usage.ruby_llm' }.last
      expect(usage).to include(model: 'eleven_text_to_sound_v3', status: :succeeded)
    end

    it 'lets a NotImplementedError from the block through' do
      stub_request(:post, 'https://api.elevenlabs.io/v1/music/stream')
        .to_return(status: 200, headers: { 'Content-Type' => 'audio/mpeg' }, body: 'mp3 bytes')

      expect do
        RubyLLM.compose('A heroic theme', model: music, provider: :elevenlabs, assume_model_exists: true) do
          raise NotImplementedError, 'no player yet'
        end
      end.to raise_error(NotImplementedError, 'no player yet')
    end

    it 'records a music length set through provider options in seconds' do
      stub_request(:post, 'https://api.elevenlabs.io/v1/music')
        .to_return(status: 200, headers: { 'Content-Type' => 'audio/mpeg' }, body: 'mp3')

      song = RubyLLM.compose('A heroic theme', model: music, provider: :elevenlabs, assume_model_exists: true,
                                               duration: 3, provider_options: { music_length_ms: 15_500 })

      expect(song.duration).to eq(15.5)
    end

    it 'leaves the length unknown when provider options hand it to the model' do
      stub_request(:post, 'https://api.elevenlabs.io/v1/music')
        .with(body: { prompt: 'A heroic theme', model_id: music, music_length_ms: nil }.to_json)
        .to_return(status: 200, headers: { 'Content-Type' => 'audio/mpeg' }, body: 'mp3')

      song = RubyLLM.compose('A heroic theme', model: music, provider: :elevenlabs, assume_model_exists: true,
                                               duration: 3, provider_options: { music_length_ms: nil })

      expect(song.duration).to be_nil
    end

    it 'keeps the attempt billed when the block fails after audio arrived' do
      instrumenter = CaptureInstrumenter.new
      context = RubyLLM.context { |config| config.instrumenter = instrumenter }
      allow(RubyLLM::Accounting::Usage).to receive(:ledger).and_return(nil)
      stub_request(:post, 'https://api.elevenlabs.io/v1/music/stream')
        .to_return(status: 200, headers: { 'Content-Type' => 'audio/mpeg' }, body: 'mp3 bytes')
      failure = RubyLLM::ServerError.new('boom', response: Struct.new(:status, :body).new(500, ''))

      expect do
        context.compose('A heroic theme', model: music, provider: :elevenlabs, assume_model_exists: true,
                                          duration: 3) { raise failure }
      end.to raise_error(failure)

      usage = instrumenter.events.find { |name, _| name == 'usage.ruby_llm' }.last
      expect(usage).to include(status: :failed)
      expect(usage[:tokens]&.input).to be_nil
    end

    it 'leaves a bare reference stream unread when it refuses it' do
      io = StringIO.new("line one\nline two\n")

      expect do
        RubyLLM.compose('A heroic theme', model: music, provider: :elevenlabs, assume_model_exists: true, with: io)
      end.to raise_error(ArgumentError, /does not accept with/)
      expect(io.pos).to eq(0)
    end

    it 'refuses reference media, which the API cannot carry' do
      expect do
        RubyLLM.compose('A heroic theme', model: music, provider: :elevenlabs, assume_model_exists: true,
                                          with: 'spec/fixtures/ruby.wav')
      end.to raise_error(ArgumentError, /does not accept with/)
    end
  end
end
