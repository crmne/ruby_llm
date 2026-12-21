# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Interactions::Compositions do
  let(:model) { model_for(:vertexai, :composition) }
  let(:provider) do
    config = RubyLLM::Configuration.new
    config.gemini_api_key = 'test'
    RubyLLM::Providers::Gemini.new(config)
  end
  let(:protocol) { RubyLLM::Protocols::Interactions.new(provider, RubyLLM::Model.default(model, 'gemini')) }

  def completed
    { 'status' => 'completed', 'service_tier' => 'standard', 'object' => 'interaction', 'model' => model,
      'steps' => [
        { 'content' => [{ 'text' => '<instrumental>', 'type' => 'text' }], 'type' => 'model_output' },
        { 'content' => [{ 'text' => "Caption: A bright ukulele jingle.\nBPM: 128.0", 'type' => 'text' }],
          'type' => 'model_output' },
        { 'content' => [{ 'data' => Base64.strict_encode64('ID3 audio'), 'mime_type' => 'audio/mpeg',
                          'type' => 'audio' }],
          'type' => 'model_output' }
      ] }
  end

  describe '#render_composition_payload' do
    it 'sends an unstored interaction with the prompt' do
      payload = protocol.render_composition_payload('A lo-fi beat', model:, with: [])

      expect(payload).to eq(model:, store: false, input: [{ type: 'text', text: 'A lo-fi beat' }])
    end

    it 'puts reference media before the prompt and names the audio format' do
      image = RubyLLM::Attachment.new('spec/fixtures/ruby.png')

      payload = protocol.render_composition_payload('A theme for this', model:, with: [image], format: 'wav')

      expect(payload[:input].map { |part| part[:type] }).to eq(%w[image text])
      expect(payload[:response_format]).to eq(type: 'audio', mime_type: 'audio/wav')
    end
  end

  describe '#parse_composition_response' do
    it 'reads the audio step and joins the text steps' do
      composition = protocol.parse_composition_response(Struct.new(:body).new(completed), model:)

      expect(composition).to have_attributes(data: 'ID3 audio', model:, format: 'mp3',
                                             text: "<instrumental>\nCaption: A bright ukulele jingle.\nBPM: 128.0")
    end

    it 'names the requested model when the interaction does not' do
      body = completed.except('model')

      expect(protocol.parse_composition_response(Struct.new(:body).new(body), model:).model).to eq(model)
    end

    it 'leaves the text empty when the interaction holds only audio' do
      body = completed.merge('steps' => completed['steps'].last(1))

      expect(protocol.parse_composition_response(Struct.new(:body).new(body), model:).text).to be_nil
    end

    it 'keeps the reported usage when the interaction returned no audio' do
      tracker = instance_double(RubyLLM::Accounting::Usage::Tracker, observe_tokens: nil)
      protocol.instance_variable_set(:@usage_tracker, tracker)
      body = completed.merge('steps' => completed['steps'].first(1), 'usage' => { 'total_input_tokens' => 10 })

      expect { protocol.parse_composition_response(Struct.new(:body).new(body), model:) }
        .to raise_error(RubyLLM::Error, /no audio/)
      expect(tracker).to have_received(:observe_tokens).with(have_attributes(input: 10))
    end

    it 'raises when the interaction returned no audio' do
      body = completed.merge('steps' => [])

      expect { protocol.parse_composition_response(Struct.new(:body).new(body), model:) }
        .to raise_error(RubyLLM::Error, /Gemini returned no audio/)
    end
  end

  describe '#compose' do
    it 'asks for the API revision that returns the audio' do
      request = stub_request(:post, 'https://generativelanguage.googleapis.com/v1beta/interactions')
                .with(headers: { 'Api-Revision' => '2026-05-20' })
                .to_return(status: 200, headers: { 'Content-Type' => 'application/json' }, body: completed.to_json)

      composition = protocol.compose('A lo-fi beat', model:)

      expect(request).to have_been_made
      expect(composition.to_blob).to eq('ID3 audio')
    end

    it 'names the model that provider options sent in its usage' do
      sent = 'lyria-3-pro-preview'
      instrumenter = CaptureInstrumenter.new
      provider.config.instrumenter = instrumenter
      allow(RubyLLM::Accounting::Usage).to receive(:ledger).and_return(nil)
      stub_request(:post, 'https://generativelanguage.googleapis.com/v1beta/interactions')
        .with(body: hash_including('model' => sent))
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                   body: completed.except('model').to_json)

      composition = protocol.compose('A lo-fi beat', model:, provider_options: { model: sent })

      usage = instrumenter.events.find { |name, _| name == 'usage.ruby_llm' }.last
      expect(usage).to include(model: sent, status: :succeeded)
      expect(composition.model).to eq(sent)
    end
  end

  describe 'composing on Vertex AI' do
    include_context 'with configured RubyLLM'

    it 'refuses a duration, which Lyria takes from the prompt' do
      expect do
        RubyLLM.compose('A lo-fi beat', model:, provider: :vertexai, assume_model_exists: true, duration: 30)
      end.to raise_error(ArgumentError, /does not accept duration/)
    end
  end
end
