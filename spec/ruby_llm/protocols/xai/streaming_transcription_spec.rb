# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../support/websocket_cassette'

RSpec.describe RubyLLM::Protocols::XAI::StreamingTranscription do
  include WebsocketCassette

  let(:config) do
    RubyLLM::Configuration.new.tap { |config| config.xai_api_key = 'test' }
  end
  let(:provider) { RubyLLM::Providers::XAI.new(config) }
  let(:protocol) { RubyLLM::Providers::XAI::Responses.new(provider, model_for(:xai, :transcription)) }
  let(:audio_path) { File.expand_path('../../../fixtures/ruby.wav', __dir__) }
  let(:segment) do
    { 'type' => 'transcript.partial', 'text' => 'Ruby is useful.', 'start' => 0.0, 'duration' => 1.0,
      'words' => [{ 'text' => 'Ruby', 'start' => 0.0, 'end' => 0.3, 'speaker' => 0 }],
      'is_final' => true, 'speech_final' => false, 'language' => 'en' }
  end

  it 'deduplicates repeated finalized segments while keeping interim revisions separate' do
    segments = []
    chunks = []
    protocol.process_transcription_segment(segment.merge('is_final' => false), segments) { |chunk| chunks << chunk }
    protocol.process_transcription_segment(segment, segments) { |chunk| chunks << chunk }
    protocol.process_transcription_segment(segment.merge('speech_final' => true), segments) { |chunk| chunks << chunk }
    protocol.process_transcription_segment({ 'type' => 'transcript.done', 'text' => '', 'duration' => 1.0 },
                                           segments) { |chunk| chunks << chunk }

    expect(chunks.map(&:type)).to eq([RubyLLM::TranscriptionChunk::PARTIAL, RubyLLM::TranscriptionChunk::SEGMENT])
    expect(chunks.first).to have_attributes(partial?: true, text: 'Ruby is useful.', delta: nil)
    expect(chunks.last).to have_attributes(delta: 'Ruby is useful.', raw: segment)
    expect(segments.size).to eq(1)
    expect(segments.first['words'].first['speaker']).to eq(0)
  end

  context 'when an utterance is longer than one chunk' do
    def final(text, start, **extra)
      words = text.split.each_with_index.map do |word, index|
        { 'text' => word, 'start' => start + index, 'end' => start + index + 1 }
      end
      segment.merge('text' => text, 'start' => start, 'duration' => words.size.to_f, 'words' => words,
                    **extra.transform_keys(&:to_s))
    end

    def transcribe(*events)
      deltas = []
      segments = []
      events.each do |event|
        protocol.process_transcription_segment(event, segments) { |chunk| deltas << chunk.delta }
      end
      [segments, deltas.join]
    end

    it 'does not repeat the chunks its final restates' do
      segments, text = transcribe(
        final('The balance is', 0.0), final('on the statement', 3.0),
        final('The balance is, on the statement today.', 0.0, speech_final: true)
      )

      expect(text).to eq('The balance is on the statement today.')
      expect(segments.last).to include('text' => 'today.', 'start' => 6.0, 'end' => 7.0)
    end

    it 'drops a final when all of its words were already locked' do
      segments, text = transcribe(
        final('The balance is', 0.0), final('on the statement', 3.0),
        final('The balance is, on the statement.', 0.0, speech_final: true)
      )

      expect(text).to eq('The balance is on the statement')
      expect(segments.map { |item| item['text'] }).to eq(['The balance is', 'on the statement'])
    end

    it 'keeps a final without word timings unchanged' do
      segments, text = transcribe(
        final('The balance is', 0.0),
        final('on the statement.', 0.0, speech_final: true).except('words'),
        final('Ready now.', 0.0, speech_final: true, words: [])
      )

      expect(text).to eq('The balance is on the statement. Ready now.')
      expect(segments.map { |item| item['text'] }).to eq(['The balance is', 'on the statement.', 'Ready now.'])
      expect(segments[1]).not_to have_key('words')
      expect(segments[2]['words']).to eq([])
    end

    it 'keeps the next utterance and other channels' do
      segments, = transcribe(
        final('Yes indeed', 0.0, channel_index: 0), final('No', 0.0, speech_final: true, channel_index: 1),
        final('Yes indeed', 2.0, speech_final: true, channel_index: 0)
      )

      expect(segments.map { |item| item['text'] }).to eq(['Yes indeed', 'No', 'Yes indeed'])
    end
  end

  it 'keeps an intentionally repeated phrase at a different audio position' do
    segments = []
    chunks = []
    [segment.except('words'), segment.except('words').merge('start' => 2.0)].each do |event|
      protocol.process_transcription_segment(event, segments) { |chunk| chunks << chunk }
    end

    expect(chunks.filter_map(&:delta).join).to eq('Ruby is useful. Ruby is useful.')
    expect(segments.map { |item| item['start'] }).to eq([0.0, 2.0])
  end

  it 'derives the wire encoding and sample rate from WAV data and preserves repeated key terms' do
    audio = RubyLLM::Transcription::WavAudio.new(File.binread(audio_path))
    url = protocol.streaming_transcription_url({ language: 'en', keyterm: %w[Ruby Rails], diarize: true }, audio:)
    params = URI.decode_www_form(URI(url).query)

    expect(url).to start_with('wss://api.x.ai/v1/stt?')
    expect(params).to include(%w[encoding pcm], %w[sample_rate 24000], %w[interim_results true],
                              %w[keyterm Ruby], %w[keyterm Rails], %w[diarize true])
  end

  it 'retains finalized text, words, language and duration when completion contains no text' do
    segments = [protocol.parse_transcription_segment(segment)]
    completed = [{ 'type' => 'transcript.done', 'text' => '', 'words' => [], 'duration' => 3.7 }]
    result = protocol.build_streamed_transcription(segments, completed,
                                                   model: model_for(:xai, :transcription), language: nil)

    expect(result).to have_attributes(text: 'Ruby is useful.', language: 'en', duration: 3.7)
    expect(result.tokens.audio_seconds).to eq(3.7)
    expect(result.words).to eq(segment['words'])
  end

  it 'leaves sample rates and channel counts to xAI' do
    audio = instance_double(RubyLLM::Transcription::WavAudio, encoding: 1, bits_per_sample: 16,
                                                              sample_rate: 32_000, channels: 10)
    params = URI.decode_www_form(URI(protocol.streaming_transcription_url({}, audio:)).query)

    expect(params).to include(%w[sample_rate 32000], %w[channels 10])
  end

  it 'rejects unsupported WAV encodings before opening a socket' do
    audio = instance_double(RubyLLM::Transcription::WavAudio, encoding: 3, bits_per_sample: 32)

    expect { protocol.streaming_transcription_url({}, audio:) }
      .to raise_error(ArgumentError, /16-bit PCM or 8-bit G.711 WAV/)
  end

  it 'keeps completion events separate for each audio channel and surfaces server errors' do
    segments = []
    completed = []
    ready = Queue.new
    done = { 'type' => 'transcript.done', 'text' => '', 'duration' => 1.0, 'channel_index' => 0 }
    [done, done, done.merge('channel_index' => 1)].each do |event|
      protocol.process_transcription_event(event, segments, completed, ready) { |chunk| chunk }
    end

    expect(completed.map { |event| event['channel_index'] }).to eq([0, 1])
    expect do
      protocol.process_transcription_event({ 'type' => 'error', 'message' => 'Invalid audio' },
                                           segments, completed, ready) { |chunk| chunk }
    end.to raise_error(RubyLLM::Error, 'Invalid audio')
  end

  it 'raises ConnectionError when the socket closes before transcript.done' do
    socket = instance_double(RubyLLM::Transport::WebsocketConnection)
    allow(RubyLLM::Transport::WebsocketConnection).to receive(:open).and_yield(socket)
    allow(socket).to receive(:each_message)
      .and_yield(JSON.generate(type: 'transcript.created')).and_yield(JSON.generate(segment))
    context = RubyLLM.context { |context_config| context_config.xai_api_key = 'test' }
    chunks = []

    expect do
      RubyLLM.transcribe(audio_path, model: model_for(:xai, :transcription), provider: :xai, context:) do |chunk|
        chunks << chunk
      end
    end.to raise_error(RubyLLM::ConnectionError, /before its final transcript/)
    expect(chunks.map(&:delta)).to eq(['Ruby is useful.'])
  end

  describe 'provider error events' do
    def stream_error(event, redact: false)
      config.redact_error_messages = redact
      protocol.process_transcription_event(event, [], [], Queue.new) { |chunk| chunk }
    rescue RubyLLM::Error => e
      e
    end

    it 'redacts provider error text while keeping provider_message and provider' do
      error = stream_error({ 'type' => 'error', 'message' => 'Secret account or audio detail' }, redact: true)

      expect(error).to be_an_instance_of(RubyLLM::Error).and have_attributes(
        message: 'xai returned an error',
        provider: 'xai',
        provider_message: 'Secret account or audio detail'
      )
    end

    it 'surfaces provider error text and provider metadata when redaction is disabled' do
      error = stream_error({ 'type' => 'error', 'message' => 'Secret account or audio detail' }, redact: false)

      expect(error).to be_an_instance_of(RubyLLM::Error).and have_attributes(
        message: 'Secret account or audio detail',
        provider: 'xai',
        provider_message: 'Secret account or audio detail'
      )
    end

    it 'uses the fallback message when the error event has no text' do
      error = stream_error({ 'type' => 'error' }, redact: true)

      expect(error).to be_an_instance_of(RubyLLM::Error).and have_attributes(
        message: 'xAI transcription failed',
        provider: 'xai',
        provider_message: nil
      )
    end
  end

  it 'streams transcription through the public API with typed chunks and word timing', :live do
    with_websocket_cassette('transcription_xai', key: 'XAI_API_KEY') do
      chunks = []
      result = RubyLLM.transcribe(audio_path, model: model_for(:xai, :transcription), provider: :xai,
                                              language: 'en', speaker_names: []) { |chunk| chunks << chunk }

      expect(result.text).to include('Ruby', 'developer happiness')
      expect(result.duration).to be > 3
      expect(result.words).not_to be_empty
      expect(result.words).to all(include('start', 'end'))
      expect(chunks).to include(have_attributes(partial?: true))
      expect(chunks.filter_map(&:delta).join).to eq(result.text)
      expect(chunks.last).to have_attributes(done?: true, text: result.text)
      expect(result.ruby_llm_usage_entries.map(&:status)).to eq([:succeeded])
    end
  end
end
