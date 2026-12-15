# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::ChatCompletions::Transcription do
  describe 'stream completion' do
    include_context 'with configured RubyLLM'

    def transcribe_stream(base, event, &block)
      audio = File.expand_path('../../../fixtures/ruby.wav', __dir__)
      context = RubyLLM.context { |config| config.openai_api_base = base }
      stub_request(:post, "#{base}/audio/transcriptions").to_return(body: "data: #{event.to_json}\n\n")
      context.transcribe(audio, model: model_for(:openai, :streaming_transcription), provider: :openai, &block)
    end

    %w[delta segment].each do |kind|
      it "rejects a hosted stream ending with a #{kind}" do
        event = { type: "transcript.text.#{kind}", delta: 'half', text: 'half' }
        chunks = []
        expect { transcribe_stream('https://api.openai.com/v1', event) { |chunk| chunks << chunk } }
          .to raise_error(RubyLLM::ConnectionError, /ended before completion/) do |error|
            expect(error.response.status).to eq(200)
          end
        expect(chunks.map(&:raw)).to eq([event.transform_keys(&:to_s)])
      end
    end

    it 'keeps delta-only streams on compatible endpoints' do
      event = { type: 'transcript.text.delta', delta: 'all' }
      expect(transcribe_stream('https://transcription.example/v1', event, &:itself).text).to eq('all')
    end
  end

  describe '.render_transcription_payload' do
    it 'defaults diarize models to diarized_json and chooses no chunking strategy' do
      payload = described_class.render_transcription_payload(
        'file-part', model: 'gpt-4o-transcribe-diarize', language: nil
      )

      expect(payload).to eq(
        model: 'gpt-4o-transcribe-diarize',
        file: 'file-part',
        response_format: 'diarized_json'
      )
    end

    it 'keeps the format the caller asked for on a diarize model' do
      payload = described_class.render_transcription_payload(
        'file-part', model: 'gpt-4o-transcribe-diarize', language: nil, format: 'json'
      )

      expect(payload[:response_format]).to eq('json')
    end

    it 'sets no defaults for other models' do
      payload = described_class.render_transcription_payload('file-part', model: 'whisper-1', language: 'en')

      expect(payload).to eq(model: 'whisper-1', file: 'file-part', language: 'en')
    end

    it 'sends a language hint to gpt-transcribe as languages' do
      payload = described_class.render_transcription_payload('file-part', model: 'gpt-transcribe', language: 'es')

      expect(payload).to eq(model: 'gpt-transcribe', file: 'file-part', languages: ['es'])
    end

    it 'sends candidate languages to a gpt-transcribe snapshot as languages' do
      payload = described_class.render_transcription_payload(
        'file-part', model: 'gpt-transcribe-2026-07-28', language: %w[en fr]
      )

      expect(payload).to eq(model: 'gpt-transcribe-2026-07-28', file: 'file-part', languages: %w[en fr])
    end

    it 'keeps language for a deployment named after gpt-transcribe' do
      payload = described_class.render_transcription_payload(
        'file-part', model: 'gpt-transcribe-production', language: 'es'
      )

      expect(payload).to eq(model: 'gpt-transcribe-production', file: 'file-part', language: 'es')
    end

    it 'sends no language field to gpt-transcribe without a hint' do
      payload = described_class.render_transcription_payload('file-part', model: 'gpt-transcribe', language: nil)

      expect(payload).to eq(model: 'gpt-transcribe', file: 'file-part')
    end

    it 'maps format to response_format' do
      payload = described_class.render_transcription_payload(
        'file-part', model: 'whisper-1', language: nil, format: 'verbose_json'
      )

      expect(payload[:response_format]).to eq('verbose_json')
    end

    it 'maps speaker names and references to the known speaker fields' do
      reference = File.expand_path('../../../fixtures/ruby.wav', __dir__)
      payload = described_class.render_transcription_payload(
        'file-part', model: 'gpt-4o-transcribe-diarize', language: nil,
                     speaker_names: ['Alice'], speaker_references: [reference]
      )

      expect(payload[:known_speaker_names]).to eq(['Alice'])
      expect(payload[:known_speaker_references].length).to eq(1)
    end

    it 'encodes a speaker reference given as an attachment' do
      reference = RubyLLM::Attachment.new(File.expand_path('../../../fixtures/ruby.wav', __dir__))
      payload = described_class.render_transcription_payload(
        'file-part', model: 'gpt-4o-transcribe-diarize', language: nil,
                     speaker_names: ['Alice'], speaker_references: [reference]
      )

      expect(payload[:known_speaker_references].first).to start_with('data:audio/wav;base64,')
    end

    it 'merges provider options over rendered defaults' do
      payload = described_class.render_transcription_payload(
        'file-part', model: 'gpt-4o-transcribe-diarize', language: nil,
                     provider_options: { chunking_strategy: { type: 'server_vad' }, response_format: 'json' }
      )

      expect(payload[:chunking_strategy]).to eq(type: 'server_vad')
      expect(payload[:response_format]).to eq('json')
    end
  end

  describe '.parse_transcription_response' do
    it 'preserves word-level timestamp data from verbose transcription responses' do
      words = [
        { 'word' => 'Hello', 'start' => 0.0, 'end' => 0.5 },
        { 'word' => 'world', 'start' => 0.6, 'end' => 1.0 }
      ]
      response_body = {
        'text' => 'Hello world',
        'language' => 'english',
        'duration' => 1.0,
        'segments' => [
          { 'id' => 0, 'text' => 'Hello world', 'start' => 0.0, 'end' => 1.0 }
        ],
        'words' => words,
        'usage' => {
          'input_tokens' => 12,
          'output_tokens' => 3
        }
      }
      response = instance_double(Faraday::Response, body: response_body)

      transcription = described_class.parse_transcription_response(response, model: 'whisper-1')

      expect(transcription.text).to eq('Hello world')
      expect(transcription.words).to eq(words)
      expect(transcription.segments).to eq(response_body['segments'])
      expect(transcription.tokens.input).to eq(12)
      expect(transcription.tokens.output).to eq(3)
      expect(transcription.tokens.audio_seconds).to be_nil
    end

    it 'counts the audio seconds a duration-billed model reports' do
      body = { 'text' => 'Hello', 'usage' => { 'type' => 'duration', 'seconds' => 9 } }
      response = instance_double(Faraday::Response, body:)

      transcription = described_class.parse_transcription_response(response, model: 'whisper-1')

      expect(transcription.tokens).to have_attributes(audio_seconds: 9, input: nil)
    end

    it 'counts the reported duration when the provider reports no token usage' do
      body = { 'text' => 'Hello', 'duration' => 8.47 }
      response = instance_double(Faraday::Response, body:)

      transcription = described_class.parse_transcription_response(response, model: 'whisper-large-v3')

      expect(transcription.tokens.audio_seconds).to eq(8.47)
    end
  end
end
