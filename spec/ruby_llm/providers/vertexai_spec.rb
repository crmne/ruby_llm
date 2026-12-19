# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::VertexAI do
  subject(:provider) { described_class.new(config) }

  let(:config) do
    instance_double(
      RubyLLM::Configuration,
      logger: nil,
      request_timeout: 300,
      connect_timeout: nil,
      max_retries: 3,
      retry_interval: 0.1,
      retry_max_interval: 30,
      retry_interval_randomness: 0.5,
      retry_backoff_factor: 2,
      http_proxy: nil,
      ssl: nil,
      log_regexp_timeout: 1.0,
      log_bodies: nil,
      faraday_adapter: :net_http,
      vertexai_location: location,
      vertexai_project_id: 'test-project',
      vertexai_api_base: vertexai_api_base,
      vertexai_protocol: nil
    )
  end

  let(:vertexai_api_base) { nil }

  describe 'request signing' do
    let(:config) do
      RubyLLM::Configuration.new.tap do |c|
        c.vertexai_project_id = 'test-project'
        c.vertexai_location = 'global'
        c.max_retries = 1
        c.retry_interval = 0
        c.retry_interval_randomness = 0
      end
    end
    let(:token) { +'first' }
    let(:vertexai) { described_class.new(config) }

    before do
      allow(vertexai).to receive(:headers) { { 'Authorization' => "Bearer #{token}" } }
    end

    def authorizations_across_a_retry(url, method: :post)
      sent = []
      stub_request(method, url).to_return do |request|
        sent << request.headers['Authorization']
        token.replace('refreshed')
        body = sent.one? ? '{"error":{"message":"unavailable"}}' : '{}'
        { status: sent.one? ? 503 : 200, body:, headers: { 'Content-Type' => 'application/json' } }
      end
      yield
      sent
    end

    it 'signs a retried request with the token current when the retry is sent' do
      sent = authorizations_across_a_retry('https://aiplatform.googleapis.com/v1beta1/models') do
        vertexai.connection.post('models', {})
      end

      expect(sent).to eq(['Bearer first', 'Bearer refreshed'])
    end

    it 'signs a retried ranking request with the token current when the retry is sent' do
      sent = authorizations_across_a_retry('https://discoveryengine.googleapis.com/v1/rank') do
        vertexai.ranking_connection.post('rank', {})
      end

      expect(sent).to eq(['Bearer first', 'Bearer refreshed'])
    end

    it 'signs a retried catalog request in another location with the token current when the retry is sent' do
      catalog = RubyLLM::Providers::VertexAI::Gemini.new(vertexai)
      url = 'https://us-central1-aiplatform.googleapis.com/v1beta1/publishers/google/models'
      sent = authorizations_across_a_retry(url, method: :get) do
        catalog.send(:connection_for, 'us-central1').get('publishers/google/models')
      end

      expect(sent).to eq(['Bearer first', 'Bearer refreshed'])
    end
  end

  describe '#api_base' do
    %w[eu us].each do |multi_region|
      context "with the #{multi_region} multi-region location" do
        let(:location) { multi_region }

        it 'uses its multi-region endpoint' do
          expect(provider.api_base).to eq("https://aiplatform.#{multi_region}.rep.googleapis.com/v1beta1")
        end
      end
    end

    context 'when location is global' do
      let(:location) { 'global' }

      it 'uses the correct api_base without location prefix' do
        expect(provider.api_base).to eq('https://aiplatform.googleapis.com/v1beta1')
      end
    end

    context 'when location is not global' do
      let(:location) { 'us-central1' }

      it 'uses the correct api_base with location prefix' do
        expect(provider.api_base).to eq('https://us-central1-aiplatform.googleapis.com/v1beta1')
      end
    end

    context 'when vertexai_api_base is set' do
      let(:location) { 'us-central1' }
      let(:vertexai_api_base) { 'https://vertex-proxy.example.com/v1beta1' }

      it 'uses the custom API URL' do
        expect(provider.api_base).to eq('https://vertex-proxy.example.com/v1beta1')
      end
    end
  end

  describe '#render_payload' do
    let(:location) { 'us-central1' }

    it 'formats tool responses with a Vertex AI content role' do
      model = instance_double(RubyLLM::Model, id: 'gemini-3.1-flash-lite-preview')
      messages = [
        RubyLLM::Message.new(role: :user, content: 'What is the weather?'),
        RubyLLM::Message.new(
          role: :assistant,
          content: '',
          tool_calls: {
            'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'weather', arguments: {})
          }
        ),
        RubyLLM::Message.new(role: :tool, content: 'Sunny', tool_call_id: 'call_1')
      ]

      protocol = RubyLLM::Providers::VertexAI::Gemini.new(provider, model)
      payload = protocol.send(:render_payload, messages, tools: {}, temperature: nil, model:)

      expect(payload.dig(:contents, 2, :role)).to eq('user')
      expect(payload.dig(:contents, 2, :parts, 0, :functionResponse, :name)).to eq('weather')
    end
  end

  describe '#protocol_for' do
    let(:location) { 'us-central1' }

    it 'routes claude models to the Anthropic protocol' do
      model = instance_double(RubyLLM::Model, id: 'claude-haiku-4-5')

      expect(provider.protocol_for(model)).to eq(provider.protocols[:anthropic])
    end

    it 'routes mistral models to the Mistral protocol' do
      %w[mistral-small-2503 ministral-3 codestral-2].each do |id|
        model = instance_double(RubyLLM::Model, id: id)

        expect(provider.protocol_for(model)).to eq(RubyLLM::Providers::VertexAI::Mistral)
      end
    end

    it 'routes Muse models to the Meta Responses protocol' do
      %w[muse-ember-1.1 muse-spark-1.3].each do |id|
        model = instance_double(RubyLLM::Model, id: id)

        expect(provider.protocol_for(model)).to eq(RubyLLM::Providers::VertexAI::Meta)
      end
    end

    it 'routes publisher-prefixed MaaS models to the Chat Completions protocol' do
      %w[meta/llama-3.3-70b-instruct-maas google/gemma-4-26b-a4b-it-maas].each do |id|
        model = instance_double(RubyLLM::Model, id: id)

        expect(provider.protocol_for(model)).to eq(provider.protocols[:chat_completions])
      end
    end

    it 'routes google models to the Gemini protocol' do
      model = instance_double(RubyLLM::Model, id: 'gemini-2.5-flash')

      expect(provider.protocol_for(model)).to eq(provider.protocols[:gemini])
    end
  end

  describe '#find_batch' do
    let(:location) { 'us-central1' }
    let(:connection) { instance_double(RubyLLM::Transport::Connection) }

    before do
      provider.instance_variable_set(:@connection, connection)
    end

    it 'recovers the Anthropic batch parser from the stored model path' do
      allow(connection).to receive(:get).and_return(
        instance_double(Faraday::Response, body: {
                          'name' => 'projects/test/locations/us-central1/batchPredictionJobs/123',
                          'state' => 'JOB_STATE_SUCCEEDED',
                          'model' => 'projects/test/locations/us-central1/publishers/anthropic/models/claude-haiku-4-5'
                        })
      )

      batch = provider.find_batch('123')

      expect(batch[:batch_protocol]).to be < RubyLLM::Providers::VertexAI::Anthropic
    end
  end

  describe '#list_models' do
    let(:location) { 'us-central1' }
    let(:connection) { instance_double(RubyLLM::Transport::Connection) }

    before do
      allow(RubyLLM::Transport::Connection).to receive(:new).and_return(connection)
      allow(connection).to receive(:get).and_return(catalog([]))
    end

    def catalog(models)
      instance_double(Faraday::Response, body: { 'publisherModels' => models })
    end

    def entry(publisher, name, actions: [], launch_stage: 'GA')
      {
        'name' => "publishers/#{publisher}/models/#{name}",
        'versionId' => '001',
        'launchStage' => launch_stage,
        'supportedActions' => actions.to_h { |action| [action, {}] }
      }
    end

    it 'lists directly served models by bare name and MaaS models by publisher-prefixed name' do
      allow(connection).to receive(:get).with('publishers/google/models').and_return(
        catalog([entry('google', 'gemini-3.5-flash'), entry('google', 'gemma-4-26b-a4b-it-maas'),
                 entry('google', 'text-embedding-005'), entry('google', 'veo-3.1-generate-001')])
      )
      allow(connection).to receive(:get).with('publishers/anthropic/models').and_return(
        catalog([entry('anthropic', 'claude-haiku-4-5')])
      )
      allow(connection).to receive(:get).with('publishers/mistralai/models').and_return(
        catalog([entry('mistralai', 'mistral-medium-3')])
      )
      allow(connection).to receive(:get).with('publishers/meta/models').and_return(
        catalog([entry('meta', 'llama-3.3-70b-instruct-maas')])
      )

      ids = provider.list_models.map(&:id)

      expect(ids).to include('gemini-3.5-flash', 'text-embedding-005', 'claude-haiku-4-5', 'mistral-medium-3',
                             'google/gemma-4-26b-a4b-it-maas', 'meta/llama-3.3-70b-instruct-maas')
      expect(ids).not_to include('veo-3.1-generate-001', 'llama-3.3-70b-instruct-maas')
    end

    it 'excludes deploy-it-yourself models, however they are named' do
      allow(connection).to receive(:get).with('publishers/google/models').and_return(
        catalog([entry('google', 'embeddinggemma', actions: %w[deploy multiDeployVertex])])
      )
      allow(connection).to receive(:get).with('publishers/mistralai/models').and_return(
        catalog([entry('mistralai', 'mistral-medium-3'),
                 entry('mistralai', 'mistral-large-3', actions: %w[deploy multiDeployVertex]),
                 entry('mistralai', 'codestral-2501-self-deploy', actions: %w[deploy multiDeployVertex])])
      )

      ids = provider.list_models.map(&:id)

      expect(ids).to include('mistral-medium-3')
      expect(ids).not_to include('embeddinggemma', 'mistral-large-3', 'codestral-2501-self-deploy')
    end

    it 'lists only the chat, embedding, and music slice of Google’s mixed catalog' do
      allow(connection).to receive(:get).with('publishers/google/models').and_return(
        catalog([entry('google', 'gemini-3.5-flash'), entry('google', 'multimodalembedding'),
                 entry('google', 'imagen-4.0-generate-001'), entry('google', 'chirp-2'),
                 entry('google', 'face-detector'), entry('google', 'lyria-002')])
      )

      ids = provider.list_models.map(&:id)

      expect(ids).to include('gemini-3.5-flash', 'multimodalembedding', 'lyria-002')
      expect(ids).not_to include('imagen-4.0-generate-001', 'chirp-2', 'face-detector')
    end

    it 'lists Lyria as a music model' do
      allow(connection).to receive(:get).with('publishers/google/models').and_return(
        catalog([entry('google', 'lyria-3-clip-preview')])
      )

      lyria = provider.list_models.find { |model| model.id == 'lyria-3-clip-preview' }

      expect(lyria).to have_attributes(family: 'lyria', type: :audio, capabilities: [])
      expect(lyria.modalities).to have_attributes(input: %w[text image], output: %w[text audio])
    end

    it 'lists Lyria 2 as reading text and writing audio' do
      allow(connection).to receive(:get).with('publishers/google/models').and_return(
        catalog([entry('google', 'lyria-002')])
      )

      lyria = provider.list_models.find { |model| model.id == 'lyria-002' }

      expect(lyria.modalities).to have_attributes(input: %w[text], output: %w[audio])
    end

    it 'gives publisher models a family and chat capabilities' do
      allow(connection).to receive(:get).with('publishers/anthropic/models').and_return(
        catalog([entry('anthropic', 'claude-haiku-4-5')])
      )
      allow(connection).to receive(:get).with('publishers/deepseek-ai/models').and_return(
        catalog([entry('deepseek-ai', 'deepseek-v3.2-maas'), entry('deepseek-ai', 'deepseek-ocr-maas')])
      )

      models = provider.list_models

      claude = models.find { |m| m.id == 'claude-haiku-4-5' }
      expect(claude.family).to eq('claude-haiku')
      expect(claude.capabilities).to include('function_calling')

      ocr = models.find { |m| m.id == 'deepseek-ai/deepseek-ocr-maas' }
      expect(ocr.family).to eq('deepseek')
      expect(ocr.capabilities).not_to include('function_calling')
    end

    it 'skips DEPRECATED models' do
      allow(connection).to receive(:get).with('publishers/anthropic/models').and_return(
        catalog([entry('anthropic', 'claude-3-opus', launch_stage: 'DEPRECATED')])
      )

      expect(provider.list_models.map(&:id)).not_to include('claude-3-opus')
    end

    it 'fails the fetch when a publisher fails rather than shipping a partial catalog' do
      allow(connection).to receive(:get).with('publishers/google/models').and_raise(
        RubyLLM::UnauthorizedError.new('token expired')
      )
      allow(connection).to receive(:get).with('publishers/anthropic/models').and_return(
        catalog([entry('anthropic', 'claude-sonnet-4-6')])
      )

      expect { provider.list_models }.to raise_error(RubyLLM::Error, /google .*token expired/)
    end

    it 'appends a known model only when the catalog did not already return it' do
      allow(connection).to receive(:get).with('publishers/google/models').and_return(
        catalog([entry('google', 'gemini-2.5-pro')])
      )

      ids = provider.list_models.map(&:id)

      expect(ids.count('gemini-2.5-pro')).to eq(1)
      expect(ids).to include('gemini-pro') # region-dependent id the catalog omits
      expect(ids).to eq(ids.uniq)
    end
  end

  describe 'Anthropic protocol dialect' do
    let(:location) { 'us-east5' }
    let(:model) { instance_double(RubyLLM::Model, id: 'claude-haiku-4-5', max_output_tokens: 4096) }
    let(:protocol) { RubyLLM::Providers::VertexAI::Anthropic.new(provider, model) }

    it 'speaks to rawPredict under the anthropic publisher' do
      expect(protocol.send(:completion_url)).to eq(
        'projects/test-project/locations/us-east5/publishers/anthropic/models/claude-haiku-4-5:rawPredict'
      )
      expect(protocol.send(:stream_url)).to eq(
        'projects/test-project/locations/us-east5/publishers/anthropic/models/claude-haiku-4-5:streamRawPredict'
      )
    end

    it 'swaps the model key for anthropic_version' do
      messages = [RubyLLM::Message.new(role: :user, content: 'hi')]

      payload = protocol.send(:render_payload, messages, tools: {}, temperature: nil, model:)

      expect(payload[:model]).to be_nil
      expect(payload[:anthropic_version]).to eq('vertex-2023-10-16')
      expect(payload.dig(:messages, 0, :role)).to eq('user')
    end

    it 'sends remote images and documents as their bytes' do
      files = { 'https://example.com/ruby.png' => 'image/png', 'https://example.com/ruby.pdf' => 'application/pdf' }
      files.each { |url, type| stub_request(:get, url).to_return(body: 'bytes', headers: { 'Content-Type' => type }) }
      messages = [RubyLLM::Message.new(role: :user, content: 'hi', attachments: files.keys)]

      payload = protocol.send(:render_payload, messages, tools: {}, temperature: nil, model:)

      expect(payload.dig(:messages, 0, :content).filter_map { |block| block[:source] }).to eq(
        files.values.map { |media_type| { type: 'base64', media_type:, data: Base64.strict_encode64('bytes') } }
      )
    end

    it 'names the parameter Claude rejected' do
      body = { type: 'error', error: { type: 'invalid_request_error', message: 'temperature: Input should be <= 1' } }
      response = Faraday::Response.new(status: 400, body: body.to_json)

      expect(protocol.parse_unsupported_parameter(response)).to eq('temperature')
    end
  end

  describe '.cache_write_input_multiplier' do
    it 'prices one-hour Claude cache writes at twice the input price' do
      expect(described_class.cache_write_input_multiplier('claude-haiku-4-5', '1h')).to eq(2)
      expect(described_class.cache_write_input_multiplier('gemini-2.5-flash', '1h')).to be_nil
    end
  end

  describe 'Mistral protocol dialect' do
    let(:location) { 'us-central1' }
    let(:model) { instance_double(RubyLLM::Model, id: 'mistral-medium-3', max_output_tokens: 4096) }
    let(:protocol) { RubyLLM::Providers::VertexAI::Mistral.new(provider, model) }

    it 'reuses the Mistral dialect' do
      expect(described_class::Mistral.ancestors).to include(RubyLLM::Providers::Mistral::Chat)
    end

    it 'speaks to rawPredict under the mistralai publisher' do
      expect(protocol.send(:completion_url)).to eq(
        'projects/test-project/locations/us-central1/publishers/mistralai/models/mistral-medium-3:rawPredict'
      )
      expect(protocol.send(:stream_url)).to eq(
        'projects/test-project/locations/us-central1/publishers/mistralai/models/mistral-medium-3:streamRawPredict'
      )
    end

    it 'keeps the model key in the payload' do
      messages = [RubyLLM::Message.new(role: :user, content: 'hi')]

      payload = protocol.send(:render_payload, messages, tools: {}, temperature: nil, model:)

      expect(payload[:model]).to eq('mistral-medium-3')
      expect(payload.dig(:messages, 0, :role)).to eq('user')
    end
  end

  describe 'Chat Completions protocol dialect' do
    let(:location) { 'us-central1' }
    let(:model) { instance_double(RubyLLM::Model, id: 'meta/llama-3.3-70b-instruct-maas', max_output_tokens: 4096) }
    let(:protocol) { RubyLLM::Providers::VertexAI::ChatCompletions.new(provider, model) }

    it 'speaks to the OpenAI-compatible endpoint' do
      expect(protocol.send(:completion_url)).to eq(
        'projects/test-project/locations/us-central1/endpoints/openapi/chat/completions'
      )
      expect(protocol.send(:stream_url)).to eq(protocol.send(:completion_url))
    end

    it 'keeps the publisher-prefixed model in the payload' do
      messages = [RubyLLM::Message.new(role: :user, content: 'hi')]

      payload = protocol.send(:render_payload, messages, tools: {}, temperature: nil, model:)

      expect(payload[:model]).to eq('meta/llama-3.3-70b-instruct-maas')
    end
  end

  describe 'Meta Responses protocol dialect' do
    let(:location) { 'global' }
    let(:model) { instance_double(RubyLLM::Model, id: 'muse-ember-1.1', max_output_tokens: 4096) }
    let(:protocol) { RubyLLM::Providers::VertexAI::Meta.new(provider, model) }

    it 'reuses the Meta Responses dialect' do
      expect(described_class::Meta.ancestors).to include(RubyLLM::Providers::Meta::Responses)
    end

    it 'speaks to the Responses API under the meta publisher' do
      expect(protocol.send(:completion_url)).to eq(
        'projects/test-project/locations/global/publishers/meta/v1/responses'
      )
      expect(protocol.send(:stream_url)).to eq(protocol.send(:completion_url))
    end

    it 'sends the bare model name, since the publisher is in the path' do
      messages = [RubyLLM::Message.new(role: :user, content: 'hi')]

      payload = protocol.send(:render_payload, messages, tools: {}, temperature: nil, model:)

      expect(payload[:model]).to eq('muse-ember-1.1')
      expect(payload.dig(:input, 0, :role)).to eq('user')
    end

    it 'leaves out the operations Vertex AI does not serve for Muse' do
      messages = [RubyLLM::Message.new(role: :user, content: 'hi')]

      expect { protocol.count_tokens(messages, tools: {}) }.to raise_error(
        RubyLLM::Error, /doesn't support token counting/
      )
      expect { protocol.send(:transcription_url) }.to raise_error(NotImplementedError)
    end

    it 'sends large documents inline instead of uploading them to Cloud Storage' do
      allow(config).to receive(:auto_upload_large_files).and_return(true)

      expect(provider.files?).to be(true)
      expect(protocol.send(:auto_upload_large_files?)).to be(false)
    end
  end

  describe 'Application Default Credentials' do
    include_context 'with configured RubyLLM'

    let(:mock_credentials) do
      instance_double(Google::Auth::GCECredentials, apply: { 'Authorization' => 'Bearer test-token' })
    end

    before { require 'googleauth' }

    it 'passes scope as a positional Array argument to get_application_default' do
      # Google::Auth.get_application_default expects scope as a positional argument.
      # Passing `scope: [...]` becomes a Hash and raises on GCE:
      # TypeError: Expected Array or String, got Hash
      expected_scopes = [
        'https://www.googleapis.com/auth/cloud-platform',
        'https://www.googleapis.com/auth/generative-language.retriever'
      ]

      allow(Google::Auth).to receive(:get_application_default).and_return(mock_credentials)
      RubyLLM.config.vertexai_credentials = nil

      described_class::Credentials.for(RubyLLM.config)

      expect(Google::Auth).to have_received(:get_application_default).with(expected_scopes)
    end
  end

  describe '#protocol_for across publishers' do
    let(:location) { 'global' }

    def protocol_for(model_id)
      provider.protocol_for(instance_double(RubyLLM::Model, id: model_id))
    end

    it 'routes publisher-prefixed MaaS ids through the OpenAI-compatible endpoint' do
      expect(protocol_for('meta/llama-4-maverick-maas')).to eq(provider.protocols[:chat_completions])
    end

    it 'routes Claude through the Anthropic dialect' do
      expect(protocol_for('claude-haiku-4-5')).to eq(provider.protocols[:anthropic])
    end

    it 'routes Mistral through the Mistral dialect' do
      expect(protocol_for('mistral-small-2503')).to eq(described_class::Mistral)
    end

    it 'routes everything else through Gemini' do
      expect(protocol_for('gemini-2.5-flash')).to eq(provider.protocols[:gemini])
    end
  end

  describe 'batch protocol routing' do
    let(:location) { 'global' }

    it 'refuses a submission that mixes models' do
      requests = [{ model: 'gemini-2.5-flash' }, { model: 'claude-haiku-4-5' }]

      expect { provider.send(:batch_protocol_for, requests) }.to raise_error(
        RubyLLM::Error, 'vertexai batch requests must use one model per submission'
      )
    end

    it 'refuses a model with no batch support' do
      %w[mistral-small-2503 muse-ember-1.1].each do |model|
        expect { provider.send(:batch_protocol_for, [{ model: }]) }.to raise_error(
          RubyLLM::Error, /currently support Gemini, Anthropic, and MaaS chat models/
        )
      end
    end

    it 'picks the protocol from the submitted model' do
      expect(provider.send(:batch_protocol_for, [{ model: 'gemini-2.5-flash' }])).to be_truthy
      expect(provider.send(:batch_protocol_for, [{ model: 'claude-haiku-4-5' }])).to be_truthy
      expect(provider.send(:batch_protocol_for, [{ model: 'meta/llama-4-maverick-maas' }])).to be_truthy
    end

    it 'reads the protocol back out of a batch model path' do
      expect(
        provider.send(:batch_protocol_for_model_path, 'publishers/google/models/gemini-2.5-flash')
      ).to be_truthy
      expect(
        provider.send(:batch_protocol_for_model_path, 'projects/p/locations/l/publishers/anthropic/models/claude')
      ).to be_truthy
      expect(
        provider.send(:batch_protocol_for_model_path, 'publishers/meta/models/llama-4-maverick-maas')
      ).to be_truthy
      expect(provider.send(:batch_protocol_for_model_path, 'publishers/mistralai/models/mistral-small')).to be_nil
      expect(provider.send(:batch_protocol_for_model_path, nil)).to be_nil
    end
  end

  describe '#model_path' do
    let(:location) { 'global' }

    it 'builds the fully qualified publisher model path' do
      expect(provider.model_path('gemini-2.5-flash')).to eq(
        'projects/test-project/locations/global/publishers/google/models/gemini-2.5-flash'
      )
      expect(provider.model_path('claude-haiku-4-5', publisher: 'anthropic')).to eq(
        'projects/test-project/locations/global/publishers/anthropic/models/claude-haiku-4-5'
      )
    end
  end
end
