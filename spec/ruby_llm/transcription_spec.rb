# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Transcription, :live do
  let(:audio_path) { File.expand_path('../fixtures/ruby.wav', __dir__) }
  let(:speakers_path) { File.expand_path('../fixtures/google-speakers.wav', __dir__) }

  describe '#cost', live: false do
    it 'prices a Vertex AI transcription from the Vertex AI registry entry' do
      id = model_for(:vertexai, :transcription)
      gemini, vertexai = { 'gemini' => 0.5, 'vertexai' => 1.0 }.map do |provider, rate|
        price = { standard: { input_per_million: rate, output_per_million: rate * 4 } }
        RubyLLM::Model.new(id:, provider:, pricing: { audio_tokens: price })
      end
      allow(RubyLLM::Models).to receive(:instance).and_return(RubyLLM::Models.new([gemini, vertexai]))
      credentials = instance_double(RubyLLM::Providers::VertexAI::Credentials, headers: {})
      allow(RubyLLM::Providers::VertexAI::Credentials).to receive(:for).and_return(credentials)
      context = RubyLLM.context do |config|
        config.vertexai_project_id = 'test-project'
        config.vertexai_location = 'global'
      end
      stub_request(:post, 'https://aiplatform.googleapis.com/v1beta1/projects/test-project/locations/global/' \
                          "publishers/google/models/#{id}:generateContent")
        .to_return(headers: { 'Content-Type' => 'application/json' }, body: {
          candidates: [{ content: { role: 'model', parts: [{ text: 'Ruby is fun.' }] }, finishReason: 'STOP' }],
          usageMetadata: { promptTokenCount: 1000, candidatesTokenCount: 500, totalTokenCount: 1500 },
          modelVersion: id
        }.to_json)

      transcription = described_class.transcribe(audio_path, model: id, provider: :vertexai, context:)

      expect(transcription.text).to eq('Ruby is fun.')
      expect(transcription.model_info).to eq(vertexai)
      expect(transcription.cost.total).to be_within(1e-12).of(0.003)
      expect(transcription.ruby_llm_usage_entries).to contain_exactly(
        have_attributes(provider: 'vertexai', cost: have_attributes(total: transcription.cost.total))
      )
    end
  end

  describe 'blocked transcriptions', live: false do
    it 'raises instead of returning an empty transcript when Gemini blocks the audio' do
      model = model_for(:gemini, :transcription)
      context = RubyLLM.context { |config| config.gemini_api_key = 'test' }
      stub_request(:post, "https://generativelanguage.googleapis.com/v1beta/models/#{model}:generateContent")
        .to_return(headers: { 'Content-Type' => 'application/json' }, body: {
          promptFeedback: { blockReason: 'SAFETY' },
          usageMetadata: { promptTokenCount: 133, totalTokenCount: 133 },
          modelVersion: model
        }.to_json)

      expect { described_class.transcribe(audio_path, model:, provider: :gemini, context:) }
        .to raise_error(RubyLLM::ContentFilterError, 'Gemini blocked the transcription: SAFETY')
    end

    it 'records the tokens Gemini billed for the blocked attempt' do
      model = model_for(:gemini, :transcription)
      instrumenter = CaptureInstrumenter.new
      context = RubyLLM.context do |config|
        config.gemini_api_key = 'test'
        config.instrumenter = instrumenter
      end
      stub_request(:post, "https://generativelanguage.googleapis.com/v1beta/models/#{model}:generateContent")
        .to_return(headers: { 'Content-Type' => 'application/json' }, body: {
          candidates: [{ finishReason: 'SAFETY' }],
          usageMetadata: { promptTokenCount: 133, candidatesTokenCount: 0, totalTokenCount: 133 }
        }.to_json)

      expect { described_class.transcribe(audio_path, model:, provider: :gemini, context:) }
        .to raise_error(RubyLLM::ContentFilterError)

      usage = instrumenter.events.find { |name, _| name == 'usage.ruby_llm' }.last
      expect(usage).to include(operation: :transcription, status: :failed)
      expect(usage[:tokens].to_h).to eq(input_tokens: 133, output_tokens: 0)
      expect(usage[:cost].total).not_to be_nil
    end
  end

  describe 'basic functionality' do
    each_model(TRANSCRIPTION_MODELS) do |provider, model, model_info|
      it "#{provider}/#{model} can transcribe audio" do
        transcription = RubyLLM.transcribe(audio_path, model: model, provider: provider,
                                                       **model_info.slice(:assume_model_exists))

        expect(transcription.text).to match(/ruby/i)
        expect(transcription.model).to eq(model)
      end

      it "#{provider}/#{model} can transcribe with language hint" do
        transcription = RubyLLM.transcribe(audio_path, model: model, provider: provider, language: 'en',
                                                       **model_info.slice(:assume_model_exists))

        expect(transcription.text).to match(/ruby/i)
        expect(transcription.model).to eq(model)
      end
    end

    it "xai/#{model_for(:xai, :transcription)} labels words with speakers when speaker names are given" do
      transcription = RubyLLM.transcribe(audio_path, model: model_for(:xai, :transcription), provider: :xai,
                                                     speaker_names: [])

      expect(transcription.text).to match(/ruby/i)
      expect(transcription.words).to be_an(Array)
      expect(transcription.words.first).to have_key('speaker')
    end

    it "mistral/#{model_for(:mistral, :transcription)} labels segments with speakers when speaker names are given" do
      transcription = RubyLLM.transcribe(audio_path, model: model_for(:mistral, :transcription), provider: :mistral,
                                                     speaker_names: [])

      expect(transcription.text).to match(/ruby/i)
      expect(transcription.segments).to be_an(Array)
      expect(transcription.segments.first).to have_key('speaker_id')
    end

    it "openai/#{model_for(:openai, :streaming_transcription)} " \
       'streams text deltas and returns the final transcription' do
      chunks = []

      transcription = RubyLLM.transcribe(audio_path, model: model_for(:openai, :streaming_transcription),
                                                     provider: :openai) do |chunk|
        chunks << chunk
      end

      expect(chunks).not_to be_empty
      expect(chunks.first).to be_a(RubyLLM::TranscriptionChunk)
      expect(chunks.filter_map(&:delta).join).to match(/ruby/i)
      expect(chunks.last).to be_done
      expect(transcription.text).to match(/ruby/i)
      expect(transcription.model).to eq(model_for(:openai, :streaming_transcription))
    end

    it "openai/#{model_for(:openai, :language_list_transcription)} sends a language hint as languages" do
      model = model_for(:openai, :language_list_transcription)

      transcription = RubyLLM.transcribe(audio_path, model:, provider: :openai, language: 'en')

      expect(transcription.text).to match(/ruby/i)
      expect(transcription.model).to eq(model)
      expect(a_request(:post, 'https://api.openai.com/v1/audio/transcriptions').with do |request|
        request.body.include?("name=\"languages[]\"\r\n\r\nen\r\n") && !request.body.include?('name="language"')
      end).to have_been_made.once
    end

    it "openai/#{model_for(:openai, :transcription)} streams segments labelled with speakers" do
      chunks = []

      transcription = RubyLLM.transcribe(audio_path, model: model_for(:openai, :transcription),
                                                     provider: :openai) do |chunk|
        chunks << chunk
      end

      segments = chunks.select(&:segment?)
      expect(segments).not_to be_empty
      expect(segments.first.segment).to have_key('speaker')
      expect(transcription.text).to match(/ruby/i)
      expect(transcription.segments).to eq(segments.map(&:segment))
    end

    it 'streams Mistral transcriptions with speaker segments and usage' do
      chunks = []

      transcription = RubyLLM.transcribe(audio_path, model: model_for(:mistral, :transcription),
                                                     provider: :mistral, speaker_names: []) do |chunk|
        chunks << chunk
      end

      expect(chunks.last).to be_done
      expect(transcription.text).to match(/ruby/i)
      expect(transcription.segments.first).to have_key('speaker_id')
      expect(transcription.tokens.audio_seconds).to be_positive
      expect(transcription.duration).to be_positive
    end

    it "meta/#{model_for(:meta, :transcription)} labels turns with speakers when speaker names are given" do
      transcription = RubyLLM.transcribe(speakers_path, model: model_for(:meta, :transcription), provider: :meta,
                                                        speaker_names: [])

      expect(transcription.text).not_to be_empty
      expect(transcription.segments.first.speaker).to be_present
      expect(transcription.segments.first.start).to be_a(Numeric)
    end

    it "meta/#{model_for(:meta, :transcription)} streams turns labelled with speakers" do
      chunks = []

      transcription = RubyLLM.transcribe(speakers_path, model: model_for(:meta, :transcription), provider: :meta,
                                                        speaker_names: []) do |chunk|
        chunks << chunk
      end

      expect(chunks.find(&:segment?).segment.speaker).to be_present
      expect(chunks.last).to be_done
      expect(transcription.text).not_to be_empty
      expect(transcription.duration).to be_positive
    end

    it "meta/#{model_for(:meta, :transcription)} streams a transcript with no turns" do
      chunks = []

      transcription = RubyLLM.transcribe(audio_path, model: model_for(:meta, :transcription),
                                                     provider: :meta) { |chunk| chunks << chunk }

      expect(chunks.filter_map(&:delta).join).to match(/ruby/i)
      expect(chunks.last).to be_done
      expect(transcription.text).to match(/ruby/i)
    end

    it 'raises for providers that do not stream transcriptions' do
      expect do
        RubyLLM.transcribe(audio_path, model: model_for(:gemini), provider: :gemini) { |chunk| chunk }
      end.to raise_error(RubyLLM::Error, /doesn't support streaming transcription/)
    end

    it 'validates model existence' do
      expect do
        RubyLLM.transcribe(audio_path, model: 'invalid-transcription-model')
      end.to raise_error(RubyLLM::ModelNotFoundError)
    end

    it 'rejects unknown keyword arguments' do
      expect do
        RubyLLM.transcribe(audio_path, unsupported: true)
      end.to raise_error(ArgumentError, /unknown keyword/)
    end
  end
end
