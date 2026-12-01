# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::Hetzner do
  subject(:provider) { described_class.new(config) }

  let(:config) do
    RubyLLM::Configuration.new.tap do |provider_config|
      provider_config.hetzner_api_key = 'test-key'
    end
  end
  let(:model_id) { model_for(:hetzner) }

  it 'speaks the Hetzner dialect of Chat Completions' do
    expect(described_class.protocols).to include(chat_completions: described_class::ChatCompletions)
    expect(described_class::ChatCompletions.superclass).to eq(RubyLLM::Protocols::ChatCompletions)
  end

  it 'declares provider configuration' do
    expect(described_class.configuration_options).to eq(%i[hetzner_api_key hetzner_api_base])
    expect(described_class.configuration_requirements).to eq(%i[hetzner_api_key])
  end

  it 'defaults to the Hetzner Inference endpoint and sends a bearer token' do
    expect(provider.api_base).to eq('https://inference.hetzner.com/v1')
    expect(provider.headers).to eq('Authorization' => 'Bearer test-key')
  end

  it 'talks to a configured endpoint instead of the default' do
    config.hetzner_api_base = 'https://hetzner-proxy.example.com/api/v1'

    expect(provider.api_base).to eq('https://hetzner-proxy.example.com/api/v1')
  end

  it 'is a remote provider that requires an API key' do
    expect(described_class).not_to be_local
    expect(RubyLLM::Provider.providers).to include(hetzner: described_class)
    expect(described_class).to be_remote
    expect(described_class.configured?(RubyLLM::Configuration.new)).to be(false)
    expect(described_class.configured?(config)).to be(true)
  end

  it 'allows model ids missing from the registry' do
    expect(described_class.assume_models_exist?).to be(true)
  end

  it 'reads the models.dev hetzner catalog' do
    expect(described_class.models_dev_provider_ids).to eq(%w[hetzner])
  end

  it 'reads string error bodies' do
    response = instance_double(Faraday::Response, body: '{"error":"unauthorized"}')

    expect(provider.parse_error(response)).to eq('unauthorized')
  end

  describe 'chat' do
    before do
      stub_request(:post, 'https://inference.hetzner.com/v1/chat/completions')
        .with(headers: { 'Authorization' => 'Bearer test-key' })
        .to_return(status: 200, body: {
          id: 'chatcmpl-1',
          object: 'chat.completion',
          model: model_id,
          choices: [{
            index: 0,
            message: { role: 'assistant', content: 'Hallo!' },
            finish_reason: 'stop'
          }],
          usage: { prompt_tokens: 12, completion_tokens: 3, total_tokens: 15 }
        }.to_json, headers: { 'Content-Type' => 'application/json' })
    end

    it 'sends instructions with the system role and parses the reply' do
      context = RubyLLM.context { |context_config| context_config.hetzner_api_key = 'test-key' }

      response = context.chat(model: model_id, provider: :hetzner)
                        .with_instructions('Answer in German.')
                        .ask('Hello')

      expect(response.content).to eq('Hallo!')
      expect(response.tokens.input).to eq(12)
      expect(response.tokens.output).to eq(3)
      expect(
        a_request(:post, 'https://inference.hetzner.com/v1/chat/completions').with do |request|
          body = JSON.parse(request.body)
          instructions = { 'role' => 'system', 'content' => 'Answer in German.' }
          body['model'] == model_id && body['messages'].first == instructions
        end
      ).to have_been_made.once
    end
  end

  describe 'tool calls' do
    let(:weather_tool) do
      stub_const('HetznerWeather', Class.new(RubyLLM::Tool) do
        description 'Weather for a city'

        def execute(city:) = "Sunny in #{city}"
      end)
    end

    def completion(message, finish_reason)
      { status: 200, headers: { 'Content-Type' => 'application/json' },
        body: { id: 'chatcmpl-1', object: 'chat.completion', model: model_id,
                choices: [{ index: 0, message: message, finish_reason: finish_reason }],
                usage: { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 } }.to_json }
    end

    it 'runs tool calls that arrive with a stop finish reason' do
      call = { id: 'chatcmpl-tool-1', type: 'function',
               function: { name: weather_tool.new.name, arguments: '{"city":"Berlin"}' } }
      stub_request(:post, 'https://inference.hetzner.com/v1/chat/completions')
        .to_return(completion({ role: 'assistant', content: '', tool_calls: [call] }, 'stop'),
                   completion({ role: 'assistant', content: 'It is sunny in Berlin.' }, 'stop'))
      context = RubyLLM.context { |context_config| context_config.hetzner_api_key = 'test-key' }

      response = context.chat(model: model_id, provider: :hetzner).with_tools(weather_tool).ask('Weather in Berlin?')

      expect(response.content).to eq('It is sunny in Berlin.')
      expect(a_request(:post, 'https://inference.hetzner.com/v1/chat/completions').with do |request|
        JSON.parse(request.body)['messages'].any? { |msg| msg['role'] == 'tool' && msg['content'] == 'Sunny in Berlin' }
      end).to have_been_made.once
    end
  end

  describe 'thinking controls' do
    it 'sends the effort as given and leaves the levels to the API' do
      chat = RubyLLM.context { |context_config| context_config.hetzner_api_key = 'test-key' }
                    .chat(model: model_id, provider: :hetzner)
                    .with_thinking(effort: :minimal)
      chat.add_message(role: :user, content: 'Hello')

      expect(chat.render[:reasoning_effort]).to eq('minimal')
    end

    context 'with the live API', :live do
      include_context 'with configured RubyLLM'

      {
        'Aleph-Alpha/Kolibri-1' => %i[minimal low medium high xhigh max],
        'zai-org/GLM-5.3' => %i[low high max],
        'zai-org/GLM-5.3-Flash' => %i[low high max]
      }.each do |model, efforts|
        it "takes every effort #{model} documents" do
          efforts.each do |effort|
            response = RubyLLM.chat(model: model, provider: :hetzner)
                              .with_thinking(effort: effort)
                              .with_max_output_tokens(24)
                              .ask('Say ok')

            expect(response.content.presence || response.thinking&.text).to be_present, "no reply at #{effort}"
            next if %i[minimal low].include?(effort)

            expect(response.tokens.thinking).to be_positive, "no thinking at #{effort}"
          end
        end
      end

      it 'answers without thinking when Kolibri 1 takes :none' do
        response = RubyLLM.chat(model: 'Aleph-Alpha/Kolibri-1', provider: :hetzner)
                          .with_thinking(effort: :none)
                          .with_max_output_tokens(8)
                          .ask('Say ok')

        expect(response.thinking).to be_nil
        expect(response.tokens.thinking).to eq(0)
      end
    end
  end

  describe 'prompt caching' do
    let(:chat) do
      RubyLLM.context { |context_config| context_config.hetzner_api_key = 'test-key' }
             .chat(model: model_id, provider: :hetzner)
    end

    it 'marks no cache boundary, because the API ignores one' do
      chat.add_message(role: :user, content: 'A long handbook').cache_until_here

      rendered = chat.render

      expect(rendered.to_json).not_to include('prompt_cache_breakpoint')
      expect(rendered[:messages].first[:content]).to eq('A long handbook')
    end

    it 'sends no cache key, because caching takes no request option' do
      chat.with_caching(key: 'tenant-1').add_message(role: :user, content: 'Hello')

      expect(chat.render).not_to include(:prompt_cache_key)
    end

    it 'refuses an explicit cache id, which names content the prompt relies on' do
      chat.with_caching(id: 'cached-content-1').add_message(role: :user, content: 'Hello')

      expect { chat.render }.to raise_error(ArgumentError, /:id/)
    end

    it 'reports cached prompt tokens as cache reads and created ones as input, as Hetzner bills them' do
      usage = { prompt_tokens: 6969, completion_tokens: 2, total_tokens: 6971,
                prompt_tokens_details: { cached_tokens: 1600, created_cache_tokens: 5360 } }
      stub_request(:post, 'https://inference.hetzner.com/v1/chat/completions')
        .to_return(status: 200, body: {
          id: 'chatcmpl-1', object: 'chat.completion', model: model_id, usage: usage,
          choices: [{ index: 0, message: { role: 'assistant', content: 'ok' }, finish_reason: 'stop' }]
        }.to_json, headers: { 'Content-Type' => 'application/json' })

      tokens = chat.ask('Hello').tokens

      expect([tokens.input, tokens.cache_read, tokens.cache_write]).to eq([5369, 1600, 0])
    end

    it 'reports no cache writes when the response carries no usage' do
      stub_request(:post, 'https://inference.hetzner.com/v1/chat/completions')
        .to_return(status: 200, body: {
          id: 'chatcmpl-1', object: 'chat.completion', model: model_id,
          choices: [{ index: 0, message: { role: 'assistant', content: 'ok' }, finish_reason: 'stop' }]
        }.to_json, headers: { 'Content-Type' => 'application/json' })

      expect(chat.ask('Hello').tokens.cache_write).to be_nil
    end

    context 'with the live API', :live do
      include_context 'with configured RubyLLM'

      it 'reads a long prompt from the cache the second time' do
        rules = Array.new(400) { |index| "Rule #{index}: always be kind to the number #{index * 7}." }.join(' ')
        responses = Array.new(2) do
          RubyLLM.chat(model: model_id, provider: :hetzner)
                 .with_instructions(rules)
                 .with_thinking(effort: :none)
                 .with_max_output_tokens(8)
                 .ask('Say ok')
        end

        expect(responses.map { |response| response.tokens.cache_write }).to eq([0, 0])
        expect(responses.last.tokens.cache_read).to be_positive
        expect(responses.map { |response| response.tokens.input + response.tokens.cache_read }.uniq.size).to eq(1)
      end
    end
  end

  describe 'errors' do
    let(:url) { 'https://inference.hetzner.com/v1/chat/completions' }
    let(:chat) do
      RubyLLM.context do |context_config|
        context_config.hetzner_api_key = 'test-key'
        context_config.max_retries = 1
        context_config.retry_interval = 0
      end.chat(model: model_id, provider: :hetzner)
    end

    def plain_text(status, body, headers = {})
      { status: status, body: body, headers: { 'Content-Type' => 'text/plain' }.merge(headers) }
    end

    it 'raises UnauthorizedError for the plain-text 401 a bad token or unknown model gets' do
      stub_request(:post, url).to_return(plain_text(401, 'inference error: Unauthorized - unauthorized'))

      expect { chat.ask('Hello') }.to raise_error(RubyLLM::UnauthorizedError, /unauthorized/)
    end

    it 'retries the rate limit, which lifts after Retry-After' do
      stub_request(:post, url)
        .to_return(plain_text(429, 'ResourceExhausted - rate limit exceeded', 'Retry-After' => '0'))

      expect { chat.ask('Hello') }.to raise_error(RubyLLM::RateLimitError, /rate limit exceeded/)
      expect(a_request(:post, url)).to have_been_made.twice
    end

    it 'raises PaymentRequiredError without retrying when the monthly cap is spent' do
      stub_request(:post, url).to_return(plain_text(429, 'ResourceExhausted - token limit exceeded'))

      expect { chat.ask('Hello') }.to raise_error(RubyLLM::PaymentRequiredError, /token limit exceeded/)
      expect(a_request(:post, url)).to have_been_made.once
    end
  end

  describe 'embeddings' do
    it 'embeds through the OpenAI-compatible endpoint' do
      stub_request(:post, 'https://inference.hetzner.com/v1/embeddings')
        .with(body: { model: model_for(:hetzner, :embedding), input: 'Hello' }.to_json)
        .to_return(status: 200, body: {
          object: 'list', model: model_for(:hetzner, :embedding),
          data: [{ object: 'embedding', index: 0, embedding: [0.1, 0.2] }],
          usage: { prompt_tokens: 3, total_tokens: 3 }
        }.to_json, headers: { 'Content-Type' => 'application/json' })
      context = RubyLLM.context { |context_config| context_config.hetzner_api_key = 'test-key' }

      embedding = context.embed('Hello', model: model_for(:hetzner, :embedding), provider: :hetzner)

      expect(embedding.vectors).to eq([0.1, 0.2])
      expect(embedding.tokens.input).to eq(3)
    end
  end

  describe 'token counting' do
    let(:url) { 'https://inference.hetzner.com/v1/messages/count_tokens' }
    let(:chat) do
      RubyLLM.context { |context_config| context_config.hetzner_api_key = 'test-key' }
             .chat(model: model_id, provider: :hetzner)
    end

    before do
      stub_request(:post, url).to_return(status: 200, body: { input_tokens: 19 }.to_json,
                                         headers: { 'Content-Type' => 'application/json' })
    end

    it 'counts through the Messages route with the bearer token' do
      count = chat.with_instructions('Be terse.').count_tokens('Hello')

      expect(count).to eq(19)
      expect(a_request(:post, url).with do |request|
        body = JSON.parse(request.body)
        request.headers['Authorization'] == 'Bearer test-key' && !request.headers.key?('X-Api-Key') &&
          body['model'] == model_id && body['system'] == [{ 'type' => 'text', 'text' => 'Be terse.' }] &&
          body['messages'] == [{ 'role' => 'user', 'content' => [{ 'type' => 'text', 'text' => 'Hello' }] }]
      end).to have_been_made.once
    end

    it 'counts a chat with cache settings, which Hetzner takes no option for' do
      count = chat.with_instructions('Policy', cache_until_here: true).with_caching(key: 'tenant-1')
                  .count_tokens('Hello')

      expect(count).to eq(19)
      expect(a_request(:post, url).with { |request| !request.body.include?('cache_control') }).to have_been_made.once
    end

    it 'sends remote images inline, because Hetzner cannot fetch URLs' do
      png = File.binread(File.expand_path('../../fixtures/ruby.png', __dir__))
      stub_request(:get, 'https://example.com/ruby.png')
        .to_return(body: png, headers: { 'Content-Type' => 'image/png' })
      chat.ask_later('What is this?', with: 'https://example.com/ruby.png')

      chat.count_tokens

      expect(a_request(:post, url).with do |request|
        image = JSON.parse(request.body).dig('messages', 0, 'content').find { |block| block['type'] == 'image' }
        image['source'] == { 'type' => 'base64', 'media_type' => 'image/png', 'data' => Base64.strict_encode64(png) }
      end).to have_been_made.once
    end
  end

  describe 'attachments' do
    let(:protocol) { described_class::Chat }

    it 'sends remote images inline, because Hetzner cannot fetch URLs' do
      png = File.binread(File.expand_path('../../fixtures/ruby.png', __dir__))
      stub_request(:get, 'https://example.com/ruby.png')
        .to_return(body: png, headers: { 'Content-Type' => 'image/png' })
      image = RubyLLM::Attachment.new('https://example.com/ruby.png')

      content = protocol.render_content('What is this?', [image])

      data_url = "data:image/png;base64,#{Base64.strict_encode64(png)}"
      expect(content.last).to eq(type: 'image_url', image_url: { url: data_url })
    end

    it 'rejects documents and audio, which the models do not accept' do
      pdf = RubyLLM::Attachment.new(File.expand_path('../../fixtures/sample.pdf', __dir__))
      audio = RubyLLM::Attachment.new(File.expand_path('../../fixtures/ruby.wav', __dir__))

      expect { protocol.render_content('Read this', [pdf]) }.to raise_error(RubyLLM::UnsupportedAttachmentError)
      expect { protocol.render_content('Hear this', [audio]) }.to raise_error(RubyLLM::UnsupportedAttachmentError)
    end
  end

  describe 'model listing' do
    let(:response) do
      instance_double(
        Faraday::Response,
        body: {
          'object' => 'list',
          'data' => [
            { 'id' => 'Aleph-Alpha/Kolibri-1', 'object' => 'model', 'created' => 1_793_376_154,
              'owned_by' => 'hetzner', 'max_model_len' => 262_144 },
            { 'id' => 'BAAI/bge-m3', 'object' => 'model', 'created' => 1_793_626_955,
              'owned_by' => 'hetzner', 'max_model_len' => 8192 }
          ]
        }
      )
    end

    it 'reads the OpenAI-compatible model list' do
      models = described_class::ChatCompletions.allocate.send(:parse_list_models_response, response, 'hetzner')

      expect(models.map(&:id)).to eq(%w[Aleph-Alpha/Kolibri-1 BAAI/bge-m3])
      expect(models.map(&:provider).uniq).to eq(['hetzner'])
    end
  end
end
