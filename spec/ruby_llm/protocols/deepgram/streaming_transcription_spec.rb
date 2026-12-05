# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Deepgram::StreamingTranscription do
  let(:protocol) { Object.new.extend(described_class) }

  it 'separates revisable partials from timed committed segments and word speakers' do
    event = { 'type' => 'Results', 'start' => 1.2, 'duration' => 0.8, 'channel_index' => [0, 1],
              'channel' => { 'alternatives' => [{ 'transcript' => 'Hello Ruby.',
                                                  'words' => [{ 'word' => 'hello', 'speaker' => 0 }] }] } }
    segments = []
    chunks = []
    protocol.process_transcription_result(event, segments) { |chunk| chunks << chunk }
    expect(segments).to be_empty

    protocol.process_transcription_result(event.merge('is_final' => true), segments) { |chunk| chunks << chunk }

    expect(chunks.first).to have_attributes(partial?: true, text: 'Hello Ruby.', delta: nil)
    expect(chunks.last).to have_attributes(segment?: true, delta: 'Hello Ruby.')
    expect(segments.first).to include('start' => 1.2, 'end' => 2.0, 'channel' => 0)
    expect(segments.first.fetch('words').first).to include('speaker' => 0)
  end

  it 'counts the seconds it is billed by' do
    result = protocol.build_live_transcription([{ 'text' => 'Hello.' }], { 'duration' => 3.7 },
                                               model: model_for(:deepgram, :transcription), language: nil)

    expect(result.duration).to eq(3.7)
    expect(result.tokens.audio_seconds).to eq(3.7)
  end

  it 'sends all audio bytes before requesting the final transcript and connection close' do
    socket = instance_double(RubyLLM::Transport::WebsocketConnection)
    bytes = []
    allow(socket).to receive(:send_binary) { |data| bytes << data }
    allow(socket).to receive(:send_text) do
      expect(bytes.join).to eq('a'.b * 20_000)
    end

    protocol.send_transcription_audio(socket, 'a'.b * 20_000)

    expect(socket).to have_received(:send_text).with(JSON.generate(type: 'CloseStream')).once
  end

  describe 'provider error events' do
    let(:audio_path) { File.expand_path('../../../fixtures/ruby.wav', __dir__) }

    def stream_error(*events, redact: false)
      socket = instance_double(RubyLLM::Transport::WebsocketConnection)
      allow(RubyLLM::Transport::WebsocketConnection).to receive(:open).and_yield(socket)
      allow(socket).to receive(:each_message) do |&block|
        events.each { |event| block.call(JSON.generate(event)) }
      end
      context = RubyLLM.context do |config|
        config.deepgram_api_key = 'test'
        config.redact_error_messages = redact
      end
      RubyLLM.transcribe(audio_path, model: model_for(:deepgram, :transcription), provider: :deepgram,
                                     context:) { |_chunk| nil }
    rescue RubyLLM::Error => e
      e
    end

    it 'redacts provider error text while keeping provider_message and provider' do
      error = stream_error({ 'type' => 'UtteranceEnd' },
                           { 'type' => 'Error', 'description' => 'Secret account or audio detail' }, redact: true)

      expect(error).to be_an_instance_of(RubyLLM::Error).and have_attributes(
        message: 'deepgram returned an error',
        provider: 'deepgram',
        provider_message: 'Secret account or audio detail'
      )
    end

    it 'surfaces provider error text when redaction is disabled' do
      error = stream_error({ 'type' => 'Error', 'message' => 'Invalid audio' }, redact: false)

      expect(error).to be_an_instance_of(RubyLLM::Error).and have_attributes(
        message: 'Invalid audio',
        provider: 'deepgram',
        provider_message: 'Invalid audio'
      )
    end

    it 'uses the fallback message when the error event has no text' do
      error = stream_error({ 'type' => 'Error' }, redact: true)

      expect(error).to be_an_instance_of(RubyLLM::Error).and have_attributes(
        message: 'Deepgram transcription failed',
        provider: 'deepgram',
        provider_message: nil
      )
    end

    it 'raises ConnectionError when the socket closes before the completion metadata' do
      result = { 'type' => 'Results', 'is_final' => true, 'start' => 0.0, 'duration' => 1.0,
                 'channel' => { 'alternatives' => [{ 'transcript' => 'Hello' }] } }

      expect(stream_error(result)).to be_an_instance_of(RubyLLM::ConnectionError)
        .and have_attributes(message: /before its completion metadata/)
    end
  end
end
