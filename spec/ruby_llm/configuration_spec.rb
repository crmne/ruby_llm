# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Configuration do
  describe 'DSL defaults' do
    subject(:config) { described_class.new }

    it 'applies core default values' do
      expect(config.model_registry_store).to be_nil
      expect(config.request_timeout).to eq(300)
      expect(config.max_retries).to eq(3)
      expect(config.retry_interval).to eq(0.1)
      expect(config.retry_backoff_factor).to eq(2)
      expect(config.retry_max_interval).to eq(30)
      expect(config.retry_interval_randomness).to eq(0.5)
      expect(config.tool_concurrency).to be(false)
      expect(config.max_run_time).to eq(600)
      expect(config.deprecation_behavior).to eq(:warn)
      expect(config.faraday_adapter).to eq(:net_http)
      expect(config.default_judgment_model).to eq('jev-latest')
      expect(config.sandbox).to be_nil
      expect(config.context_budget).to be_nil
    end

    it 'keeps code execution packages in the user cache directory' do
      allow(RubyLLM::Support::Utils).to receive(:cache_directory).and_return('/cache/ruby_llm')

      expect(config.package_cache_dir).to eq('/cache/ruby_llm/packages')
    end

    it 'has no package cache without a cache directory' do
      allow(RubyLLM::Support::Utils).to receive(:cache_directory).and_return(nil)

      expect(config.package_cache_dir).to be_nil
    end

    it 'returns code execution files of up to 10 MB' do
      expect(config.code_execution_max_file_size).to eq(10 * 1024 * 1024)
    end

    it 'exposes a discoverable options API' do
      expect(described_class.options).to include(
        :request_timeout,
        :tool_concurrency,
        :default_model,
        :default_speech_model,
        :default_judgment_model,
        :model_registry_file,
        :openai_api_key,
        :openrouter_api_base
      )
    end

    it 'normalizes blank strings to nil' do
      config.openai_api_base = ''
      config.anthropic_api_key = " \t\n"

      expect(config.openai_api_base).to be_nil
      expect(config.anthropic_api_key).to be_nil
    end

    it 'preserves non-blank strings' do
      config.openai_api_base = 'https://openai-compatible.example.com/v1'

      expect(config.openai_api_base).to eq('https://openai-compatible.example.com/v1')
    end

    it 'keeps the proxy password out of inspect' do
      config.http_proxy = 'http://user:hunter2@proxy.example:8080'

      expect(config.inspect).not_to include('hunter2')
    end

    it 'keeps TLS key material out of inspect' do
      config.ssl = { client_key: 'PRIVATE-KEY-MATERIAL', ca_file: '/certs/internal-ca.pem' }

      expect(config.inspect).not_to include('PRIVATE-KEY-MATERIAL')
    end

    it 'omits credential providers from instance variables' do
      config.bedrock_credential_provider = Object.new

      expect(config.instance_variables).not_to include(:@bedrock_credential_provider)
    end

    it 'leaves body logging to the logger level' do
      expect(config.log_bodies).to be_nil
    end

    it 'lists the credentials it holds as secret values' do
      config.openai_api_key = 'sk-openai'
      config.bedrock_secret_key = 'bedrock-secret'
      config.openai_api_base = 'https://openai-compatible.example.com/v1'

      expect(config.secret_values).to contain_exactly('sk-openai', 'bedrock-secret')
    end

    it 'has no vertexai_service_account_key option' do
      expect { config.vertexai_service_account_key = '{}' }.to raise_error(NoMethodError)
      expect(described_class.options).not_to include(:vertexai_service_account_key)
    end

    it 'treats Vertex AI credentials JSON as a secret' do
      config.vertexai_credentials = '{"type":"authorized_user","refresh_token":"refresh-secret"}'

      expect(config.secret_values).to include(config.vertexai_credentials)
      expect(config.inspect).not_to include('refresh-secret')
    end

    it 'sends no request headers of its own' do
      expect(config.request_headers).to eq({})
    end

    it 'keeps request headers as frozen strings' do
      config.request_headers = { 'X-Gateway-Key': 'gw-secret', 'cf-aig-cache-ttl' => 3600 }

      expect(config.request_headers).to eq('X-Gateway-Key' => 'gw-secret', 'cf-aig-cache-ttl' => '3600')
      expect(config.request_headers).to be_frozen
    end

    it 'keeps its own copy of each request header value' do
      key = +'gw-secret'
      config.request_headers = { 'X-Gateway-Key' => key }
      key.replace('changed')

      expect(config.request_headers['X-Gateway-Key']).to eq('gw-secret')
      expect(config.request_headers['X-Gateway-Key']).to be_frozen
    end

    it 'leaves out request headers with blank values' do
      config.request_headers = { 'X-Gateway-Key' => ENV.fetch('RUBYLLM_UNSET_GATEWAY_KEY', nil), 'X-Tenant' => ' ' }

      expect(config.request_headers).to eq({})
      expect(config.secret_values).to be_empty
    end

    it 'keeps request headers out of inspect' do
      config.request_headers = { 'X-Gateway-Key' => 'gw-secret' }

      expect(config.inspect).not_to include('gw-secret')
    end

    it 'lists the values of credential request headers as secret values' do
      config.request_headers = {
        'X-Gateway-Key' => 'gw-secret', 'Authorization' => 'Bearer gw', 'cf-aig-authorization' => 'Bearer cf',
        'x_api_token' => 'tok', 'cf-aig-cache-ttl' => '3600', 'X-Monkey' => 'banana'
      }

      expect(config.secret_values).to contain_exactly('gw-secret', 'Bearer gw', 'Bearer cf', 'tok')
    end

    it 'leaves the global request headers alone when a context sets its own' do
      RubyLLM.configure { |global| global.request_headers = { 'X-Gateway-Key' => 'global' } }
      RubyLLM.context { |context| context.request_headers = context.request_headers.merge('X-Tenant' => 'a') }

      expect(RubyLLM.config.request_headers).to eq('X-Gateway-Key' => 'global')
    ensure
      RubyLLM.configure { |global| global.request_headers = nil }
    end
  end

  describe 'an option with a block' do
    it 'stores what the block returns for the value' do
      options = Class.new(described_class) { option(:greeting) { |value| value&.upcase } }.new

      options.greeting = 'hello'

      expect(options.greeting).to eq('HELLO')
    end
  end

  describe 'log_file' do
    it 'defaults to $stdout' do
      expect(described_class.new.log_file).to eq($stdout)
    end

    it 'uses the RUBYLLM_LOG_FILE environment variable when set' do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with('RUBYLLM_LOG_FILE', nil).and_return('/tmp/ruby_llm.log')

      expect(described_class.new.log_file).to eq('/tmp/ruby_llm.log')
    end
  end

  describe 'removed 1.x options' do
    it 'keeps a 1.16 initializer booting with a deprecation warning' do
      config = described_class.new
      allow(RubyLLM.deprecator).to receive(:warn)

      config.use_new_acts_as = true
      config.model_registry_class = 'Model'

      expect(RubyLLM.deprecator).to have_received(:warn).with(/use_new_acts_as is ignored/)
      expect(RubyLLM.deprecator).to have_received(:warn).with(/model_registry_class is ignored/)
    end
  end

  describe 'method redefinition warnings' do
    it 'loads without method redefined warnings' do
      warnings = `#{RbConfig.ruby} -W -e 'require "ruby_llm"' 2>&1`
      expect(warnings).not_to include('method redefined')
    end
  end
end
