# frozen_string_literal: true

require 'spec_helper'
require 'googleauth'

RSpec.describe RubyLLM::Providers::VertexAI::Credentials do
  let(:tokens) { %w[token-1 token-2 token-3] }
  let(:expires_in) { [3600] }

  before { stub_request(:any, /.*/).to_raise('Unexpected network request') }

  def service_account_key(email)
    JSON.generate(
      type: 'service_account', project_id: 'test-project', private_key_id: 'test-key',
      private_key: OpenSSL::PKey::RSA.new(2048).to_pem, client_email: email, client_id: '1'
    )
  end

  def config(key, token_timeout: nil)
    RubyLLM::Configuration.new.tap do |config|
      config.vertexai_service_account_key = key
      config.vertexai_token_timeout = token_timeout
    end
  end

  def stub_token_endpoint(latency: 0)
    issued = tokens.dup
    lifetimes = expires_in.dup
    stub_request(:post, %r{\Ahttps://[a-z0-9]+\.googleapis\.com/(?:oauth2/v4/)?token\z}).to_return do
      sleep latency
      { status: 200, headers: { 'Content-Type' => 'application/json' },
        body: JSON.generate(access_token: issued.shift, expires_in: lifetimes.shift || 3600, token_type: 'Bearer') }
    end
  end

  def authorization(key, token_timeout: nil)
    described_class.for(config(key, token_timeout:)).headers[:authorization]
  end

  it 'fetches one access token for every provider that shares a service account key' do
    endpoint = stub_token_endpoint
    key = service_account_key('ruby@test-project.iam.gserviceaccount.com')

    expect(Array.new(3) { authorization(key) }).to eq(['Bearer token-1'] * 3)
    expect(endpoint).to have_been_requested.once
  end

  it 'never shares a token between service account keys' do
    endpoint = stub_token_endpoint
    tenant_a = service_account_key('tenant-a@test-project.iam.gserviceaccount.com')
    tenant_b = service_account_key('tenant-b@test-project.iam.gserviceaccount.com')

    expect([authorization(tenant_a), authorization(tenant_b), authorization(tenant_a)])
      .to eq(['Bearer token-1', 'Bearer token-2', 'Bearer token-1'])
    expect(endpoint).to have_been_requested.twice
  end

  context 'when the token is about to expire' do
    let(:expires_in) { [30, 3600] }

    it 'fetches a new one' do
      endpoint = stub_token_endpoint
      key = service_account_key('ruby@test-project.iam.gserviceaccount.com')

      expect(Array.new(3) { authorization(key) }).to eq(['Bearer token-1', 'Bearer token-2', 'Bearer token-2'])
      expect(endpoint).to have_been_requested.twice
    end
  end

  it 'fetches one token when threads ask for it together' do
    endpoint = stub_token_endpoint(latency: 0.1)
    key = service_account_key('ruby@test-project.iam.gserviceaccount.com')

    headers = Array.new(8) { Thread.new { authorization(key) } }.map(&:value)

    expect(headers.uniq).to eq(['Bearer token-1'])
    expect(endpoint).to have_been_requested.once
  end

  it 'fetches one token when fibers ask for it together' do
    endpoint = stub_token_endpoint(latency: 0.1)
    key = service_account_key('ruby@test-project.iam.gserviceaccount.com')

    headers = in_reactor { |task| Array.new(8) { task.async { authorization(key) } }.map(&:wait) }

    expect(headers.uniq).to eq(['Bearer token-1'])
    expect(endpoint).to have_been_requested.once
  end

  context 'when the token endpoint never answers' do
    let(:silent) { TCPServer.new('127.0.0.1', 0) }

    around do |example|
      WebMock.disable!
      accepted = []
      acceptor = Thread.new { loop { accepted << silent.accept } }
      example.run
    ensure
      WebMock.enable!
      acceptor.kill.join
      silent.close
      accepted.each(&:close)
    end

    it 'gives up on the token after the token timeout' do
      credentials = described_class.new(service_account_key('ruby@test-project.iam.gserviceaccount.com'),
                                        token_timeout: 0.1)
      credentials.authorizer.token_credential_uri = "http://127.0.0.1:#{silent.addr[1]}/token"
      allow(credentials.authorizer).to receive(:sleep)

      expect { Timeout.timeout(5) { credentials.headers } }.to raise_error(Google::Auth::AuthorizationError)
    end
  end

  context 'when Faraday has a default connection of its own' do
    around do |example|
      original = Faraday.default_connection
      example.run
    ensure
      Faraday.default_connection = original
    end

    def token_adapter(requests, expires_in: 3600)
      Class.new(Faraday::Adapter) do
        define_method(:call) do |env|
          super(env)
          requests << env.request
          body = JSON.generate(access_token: 'adapter-token', expires_in:, token_type: 'Bearer')
          save_response(env, 200, body, { 'Content-Type' => 'application/json' })
          @app.call(env)
        end
      end
    end

    def use_default_connection(requests, expires_in: 3600)
      Faraday.default_connection = Faraday.new(request: { timeout: 3 }) do |faraday|
        faraday.adapter(token_adapter(requests, expires_in:))
      end
    end

    def with_https_proxy_env(url)
      saved = ENV.to_h.slice('https_proxy', 'HTTPS_PROXY')
      ENV['https_proxy'] = ENV['HTTPS_PROXY'] = url
      yield
    ensure
      %w[https_proxy HTTPS_PROXY].each { |name| ENV[name] = saved[name] }
    end

    def token_request(requests)
      authorization(service_account_key('ruby@test-project.iam.gserviceaccount.com'), token_timeout: 10)
      requests.sole
    end

    it 'leaves googleauth on it without a token timeout' do
      requests = []
      use_default_connection(requests)

      authorization(service_account_key('ruby@test-project.iam.gserviceaccount.com'))

      expect(requests.map(&:timeout)).to eq([3])
    end

    it 'fetches the token through it with the token timeout' do
      requests = []
      use_default_connection(requests)
      key = service_account_key('ruby@test-project.iam.gserviceaccount.com')

      expect(authorization(key, token_timeout: 10)).to eq('Bearer adapter-token')
      expect(requests.map(&:timeout)).to eq([10])
    end

    it 'keeps a proxy set on it' do
      requests = []
      use_default_connection(requests)
      Faraday.default_connection.proxy = 'http://proxy.example.test:8080'

      expect(token_request(requests).proxy.uri.to_s).to eq('http://proxy.example.test:8080')
    end

    it 'keeps a proxy turned off on it' do
      requests = []
      use_default_connection(requests)

      with_https_proxy_env('http://env-proxy.example.test:3128') do
        Faraday.default_connection.proxy = nil

        expect(token_request(requests).proxy).to be_nil
      end
    end

    it 'keeps a proxy turned off on it when the environment gains one later' do
      requests = []
      use_default_connection(requests, expires_in: 30)
      Faraday.default_connection.proxy = nil
      key = service_account_key('ruby@test-project.iam.gserviceaccount.com')
      authorization(key, token_timeout: 10)

      with_https_proxy_env('http://env-proxy.example.test:3128') { authorization(key, token_timeout: 10) }

      expect(requests.map(&:proxy)).to eq([nil, nil])
    end

    it 'takes the proxy from the environment when it does' do
      requests = []
      use_default_connection(requests)

      with_https_proxy_env('http://env-proxy.example.test:3128') do
        expect(token_request(requests).proxy.uri.to_s).to eq('http://env-proxy.example.test:3128')
      end
    end
  end

  it 'keeps credentials that fetch tokens through their own connection' do
    external_account = Object.new
    def external_account.apply(_headers) = { authorization: 'Bearer external-token' }
    allow(Google::Auth).to receive(:get_application_default).and_return(external_account)

    expect(described_class.new(nil, token_timeout: 5).headers[:authorization]).to eq('Bearer external-token')
  end

  context 'with vertexai_credentials' do
    def credentials_config(json, key: nil)
      RubyLLM::Configuration.new.tap do |config|
        config.vertexai_credentials = json
        config.vertexai_service_account_key = key
      end
    end

    def external_account
      JSON.generate(
        type: 'external_account', token_url: 'https://sts.googleapis.com/v1/token',
        audience: '//iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/pool/providers/oidc',
        subject_token_type: 'urn:ietf:params:oauth:token-type:jwt',
        credential_source: { file: '/var/run/secrets/tokens/gcp-token' }
      )
    end

    def authorized_user(refresh_token)
      JSON.generate(type: 'authorized_user', client_id: 'client', client_secret: 'secret', refresh_token:)
    end

    it 'builds the credentials the type of the JSON names' do
      authorizer = described_class.for(credentials_config(external_account)).authorizer

      expect(authorizer).to be_a(Google::Auth::ExternalAccount::IdentityPoolCredentials)
    end

    it 'fetches one access token for every provider that shares the credentials' do
      endpoint = stub_token_endpoint
      json = authorized_user('refresh-a')

      headers = Array.new(3) { described_class.for(credentials_config(json)).headers[:authorization] }

      expect(headers).to eq(['Bearer token-1'] * 3)
      expect(endpoint).to have_been_requested.once
    end

    it 'never shares credentials with the same JSON given as a service account key' do
      key = service_account_key('ruby@test-project.iam.gserviceaccount.com')

      expect(described_class.for(credentials_config(key))).not_to be(described_class.for(config(key)))
    end

    it 'refuses a type it does not support' do
      json = JSON.generate(type: 'impersonated_service_account', service_account_impersonation_url: 'https://example.test')

      expect { described_class.for(credentials_config(json)) }
        .to raise_error(RubyLLM::ConfigurationError, /"impersonated_service_account" is not supported/)
      expect { described_class.for(credentials_config('{}')) }
        .to raise_error(RubyLLM::ConfigurationError, /type nil is not supported/)
    end

    def external_account_with(fields)
      JSON.generate(JSON.parse(external_account).merge(fields))
    end

    it 'refuses invalid JSON and JSON that is not an object' do
      expect { described_class.for(credentials_config('{not json')) }
        .to raise_error(RubyLLM::ConfigurationError, /is not valid JSON/)
      ['[]', '"service_account"', 'null'].each do |json|
        expect { described_class.for(credentials_config(json)) }
          .to raise_error(RubyLLM::ConfigurationError, /must be a JSON object/)
      end
    end

    {
      'executable' => { 'command' => 'id' },
      'url' => 'http://169.254.169.254/token',
      'region_url' => 'http://169.254.169.254/latest/meta-data/placement/availability-zone',
      'imdsv2_session_token_url' => 'http://169.254.169.254/latest/api/token'
    }.each do |key, value|
      it "refuses an external_account with credential_source #{key}" do
        json = external_account_with('credential_source' => { 'file' => '/tmp/token', key => value })

        expect { described_class.for(credentials_config(json)) }
          .to raise_error(RubyLLM::ConfigurationError, /credential_source #{key}\z/)
      end
    end

    %w[token_url service_account_impersonation_url].each do |name|
      it "refuses an external_account whose #{name} is not a Google API" do
        ['https://attacker.example/token', 'http://sts.googleapis.com/v1/token',
         'https://googleapis.com.attacker.example/x', 'https://user@sts.googleapis.com/v1/token',
         'https://sts.googleapis.com:8443/v1/token', 'not a url'].each do |url|
          expect { described_class.for(credentials_config(external_account_with(name => url))) }
            .to raise_error(RubyLLM::ConfigurationError, %r{#{name} must be an https://\*\.googleapis\.com URL})
        end
      end
    end

    it 'refuses an external_account without a token_url' do
      json = JSON.generate(JSON.parse(external_account).except('token_url'))

      expect { described_class.for(credentials_config(json)) }
        .to raise_error(RubyLLM::ConfigurationError, /token_url must be/)
    end

    it 'leaves an external_account without a credential_source to googleauth' do
      json = JSON.generate(JSON.parse(external_account).except('credential_source'))

      expect { described_class.for(credentials_config(json)).authorizer }
        .to raise_error(Google::Auth::InitializationError, /missing the credential_source/)
    end

    it 'accepts an external_account that impersonates a service account' do
      url = 'https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/sa@p.iam.gserviceaccount.com:generateAccessToken'
      json = external_account_with('service_account_impersonation_url' => url)

      expect(described_class.for(credentials_config(json)).authorizer)
        .to be_a(Google::Auth::ExternalAccount::IdentityPoolCredentials)
    end

    it 'refuses a token timeout with an external_account' do
      config = credentials_config(external_account).tap { |c| c.vertexai_token_timeout = 5 }

      expect { described_class.for(config) }
        .to raise_error(RubyLLM::ConfigurationError, /vertexai_token_timeout does not apply to external_account/)
    end

    it 'refuses a service account key next to it' do
      key = service_account_key('ruby@test-project.iam.gserviceaccount.com')

      expect { described_class.for(credentials_config(authorized_user('refresh-a'), key:)) }
        .to raise_error(RubyLLM::ConfigurationError, /vertexai_service_account_key and vertexai_credentials/)
    end
  end

  it 'shares credentials only between configurations with the same token timeout' do
    key = service_account_key('ruby@test-project.iam.gserviceaccount.com')
    credentials = described_class.for(config(key, token_timeout: 3))

    expect(described_class.for(config(key, token_timeout: 3))).to be(credentials)
    expect(described_class.for(config(key, token_timeout: 5))).not_to be(credentials)
  end

  it 'fetches its own token in a forked child' do
    endpoint = stub_token_endpoint
    key = service_account_key('ruby@test-project.iam.gserviceaccount.com')
    authorization(key)
    allow(Process).to receive(:pid).and_return(Process.pid + 1)

    expect(authorization(key)).to eq('Bearer token-2')
    expect(endpoint).to have_been_requested.twice
  end
end
