# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::QwenCloud do
  subject(:provider) { described_class.new(config) }

  let(:config) do
    RubyLLM::Configuration.new.tap { |provider_config| provider_config.qwencloud_api_key = 'test-key' }
  end
  let(:model_id) { model_for(:qwencloud) }
  let(:base_url) { 'https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1' }
  let(:completions_url) { "#{base_url}/chat/completions" }

  def context
    RubyLLM.context do |context_config|
      context_config.qwencloud_api_key = 'test-key'
      context_config.max_retries = 0
    end
  end

  def chat(model = model_id, **)
    context.chat(model:, provider: :qwencloud, **)
  end

  def stub_completion(message: { role: 'assistant', content: 'Hi' }, usage: nil)
    stub_request(:post, completions_url)
      .with(headers: { 'Authorization' => 'Bearer test-key' })
      .to_return(status: 200, body: {
        id: 'chatcmpl-1', object: 'chat.completion', model: model_id,
        choices: [{ index: 0, message:, finish_reason: 'stop' }],
        usage: usage || { prompt_tokens: 12, completion_tokens: 3, total_tokens: 15 }
      }.to_json, headers: { 'Content-Type' => 'application/json' })
  end

  def stub_failure(status:, message:, code:)
    stub_request(:post, completions_url).to_return(
      status:, body: { error: { message:, type: code, param: nil, code: } }.to_json,
      headers: { 'Content-Type' => 'application/json' }
    )
  end

  def sent_body
    body = nil
    expect(a_request(:post, completions_url).with { |request| body = JSON.parse(request.body) }).to have_been_made
    body
  end

  it "speaks QwenCloud's dialect of Chat Completions" do
    expect(described_class.protocols).to eq(chat_completions: described_class::ChatCompletions)
    expect(described_class::ChatCompletions.superclass).to eq(RubyLLM::Protocols::ChatCompletions)
  end

  it 'is a remote provider that requires an API key' do
    expect(RubyLLM::Provider.providers).to include(qwencloud: described_class)
    expect(described_class.configuration_options).to eq(%i[qwencloud_api_key qwencloud_api_base])
    expect(described_class).to be_remote
    expect(described_class.configured?(RubyLLM::Configuration.new)).to be(false)
    expect(described_class.configured?(config)).to be(true)
  end

  it 'defaults to Singapore and sends a bearer token' do
    expect(provider.api_base).to eq(base_url)
    expect(provider.headers).to eq('Authorization' => 'Bearer test-key')
  end

  it 'talks to another region when configured with its endpoint' do
    singapore = provider.account_identity
    config.qwencloud_api_base = 'https://cn-beijing.maas.qianwenaiapi.com/compatible-mode/v1'

    expect(provider.api_base).to eq('https://cn-beijing.maas.qianwenaiapi.com/compatible-mode/v1')
    expect(provider.account_identity).not_to eq(singapore)
  end

  it 'reads the models.dev alibaba catalog' do
    expect(described_class.models_dev_provider_ids).to eq(%w[alibaba])
    expect(RubyLLM.models.find(model_id, provider: :qwencloud).context_window).to eq(1_000_000)
  end

  it 'embeds text' do
    embeddings = stub_request(:post, "#{base_url}/embeddings")
                 .with(body: hash_including('model' => 'text-embedding-v4', 'dimensions' => 2))
                 .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                            body: { data: [{ embedding: [0.1, 0.2], index: 0 }], model: 'text-embedding-v4',
                                    usage: { prompt_tokens: 2, total_tokens: 2 } }.to_json)

    embedding = context.embed('Ruby', model: 'text-embedding-v4', provider: :qwencloud, dimensions: 2,
                                      assume_model_exists: true)

    expect(embeddings).to have_been_requested
    expect(embedding.vectors).to eq([0.1, 0.2])
  end

  describe 'chat' do
    it 'sends instructions with the system role' do
      stub_completion

      chat.with_instructions('Answer in German.').ask('Hello')

      expect(sent_body['messages']).to eq([{ 'role' => 'system', 'content' => 'Answer in German.' },
                                           { 'role' => 'user', 'content' => 'Hello' }])
    end

    it 'limits reasoning and answer together on models that think' do
      stub_completion

      chat.with_max_output_tokens(500).ask('Hello')

      expect(sent_body).to include('max_completion_tokens' => 500)
      expect(sent_body).not_to have_key('max_tokens')
    end

    it 'limits the answer with max_tokens on models that do not think' do
      stub_completion

      chat('qwen-max').with_max_output_tokens(500).ask('Hello')

      expect(sent_body).to include('max_tokens' => 500)
      expect(sent_body).not_to have_key('max_completion_tokens')
    end
  end

  describe 'thinking' do
    it 'leaves the default to the model' do
      stub_completion

      chat.ask('Hello')

      expect(sent_body.keys).not_to include('enable_thinking', 'reasoning_effort', 'thinking_budget')
    end

    it 'asks for an effort' do
      stub_completion

      chat.with_thinking(effort: :low).ask('Hello')

      expect(sent_body).to include('enable_thinking' => true, 'reasoning_effort' => 'low')
      expect(sent_body).not_to have_key('thinking_budget')
    end

    it 'asks for a budget' do
      stub_completion

      chat.with_thinking(budget: 2048).ask('Hello')

      expect(sent_body).to include('enable_thinking' => true, 'thinking_budget' => 2048)
      expect(sent_body).not_to have_key('reasoning_effort')
    end

    it 'turns thinking off, whether the model lists an effort of none or a toggle' do
      stub_completion

      %w[qwen4-max qwen3.7-plus].each do |model|
        WebMock.reset_executed_requests!
        chat(model).with_thinking(false).ask('Hello')

        expect(sent_body).to include('enable_thinking' => false)
        expect(sent_body.keys).not_to include('reasoning_effort', 'thinking_budget')
      end
    end

    it 'reads reasoning_content and sends it back' do
      stub_completion(message: { role: 'assistant', content: '391', reasoning_content: 'Multiply.' })
      conversation = chat

      expect(conversation.ask('What is 17*23?').thinking.text).to eq('Multiply.')

      WebMock.reset_executed_requests!
      conversation.ask('And 17*24?')

      expect(sent_body['messages'][1]).to eq('role' => 'assistant', 'content' => '391',
                                             'reasoning_content' => 'Multiply.')
    end

    it 'sends a reply without reasoning back as it came' do
      stub_completion
      conversation = chat
      conversation.ask('Hello')

      WebMock.reset_executed_requests!
      conversation.ask('Hello again')

      expect(sent_body['messages'][1]).to eq('role' => 'assistant', 'content' => 'Hi')
    end
  end

  describe 'prompt caching' do
    before { stub_completion }

    it 'sends no cache controls unless asked' do
      chat.ask('Hello')

      expect(sent_body).not_to have_key('prompt_cache_options')
    end

    it 'asks for an automatic breakpoint' do
      chat.with_caching.ask('Hello')

      expect(sent_body['prompt_cache_options']).to eq('mode' => 'implicit')
    end

    it 'passes the mode and lifetime through' do
      chat.with_caching(mode: 'explicit', ttl: 3600).ask('Hello')

      expect(sent_body['prompt_cache_options']).to eq('mode' => 'explicit', 'ttl' => '1h')
    end

    it 'refuses options the API does not take' do
      expect { chat.with_caching(key: 'docs').ask('Hello') }
        .to raise_error(ArgumentError, 'QwenCloud prompt caching accepts :ttl and :mode, got :key')
    end

    it 'marks boundaries with cache_control' do
      chat.with_instructions('A long policy.', cache_until_here: { ttl: '1h' }).ask('Hello')

      expect(sent_body['messages'].first['content']).to eq(
        [{ 'type' => 'text', 'text' => 'A long policy.', 'cache_control' => { 'type' => 'ephemeral', 'ttl' => '1h' } }]
      )
    end

    it 'leaves the lifetime off a boundary without one' do
      chat.with_instructions('A long policy.', cache_until_here: true).ask('Hello')

      expect(sent_body.dig('messages', 0, 'content', 0, 'cache_control')).to eq('type' => 'ephemeral')
    end

    it 'sends no boundary with caching off' do
      chat.with_caching(false).with_instructions('A long policy.', cache_until_here: true).ask('Hello')

      expect(sent_body['messages'].first['content']).to eq('A long policy.')
    end
  end

  describe 'usage' do
    let(:usage) do
      { prompt_tokens: 5000, completion_tokens: 30, total_tokens: 5030,
        prompt_tokens_details: {
          cached_tokens: 1000, cache_write_tokens: 3000, cache_creation_input_tokens: 3000, cache_type: 'ephemeral',
          cache_creation: { ephemeral_5m_input_tokens: 1000, ephemeral_1h_input_tokens: 2000 }
        },
        completion_tokens_details: { reasoning_tokens: 20 } }
    end

    def expect_priced_usage(response)
      expect(response.tokens).to have_attributes(input: 1000, output: 30, cache_read: 1000, cache_write: 3000,
                                                 cache_write_by_ttl: { '5m' => 1000, '1h' => 2000 }, thinking: 20)

      prices = RubyLLM.models.find(model_id, provider: :qwencloud).pricing.text_tokens.standard
      expect(response.cost.cache_write).to be_within(1e-9).of(
        ((1000 * prices.cache_write_input_per_million) + (2000 * prices.input_per_million * 2)) / 1_000_000
      )
    end

    it 'prices cache writes by lifetime, counting each token once' do
      stub_completion(usage:)

      expect_priced_usage(chat.ask('Hello'))
    end

    it 'reads the same usage from a stream' do
      events = [{ choices: [{ index: 0, delta: { role: 'assistant', content: 'Hi' } }] },
                { choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] },
                { choices: [], usage: }].map { |event| "data: #{event.merge(model: model_id).to_json}\n\n" }
      stub_request(:post, completions_url).to_return(
        status: 200, body: "#{events.join}data: [DONE]\n\n", headers: { 'Content-Type' => 'text/event-stream' }
      )

      expect_priced_usage(chat.ask('Hello') { |_chunk| nil })
    end

    it 'counts writes a model reports only as cache creation' do
      stub_completion(usage: { prompt_tokens: 3000, completion_tokens: 3,
                               prompt_tokens_details: { cached_tokens: 0, cache_creation_input_tokens: 2000 } })

      expect(chat.ask('Hello').tokens).to have_attributes(input: 1000, cache_write: 2000, cache_write_by_ttl: nil)
    end
  end

  describe 'attachments' do
    let(:media) { described_class::Media }

    def fixture(name, **)
      RubyLLM::Attachment.new(File.expand_path("../../fixtures/#{name}", __dir__), **)
    end

    def remote(name)
      RubyLLM::Attachment.new("https://example.com/#{name}")
    end

    def part_for(attachment)
      media.render_content('Look', [attachment]).last
    end

    it 'sends images, videos, audio, and PDFs by URL' do
      expect(part_for(remote('ruby.png'))).to eq(type: 'image_url', image_url: { url: 'https://example.com/ruby.png' })
      expect(part_for(remote('clip.mp4'))).to eq(type: 'video_url', video_url: { url: 'https://example.com/clip.mp4' })
      expect(part_for(remote('talk.mp3')))
        .to eq(type: 'input_audio', input_audio: { data: 'https://example.com/talk.mp3', format: 'mp3' })
      expect(part_for(remote('report.pdf'))).to eq(type: 'file', file: { file_url: 'https://example.com/report.pdf' })
    end

    it 'sends local files as data URIs' do
      audio = fixture('ruby.wav')
      video = fixture('ruby_clip.mp4')
      pdf = fixture('sample.pdf')

      expect(part_for(audio)).to eq(type: 'input_audio', input_audio: { data: audio.for_llm, format: 'wav' })
      expect(audio.for_llm).to start_with('data:audio/')
      expect(part_for(video)).to eq(type: 'video_url', video_url: { url: video.for_llm })
      expect(part_for(pdf)).to eq(type: 'file', file: { filename: 'sample.pdf', file_data: pdf.for_llm })
    end

    it 'refuses files uploaded to another provider' do
      upload = RubyLLM::Attachment.new(RubyLLM::UploadedFile.new(id: 'file-1', provider: 'openai', filename: 'a.pdf'))

      expect(media.supported_attachment?(upload)).to be(false)
      expect { part_for(upload) }.to raise_error(RubyLLM::UnsupportedAttachmentError)
    end
  end

  describe 'errors' do
    it 'raises a rate limit for insufficient_quota, which reports the token rate' do
      stub_failure(status: 429, code: 'insufficient_quota',
                   message: 'Allocated quota exceeded, please increase your quota limit.')

      expect { chat.ask('Hello') }.to raise_error(RubyLLM::RateLimitError)
    end

    it 'raises a payment error for an account in arrears' do
      stub_failure(status: 400, code: 'Arrearage',
                   message: 'Access denied, make sure your account is in good standing.')

      expect { chat.ask('Hello') }.to raise_error(RubyLLM::PaymentRequiredError)
    end

    it 'raises a context length error for either message about an oversized prompt' do
      ['Request validation failed: request->getInputTokenNum() must be smaller than max_model_seq_len_, 9 vs 8',
       'Range of input length should be [1, 991808]'].each do |message|
        stub_failure(status: 400, code: 'context_length_exceeded', message:)

        expect { chat.ask('Hello') }.to raise_error(RubyLLM::ContextLengthExceededError)
      end
    end
  end
end
