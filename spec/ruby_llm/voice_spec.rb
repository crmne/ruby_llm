# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Voice do
  let(:sample) { File.expand_path('../fixtures/ruby.wav', __dir__) }
  let(:consent) { File.expand_path('../fixtures/ruby.mp3', __dir__) }

  def context_for(slug)
    RubyLLM.context { |config| config.public_send(:"#{slug}_api_key=", 'test') }
  end

  def field_names(body)
    body.scan(/name="([^"]+)"/).flatten - %w[ruby.wav ruby.mp3]
  end

  describe 'with ElevenLabs' do
    let(:context) { context_for(:elevenlabs) }

    it 'clones a voice from a sample with instant voice cloning' do
      request = stub_request(:post, 'https://api.elevenlabs.io/v1/voices/add')
                .with { |req| field_names(req.body) == %w[name files] && req.body.include?('Narrator') }
                .to_return_json(body: { voice_id: 'c38kUX8pkfYO2kHyqfFy', requires_verification: false })

      voice = described_class.create(name: 'Narrator', sample:, provider: :elevenlabs, context:)

      expect(request).to have_been_requested
      expect(voice).to have_attributes(id: 'c38kUX8pkfYO2kHyqfFy', name: 'Narrator', provider: 'elevenlabs')
      expect(voice.metadata).to include('requires_verification' => false)
    end

    it 'sends provider options as form fields' do
      request = stub_request(:post, 'https://api.elevenlabs.io/v1/voices/add')
                .with { |req| field_names(req.body) == %w[name remove_background_noise files] }
                .to_return_json(body: { voice_id: 'c38kUX8pkfYO2kHyqfFy', requires_verification: false })

      described_class.create(name: 'Narrator', sample:, provider: :elevenlabs, context:,
                             provider_options: { remove_background_noise: true })

      expect(request).to have_been_requested
    end

    it 'returns the name the voice was created with when an option overrides it' do
      stub_request(:post, 'https://api.elevenlabs.io/v1/voices/add')
        .with { |req| req.body.include?('Other') && !req.body.include?('Narrator') }
        .to_return_json(body: { voice_id: 'c38kUX8pkfYO2kHyqfFy', requires_verification: false })

      voice = described_class.create(name: 'Narrator', sample:, provider: :elevenlabs, context:,
                                     provider_options: { name: 'Other' })

      expect(voice.name).to eq('Other')
    end

    it 'rejects a consent recording it cannot carry' do
      expect do
        described_class.create(name: 'Narrator', sample:, consent:, provider: :elevenlabs, context:)
      end.to raise_error(ArgumentError, /does not accept consent/)
    end

    it 'finds a voice' do
      stub_request(:get, 'https://api.elevenlabs.io/v1/voices/21m00Tcm4TlvDq8ikWAM')
        .to_return_json(body: { voice_id: '21m00Tcm4TlvDq8ikWAM', name: 'Rachel', category: 'cloned',
                                created_at_unix: 1_765_000_000 })

      voice = described_class.find('21m00Tcm4TlvDq8ikWAM', provider: :elevenlabs, context:)

      expect(voice).to have_attributes(id: '21m00Tcm4TlvDq8ikWAM', name: 'Rachel',
                                       created_at: Time.at(1_765_000_000))
    end

    it "lists the account's own voices across pages" do
      stub_request(:get, 'https://api.elevenlabs.io/v2/voices?voice_type=personal&page_size=100')
        .to_return_json(body: { voices: [{ voice_id: 'a', name: 'One' }], has_more: true, total_count: 2,
                                next_page_token: 'next' })
      stub_request(:get, 'https://api.elevenlabs.io/v2/voices?voice_type=personal&page_size=100&next_page_token=next')
        .to_return_json(body: { voices: [{ voice_id: 'b', name: 'Two' }], has_more: false, total_count: 2,
                                next_page_token: nil })

      expect(described_class.all(provider: :elevenlabs, context:).map(&:id)).to eq(%w[a b])
    end

    it 'deletes a voice it created' do
      stub_request(:post, 'https://api.elevenlabs.io/v1/voices/add')
        .to_return_json(body: { voice_id: 'c38kUX8pkfYO2kHyqfFy', requires_verification: false })
      request = stub_request(:delete, 'https://api.elevenlabs.io/v1/voices/c38kUX8pkfYO2kHyqfFy')
                .to_return_json(body: { status: 'ok' })

      voice = described_class.create(name: 'Narrator', sample:, provider: :elevenlabs, context:)

      expect(voice.delete).to be(voice)
      expect(request).to have_been_requested
    end
  end

  describe 'with Mistral' do
    let(:context) { context_for(:mistral) }
    let(:voice_body) do
      { id: 'b6e6e6a1', name: 'Narrator', type: 'custom', user_id: 'user_1',
        created_at: '2026-12-18T10:00:00Z' }
    end

    it 'creates a voice from a base64 sample and its language' do
      request = stub_request(:post, 'https://api.mistral.ai/v1/audio/voices')
                .with(body: { name: 'Narrator', sample_audio: Base64.strict_encode64(File.binread(sample)),
                              sample_filename: 'ruby.wav', languages: ['en'] })
                .to_return_json(body: voice_body)

      voice = described_class.create(name: 'Narrator', sample:, language: 'en', provider: :mistral, context:)

      expect(request).to have_been_requested
      expect(voice).to have_attributes(id: 'b6e6e6a1', name: 'Narrator', created_at: Time.utc(2026, 12, 18, 10))
    end

    it 'leaves the languages out when none is given' do
      request = stub_request(:post, 'https://api.mistral.ai/v1/audio/voices')
                .with { |req| !JSON.parse(req.body).key?('languages') }
                .to_return_json(body: voice_body)

      described_class.create(name: 'Narrator', sample:, provider: :mistral, context:)

      expect(request).to have_been_requested
    end

    it 'finds a voice' do
      stub_request(:get, 'https://api.mistral.ai/v1/audio/voices/b6e6e6a1').to_return_json(body: voice_body)

      expect(described_class.find('b6e6e6a1', provider: :mistral, context:).name).to eq('Narrator')
    end

    it 'lists custom voices through the cursor-paginated endpoint' do
      stub_request(:get, 'https://api.mistral.ai/v2/audio/voices?type=custom&page_size=100')
        .to_return_json(body: { data: [voice_body], next_page_token: 'abc' })
      stub_request(:get, 'https://api.mistral.ai/v2/audio/voices?type=custom&page_size=100&page_token=abc')
        .to_return_json(body: { data: [voice_body.merge(id: 'c7f7')], next_page_token: nil })

      expect(described_class.all(provider: :mistral, context:).map(&:id)).to eq(%w[b6e6e6a1 c7f7])
    end

    it 'deletes a voice by id' do
      request = stub_request(:delete, 'https://api.mistral.ai/v1/audio/voices/b6e6e6a1')
                .to_return_json(body: voice_body)

      expect(described_class.delete('b6e6e6a1', provider: :mistral, context:)).to be_nil
      expect(request).to have_been_requested
    end
  end

  describe 'with xAI' do
    let(:context) { context_for(:xai) }
    let(:voice_body) do
      { voice_id: 'nlbqfwie', name: 'Narrator', language: 'en', created_at: '2026-04-26T18:56:34.872993+00:00' }
    end

    it 'clones a voice from a reference clip with its fields before the file' do
      request = stub_request(:post, 'https://api.x.ai/v1/custom-voices')
                .with { |req| field_names(req.body) == %w[name language file] }
                .to_return_json(body: voice_body, status: 201)

      voice = described_class.create(name: 'Narrator', sample:, language: 'en', provider: :xai, context:)

      expect(request).to have_been_requested
      expect(voice).to have_attributes(id: 'nlbqfwie', name: 'Narrator')
      expect(voice.created_at).to be_within(1).of(Time.utc(2026, 4, 26, 18, 56, 34))
    end

    it 'lists custom voices across pages' do
      stub_request(:get, 'https://api.x.ai/v1/custom-voices?limit=1000')
        .to_return_json(body: { voices: [voice_body], pagination_token: 'p2' })
      stub_request(:get, 'https://api.x.ai/v1/custom-voices?limit=1000&pagination_token=p2')
        .to_return_json(body: { voices: [voice_body.merge(voice_id: 'q8rstuvw')], pagination_token: nil })

      expect(described_class.all(provider: :xai, context:).map(&:id)).to eq(%w[nlbqfwie q8rstuvw])
    end

    it 'finds and deletes a voice' do
      stub_request(:get, 'https://api.x.ai/v1/custom-voices/nlbqfwie').to_return_json(body: voice_body)
      request = stub_request(:delete, 'https://api.x.ai/v1/custom-voices/nlbqfwie')
                .to_return_json(body: { deleted: true })

      described_class.find('nlbqfwie', provider: :xai, context:).delete

      expect(request).to have_been_requested
    end
  end

  describe 'with Gemini' do
    let(:context) { context_for(:gemini) }

    it 'stores a replicated voice from the sample and the consent recording' do
      request = stub_request(:post, 'https://generativelanguage.googleapis.com/v1beta/voices')
                .with(body: {
                        store: true,
                        voice: {
                          type: 'replicated',
                          display_name: 'Narrator',
                          model: 'gemini-3.8-flash-tts',
                          replicated: {
                            source_audio: { mime_type: 'audio/wav',
                                            data: Base64.strict_encode64(File.binread(sample)) },
                            consent_audio: { mime_type: 'audio/mpeg',
                                             data: Base64.strict_encode64(File.binread(consent)) }
                          }
                        }
                      })
                .to_return_json(body: { id: 'voice_abc123def456', type: 'replicated', display_name: 'Narrator',
                                        model: 'gemini-3.8-flash-tts', expire_time: '2027-12-18T10:00:00Z' })

      voice = described_class.create(name: 'Narrator', sample:, consent:, provider: :gemini, context:,
                                     provider_options: { voice: { model: 'gemini-3.8-flash-tts' } })

      expect(request).to have_been_requested
      expect(voice).to have_attributes(id: 'voice_abc123def456', name: 'Narrator',
                                       expires_at: Time.utc(2027, 12, 18, 10))
    end

    it 'leaves a missing consent recording for Gemini to reject' do
      request = stub_request(:post, 'https://generativelanguage.googleapis.com/v1beta/voices')
                .with { |req| !JSON.parse(req.body).dig('voice', 'replicated').key?('consent_audio') }
                .to_return_json(body: { id: 'voice_abc123def456', type: 'replicated' })

      voice = described_class.create(name: 'Narrator', sample:, provider: :gemini, context:)

      expect(request).to have_been_requested
      expect(voice.name).to eq('Narrator')
    end

    it 'rejects a language it cannot carry' do
      expect do
        described_class.create(name: 'Narrator', sample:, consent:, language: 'en', provider: :gemini, context:)
      end.to raise_error(ArgumentError, /does not accept language/)
    end

    it 'lists only stored custom voices' do
      stub_request(:get, 'https://generativelanguage.googleapis.com/v1beta/voices?type=replicated&type=prompted&page_size=1000')
        .to_return_json(body: { voices: [{ id: 'voice_a', type: 'replicated' }], next_page_token: 'n' })
      stub_request(:get, 'https://generativelanguage.googleapis.com/v1beta/voices?type=replicated&type=prompted&page_size=1000&page_token=n')
        .to_return_json(body: { voices: [{ id: 'voice_b', type: 'prompted' }], next_page_token: '' })

      expect(described_class.all(provider: :gemini, context:).map(&:id)).to eq(%w[voice_a voice_b])
    end

    it 'finds and deletes a voice' do
      stub_request(:get, 'https://generativelanguage.googleapis.com/v1beta/voices/voice_a')
        .to_return_json(body: { id: 'voice_a', type: 'replicated', display_name: 'Narrator' })
      request = stub_request(:delete, 'https://generativelanguage.googleapis.com/v1beta/voices/voice_a')
                .to_return_json(body: {})

      described_class.find('voice_a', provider: :gemini, context:).delete

      expect(request).to have_been_requested
    end
  end

  describe 'with OpenAI' do
    let(:context) { context_for(:openai) }

    it 'records the consent first, then creates the voice with its id' do
      consent_request = stub_request(:post, 'https://api.openai.com/v1/audio/voice_consents')
                        .with { |req| field_names(req.body) == %w[name language recording] }
                        .to_return_json(body: { id: 'cons_1234', object: 'audio.voice_consent', name: 'Narrator',
                                                language: 'en-US', created_at: 0 })
      voice_request = stub_request(:post, 'https://api.openai.com/v1/audio/voices')
                      .with do |req|
                        field_names(req.body) == %w[name consent audio_sample] && req.body.include?('cons_1234')
                      end
                      .to_return_json(body: { id: 'voice_1234', object: 'audio.voice', name: 'Narrator',
                                              type: 'audio_sample', created_at: 1_765_000_000 })

      voice = described_class.create(name: 'Narrator', sample:, consent:, language: 'en-US', provider: :openai,
                                     context:)

      expect([consent_request, voice_request]).to all(have_been_requested)
      expect(voice).to have_attributes(id: 'voice_1234', name: 'Narrator', created_at: Time.at(1_765_000_000))
    end

    it 'reuses an existing consent passed in its own vocabulary' do
      request = stub_request(:post, 'https://api.openai.com/v1/audio/voices')
                .with { |req| field_names(req.body) == %w[name consent audio_sample] }
                .to_return_json(body: { id: 'voice_1234', object: 'audio.voice', name: 'Narrator' })

      described_class.create(name: 'Narrator', sample:, provider: :openai, context:,
                             provider_options: { consent: 'cons_1234' })

      expect(request).to have_been_requested
    end

    it 'refuses a consent recording and a consent id together before recording anything' do
      consent_request = stub_request(:post, 'https://api.openai.com/v1/audio/voice_consents')

      expect do
        described_class.create(name: 'Narrator', sample:, consent:, language: 'en', provider: :openai, context:,
                               provider_options: { consent: 'cons_1234' })
      end.to raise_error(ArgumentError, /not both/)
      expect(consent_request).not_to have_been_requested
    end

    it 'reads the sample before recording the consent' do
      consent_request = stub_request(:post, 'https://api.openai.com/v1/audio/voice_consents')

      expect do
        described_class.create(name: 'Narrator', sample: File.join(__dir__, 'missing.wav'), consent:,
                               language: 'en', provider: :openai, context:)
      end.to raise_error(SystemCallError)
      expect(consent_request).not_to have_been_requested
    end

    it 'names the recorded consent when the voice cannot be created' do
      stub_request(:post, 'https://api.openai.com/v1/audio/voice_consents')
        .to_return_json(body: { id: 'cons_1234', object: 'audio.voice_consent' })
      stub_request(:post, 'https://api.openai.com/v1/audio/voices')
        .to_return_json(status: 400, body: { error: { message: 'The sample does not match the consent' } })

      expect do
        described_class.create(name: 'Narrator', sample:, consent:, language: 'en', provider: :openai, context:)
      end.to raise_error(RubyLLM::BadRequestError, /does not match the consent.*consent: "cons_1234"/)
    end

    it 'deletes a voice by id' do
      request = stub_request(:delete, 'https://api.openai.com/v1/audio/voices/voice_1234')
                .to_return_json(body: { id: 'voice_1234', object: 'audio.voice.deleted', deleted: true })

      described_class.delete('voice_1234', provider: :openai, context:)

      expect(request).to have_been_requested
    end

    it 'raises for the lookups OpenAI does not offer' do
      expect { described_class.find('voice_1234', provider: :openai, context:) }
        .to raise_error(RubyLLM::Error, /doesn't support finding voices/)
      expect { described_class.all(provider: :openai, context:) }
        .to raise_error(RubyLLM::Error, /doesn't support listing voices/)
    end
  end

  it 'raises for a provider without custom voices' do
    expect { described_class.all(provider: :anthropic, context: context_for(:anthropic)) }
      .to raise_error(RubyLLM::Error, "anthropic doesn't support custom voices")
  end

  it 'uses the provider of the default speech model when none is given' do
    context = RubyLLM.context do |config|
      config.mistral_api_key = 'test'
      config.default_speech_model = 'voxtral-mini-tts-latest'
    end
    request = stub_request(:get, 'https://api.mistral.ai/v1/audio/voices/b6e6e6a1')
              .to_return_json(body: { id: 'b6e6e6a1', name: 'Narrator' })

    described_class.find('b6e6e6a1', context:)

    expect(request).to have_been_requested
  end

  it 'shows its id, provider, and name when inspected' do
    voice = described_class.new(id: 'voice_1', provider: 'gemini', name: 'Narrator')

    expect(voice.inspect).to include('voice_1', 'gemini', 'Narrator')
    expect(voice.to_s).to eq('voice_1')
  end

  it 'rejects options only when creating a voice' do
    %i[gemini elevenlabs mistral xai].each do |slug|
      provider = RubyLLM::Provider.resolve!(slug).new(context_for(slug).config)

      expect(provider.protocols.fetch(:voices).new(provider).rejected_options(:upload)).to eq([])
    end
  end

  describe 'when the provider fails' do
    let(:context) do
      RubyLLM.context do |config|
        config.openai_api_key = 'test'
        config.mistral_api_key = 'test'
        config.max_retries = 2
        config.retry_interval = 0
      end
    end

    it 'never retries creating a voice, so a retry cannot create it twice' do
      request = stub_request(:post, 'https://api.mistral.ai/v1/audio/voices').to_return(status: 503)

      expect { described_class.create(name: 'Narrator', sample:, provider: :mistral, context:) }
        .to raise_error(RubyLLM::Error)
      expect(request).to have_been_requested.once
    end

    it 'never retries recording an OpenAI consent' do
      request = stub_request(:post, 'https://api.openai.com/v1/audio/voice_consents').to_return(status: 503)

      expect do
        described_class.create(name: 'Narrator', sample:, consent:, language: 'en', provider: :openai, context:)
      end.to raise_error(RubyLLM::Error)
      expect(request).to have_been_requested.once
    end
  end
end
