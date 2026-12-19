# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Speech do
  let(:sample) { File.expand_path('../fixtures/ruby.wav', __dir__) }
  let(:encoded_sample) { Base64.strict_encode64(File.binread(sample)) }

  def context_for(slug)
    RubyLLM.context { |config| config.public_send(:"#{slug}_api_key=", 'test') }
  end

  def json_body(request)
    JSON.parse(request.body)
  end

  it 'speaks in a Voice by its id' do
    voice = RubyLLM::Voice.new(id: 'c38kUX8pkfYO2kHyqfFy', provider: 'elevenlabs', name: 'Narrator')
    request = stub_request(:post, %r{\Ahttps://api\.elevenlabs\.io/v1/text-to-speech/c38kUX8pkfYO2kHyqfFy\?})
              .to_return(body: 'audio')

    speech = described_class.speak('Hello', voice:, model: 'eleven_multilingual_v2', provider: :elevenlabs,
                                            assume_model_exists: true, context: context_for(:elevenlabs))

    expect(request).to have_been_requested
    expect(speech.voice).to eq('c38kUX8pkfYO2kHyqfFy')
  end

  it 'sends an OpenAI custom voice id as a voice object' do
    request = stub_request(:post, 'https://api.openai.com/v1/audio/speech')
              .with { |req| json_body(req)['voice'] == { 'id' => 'voice_1234' } }
              .to_return(body: 'audio')

    described_class.speak('Hello', voice: 'voice_1234', model: 'gpt-4o-mini-tts', provider: :openai,
                                   context: context_for(:openai))

    expect(request).to have_been_requested
  end

  it 'sends an OpenAI custom voice as a voice object through Chat Completions too' do
    context = RubyLLM.context do |config|
      config.openai_api_key = 'test'
      config.openai_protocol = :chat_completions
    end
    request = stub_request(:post, 'https://api.openai.com/v1/audio/speech')
              .with { |req| json_body(req)['voice'] == { 'id' => 'voice_1234' } }
              .to_return(body: 'audio')

    described_class.speak('Hello', voice: 'voice_1234', model: 'gpt-4o-mini-tts', provider: :openai, context:)

    expect(request).to have_been_requested
  end

  it 'lets an OpenAI voice in provider options win over a custom voice id' do
    request = stub_request(:post, 'https://api.openai.com/v1/audio/speech')
              .with { |req| json_body(req)['voice'] == { 'id' => 'voice_override' } }
              .to_return(body: 'audio')

    speech = described_class.speak('Hello', voice: 'voice_1234', model: 'gpt-4o-mini-tts', provider: :openai,
                                            context: context_for(:openai),
                                            provider_options: { voice: { id: 'voice_override' } })

    expect(request).to have_been_requested
    expect(speech.voice).to eq('voice_override')
  end

  it 'reports an OpenAI voice given in provider options with string keys' do
    request = stub_request(:post, 'https://api.openai.com/v1/audio/speech')
              .with { |req| req.body.scan('"voice"').one? && json_body(req)['voice'] == 'nova' }
              .to_return(body: 'audio')

    speech = described_class.speak('Hello', model: 'gpt-4o-mini-tts', provider: :openai,
                                            context: context_for(:openai), provider_options: { 'voice' => 'nova' })

    expect(request).to have_been_requested
    expect(speech.voice).to eq('nova')
  end

  it 'keeps OpenAI built-in voices as names' do
    request = stub_request(:post, 'https://api.openai.com/v1/audio/speech')
              .with { |req| json_body(req)['voice'] == 'nova' }
              .to_return(body: 'audio')

    described_class.speak('Hello', voice: 'nova', model: 'gpt-4o-mini-tts', provider: :openai,
                                   context: context_for(:openai))

    expect(request).to have_been_requested
  end

  it 'sends a Mistral voice sample as reference audio' do
    request = stub_request(:post, 'https://api.mistral.ai/v1/audio/speech')
              .with { |req| json_body(req)['ref_audio'] == encoded_sample && !json_body(req).key?('voice_id') }
              .to_return_json(body: { audio_data: Base64.strict_encode64('audio') })

    speech = described_class.speak('Hello', voice_sample: sample, model: 'voxtral-mini-tts-latest',
                                            provider: :mistral, context: context_for(:mistral))

    expect(request).to have_been_requested
    expect(speech.data).to eq('audio')
  end

  it 'sends an OpenRouter voice sample as an input reference' do
    request = stub_request(:post, 'https://openrouter.ai/api/v1/audio/speech')
              .with do |req|
                json_body(req)['input_references'] == [
                  { 'type' => 'input_audio', 'input_audio' => { 'data' => "data:audio/wav;base64,#{encoded_sample}" } }
                ]
              end
              .to_return(body: 'audio')

    described_class.speak('Hello', voice_sample: sample, model: 'mistralai/voxtral-mini-tts-2603',
                                   provider: :openrouter, context: context_for(:openrouter))

    expect(request).to have_been_requested
  end

  it 'passes a voice sample URL to OpenRouter as a URL' do
    request = stub_request(:post, 'https://openrouter.ai/api/v1/audio/speech')
              .with do |req|
                json_body(req).dig('input_references', 0, 'input_audio') == { 'url' => 'https://example.com/me.wav' }
              end
              .to_return(body: 'audio')

    described_class.speak('Hello', voice_sample: 'https://example.com/me.wav',
                                   model: 'mistralai/voxtral-mini-tts-2603', provider: :openrouter,
                                   context: context_for(:openrouter))

    expect(request).to have_been_requested
  end

  it 'rejects a voice sample on providers that cannot carry one' do
    expect do
      described_class.speak('Hello', voice_sample: sample, model: 'gpt-4o-mini-tts', provider: :openai,
                                     context: context_for(:openai))
    end.to raise_error(ArgumentError, 'OpenAI speak does not accept voice_sample')
  end
end
