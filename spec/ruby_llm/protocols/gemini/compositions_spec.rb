# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Gemini::Compositions do
  let(:protocol) { Object.new.extend(described_class) }
  let(:model) { model_for(:gemini, :composition) }

  describe '#composition_url' do
    it 'generates content with the model' do
      expect(protocol.composition_url(model:)).to eq("models/#{model}:generateContent")
    end
  end

  describe '#render_composition_payload' do
    it 'sends the prompt as the only part' do
      payload = protocol.render_composition_payload('A lo-fi beat', model:, with: [])

      expect(payload).to eq(contents: [{ role: 'user', parts: [{ text: 'A lo-fi beat' }] }])
    end

    it 'adds reference media after the prompt' do
      image = RubyLLM::Attachment.new('spec/fixtures/ruby.png')

      parts = protocol.render_composition_payload('A theme for this', model:, with: [image])
                      .dig(:contents, 0, :parts)

      expect(parts.last).to eq(inline_data: { mime_type: 'image/png', data: image.encoded })
    end

    it 'names the audio format in the response format' do
      payload = protocol.render_composition_payload('A lo-fi beat', model:, with: [], format: 'wav')

      expect(payload[:generationConfig]).to eq(responseFormat: { audio: { mimeType: 'AUDIO_WAV' } })
    end
  end

  describe '#parse_composition_response' do
    let(:body) do
      {
        'candidates' => [{
          'content' => {
            'parts' => [
              { 'text' => '<instrumental>' },
              { 'inlineData' => { 'mimeType' => 'audio/mpeg', 'data' => Base64.strict_encode64('ID3 audio') } }
            ],
            'role' => 'model'
          },
          'finishReason' => 'STOP'
        }],
        'usageMetadata' => { 'promptTokenCount' => 10, 'candidatesTokenCount' => 308, 'totalTokenCount' => 318 },
        'modelVersion' => model
      }
    end

    it 'reads the inline audio, the text beside it, and the usage' do
      composition = protocol.parse_composition_response(Struct.new(:body).new(body), model:)

      expect(composition).to have_attributes(data: 'ID3 audio', model:, format: 'mp3', mime_type: 'audio/mpeg',
                                             text: '<instrumental>', duration: nil)
      expect(composition.tokens).to have_attributes(input: 10, output: 308)
    end

    it 'leaves the text empty when the model wrote none' do
      body['candidates'][0]['content']['parts'].shift

      expect(protocol.parse_composition_response(Struct.new(:body).new(body), model:).text).to be_nil
    end

    it 'raises when the response holds no audio' do
      body['candidates'][0]['content']['parts'].pop

      expect { protocol.parse_composition_response(Struct.new(:body).new(body), model:) }
        .to raise_error(RubyLLM::Error, /Gemini returned no audio/)
    end
  end

  describe 'composing' do
    include_context 'with configured RubyLLM'

    it 'keeps the usage Gemini reported when it returns no audio' do
      instrumenter = CaptureInstrumenter.new
      context = RubyLLM.context { |config| config.instrumenter = instrumenter }
      allow(RubyLLM::Accounting::Usage).to receive(:ledger).and_return(nil)
      stub_request(:post, "https://generativelanguage.googleapis.com/v1beta/models/#{model}:generateContent")
        .to_return(headers: { 'Content-Type' => 'application/json' }, body: {
          candidates: [{ content: { role: 'model', parts: [{ text: '<instrumental>' }] } }],
          usageMetadata: { promptTokenCount: 10, candidatesTokenCount: 4 }
        }.to_json)

      expect { context.compose('A lo-fi beat', model:, provider: :gemini) }
        .to raise_error(RubyLLM::Error, /no audio/)

      usage = instrumenter.events.find { |name, _| name == 'usage.ruby_llm' }.last
      expect(usage[:tokens]).to have_attributes(input: 10, output: 4)
    end

    it 'refuses a duration, which Lyria takes from the prompt' do
      expect { RubyLLM.compose('A lo-fi beat', model:, provider: :gemini, duration: 30) }
        .to raise_error(ArgumentError, /does not accept duration/)
    end

    it 'does not stream' do
      expect { RubyLLM.compose('A lo-fi beat', model:, provider: :gemini) { |chunk| chunk } }
        .to raise_error(RubyLLM::Error, /doesn't support streaming music and sound/)
    end
  end
end
