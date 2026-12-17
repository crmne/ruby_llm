# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::MCP::OAuth do
  let(:server_url) { 'https://mcp.example.com/mcp' }
  let(:authorization_server) do
    {
      issuer: 'https://auth.example.com', authorization_endpoint: 'https://auth.example.com/authorize',
      token_endpoint: 'https://auth.example.com/token', registration_endpoint: 'https://auth.example.com/register',
      code_challenge_methods_supported: ['S256'], authorization_response_iss_parameter_supported: true
    }
  end
  let(:linear_class) do
    url = server_url
    Class.new(RubyLLM::MCP) do
      url url
      inputs :user
      oauth owner: :user
    end
  end
  let(:linear) { linear_class.new(user: 'ada') }
  let(:redirect_uri) { 'https://app.example.com/mcp/callback' }

  around do |example|
    previous = RubyLLM.config.mcp_credential_store
    RubyLLM.config.mcp_credential_store = described_class::MemoryStore.new
    example.run
  ensure
    RubyLLM.config.mcp_credential_store = previous
  end

  before do
    stub_request(:post, server_url).to_return do |request|
      if ['Bearer access-1', 'Bearer access-2'].include?(request.headers['Authorization'])
        message = JSON.parse(request.body)
        result = message['method'] == 'server/discover' ? { supportedVersions: ['2026-07-28'] } : { tools: [] }
        { status: 200, headers: { 'Content-Type' => 'application/json' },
          body: { jsonrpc: '2.0', id: message['id'], result: }.to_json }
      else
        { status: 401, headers: { 'WWW-Authenticate' => challenge } }
      end
    end
    stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp')
      .to_return(body: { resource: server_url, authorization_servers: ['https://auth.example.com'] }.to_json)
    stub_request(:get, 'https://auth.example.com/.well-known/oauth-authorization-server')
      .to_return(body: authorization_server.to_json)
    stub_request(:post, 'https://auth.example.com/register').to_return(body: { client_id: 'registered' }.to_json)
    stub_request(:post, 'https://auth.example.com/token').to_return do |request|
      grant = URI.decode_www_form(request.body).to_h['grant_type']
      token = grant == 'refresh_token' ? 'access-2' : 'access-1'
      { body: { access_token: token, refresh_token: 'refresh-1', expires_in: 3600 }.to_json }
    end
  end

  def challenge
    'Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp", scope="issues:read"'
  end

  def callback(url, **overrides)
    params = URI.decode_www_form(URI(url).query).to_h
    { code: 'code-1', state: params['state'], iss: 'https://auth.example.com' }.merge(overrides)
  end

  def moved_to(issuer)
    stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp')
      .to_return(body: { resource: server_url, authorization_servers: [issuer] }.to_json)
    stub_request(:get, "#{issuer}/.well-known/oauth-authorization-server")
      .to_return(body: authorization_server.merge(issuer:, authorization_endpoint: "#{issuer}/authorize",
                                                  token_endpoint: "#{issuer}/token").to_json)
  end

  def token_form
    form = nil
    expect(a_request(:post, 'https://auth.example.com/token').with do |request|
      form = URI.decode_www_form(request.body).to_h
    end).to have_been_made.once
    form
  end

  def declared_extensions
    declared = []
    expect(a_request(:post, server_url).with do |request|
      declared << JSON.parse(request.body).dig('params', '_meta', 'io.modelcontextprotocol/clientCapabilities',
                                               'extensions')
    end).to have_been_made.at_least_once
    declared.uniq
  end

  def verified(jwt, key)
    input, signature = jwt.rpartition('.').values_at(0, 2)
    signature = Base64.urlsafe_decode64(signature)
    if key.is_a?(OpenSSL::PKey::EC)
      signature = OpenSSL::ASN1::Sequence(signature.unpack('a32a32').map do |half|
        OpenSSL::ASN1::Integer(OpenSSL::BN.new(half, 2))
      end).to_der
    end
    raise 'The signature does not verify' unless key.verify('SHA256', signature, input)

    input.split('.').map { |part| JSON.parse(Base64.urlsafe_decode64(part)) }
  end

  it 'is not authorized before the owner authorizes it' do
    expect(linear.authorized?).to be(false)
  end

  it 'uses the token another instance stored after it started the authorization' do
    url = linear.authorization_url(redirect_uri:)

    linear_class.new(user: 'ada').authorize(callback(url))

    expect(linear).to be_authorized
    expect(linear.tools).to eq([])
  end

  describe 'deauthorizing during an authorization' do
    def store = RubyLLM.config.mcp_credential_store
    def key = "ada@#{server_url}"

    it 'stays deauthorized when another thread forgets the credentials during the code exchange' do
      url = linear.authorization_url(redirect_uri:)
      requested = Queue.new
      answer = Queue.new
      stub_request(:post, 'https://auth.example.com/token').to_return do
        requested << true
        answer.pop
        { body: { access_token: 'access-1', refresh_token: 'refresh-1', expires_in: 3600 }.to_json }
      end
      authorizing = Thread.new { linear_class.new(user: 'ada').authorize(callback(url)) }
      Timeout.timeout(5) { requested.pop }
      forgetting = Thread.new { linear_class.new(user: 'ada').deauthorize }
      Timeout.timeout(5) { Thread.pass until forgetting.stop? }
      answer << true
      Timeout.timeout(5) { [authorizing, forgetting].each(&:join) }

      expect(store.read(key)).to be_nil
      expect(linear_class.new(user: 'ada')).not_to be_authorized
    end

    it 'refuses the callback of an authorization another instance forgot' do
      oauth = linear.send(:oauth)
      url = oauth.authorization_url(redirect_uri:)
      linear_class.new(user: 'ada').deauthorize

      expect { oauth.authorize(callback(url)) }.to raise_error(RubyLLM::MCP::Error, 'No authorization in progress')
      expect(store.read(key)).to be_nil
    end

    it 'starts an authorization without the tokens another instance forgot' do
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      linear_class.new(user: 'ada').deauthorize

      linear.authorization_url(redirect_uri:)

      expect(store.read(key).keys).to eq(['pending'])
      expect(linear_class.new(user: 'ada')).not_to be_authorized
    end

    it 'authorizes again with a new authorization after forgetting one' do
      linear.authorization_url(redirect_uri:)
      linear_class.new(user: 'ada').deauthorize
      url = linear_class.new(user: 'ada').authorization_url(redirect_uri:)

      linear_class.new(user: 'ada').authorize(callback(url))

      expect(linear_class.new(user: 'ada')).to be_authorized
    end
  end

  it 'never substitutes a separately configured bearer token during OAuth sign-in' do
    linear_class.bearer_token { raise 'unrelated credential' }

    expect { linear.tools }.to raise_error(RubyLLM::UnauthorizedError)
    expect(a_request(:post, server_url).with { |request| !request.headers['Authorization'] }).to have_been_made
  end

  it 'registers a native public client for a loopback callback' do
    callback_url = 'http://127.0.0.1:8123/callback'
    linear.authorization_url(redirect_uri: callback_url)
    registration = a_request(:post, 'https://auth.example.com/register').with do |request|
      body = JSON.parse(request.body)
      body.values_at('application_type', 'token_endpoint_auth_method') == %w[native none] &&
        body.fetch('redirect_uris') == [callback_url]
    end
    expect(registration).to have_been_made.once
  end

  it 'starts an authorization with PKCE, the resource, and the challenged scope' do
    url = linear.authorization_url(redirect_uri:)
    params = URI.decode_www_form(URI(url).query).to_h

    expect(url).to start_with('https://auth.example.com/authorize?')
    expect(params).to include('client_id' => 'registered', 'code_challenge_method' => 'S256',
                              'resource' => server_url, 'scope' => 'issues:read', 'redirect_uri' => redirect_uri)
    registration = a_request(:post, 'https://auth.example.com/register').with do |request|
      JSON.parse(request.body).values_at('application_type', 'token_endpoint_auth_method') == %w[web none]
    end
    expect(registration).to have_been_made
  end

  {
    'no grant list' => [nil, %w[authorization_code refresh_token]],
    'additional grants' => [%w[refresh_token authorization_code client_credentials],
                            %w[authorization_code refresh_token]],
    'only authorization codes' => [%w[authorization_code], %w[authorization_code]]
  }.each do |description, (advertised, requested)|
    it "registers the applicable grants when the server advertises #{description}" do
      metadata = authorization_server.merge(grant_types_supported: advertised).compact
      stub_request(:get, 'https://auth.example.com/.well-known/oauth-authorization-server')
        .to_return(body: metadata.to_json)

      linear.authorization_url(redirect_uri:)

      registration = a_request(:post, 'https://auth.example.com/register').with do |request|
        body = JSON.parse(request.body)
        body.fetch('grant_types') == requested && body.fetch('redirect_uris') == [redirect_uri]
      end
      expect(registration).to have_been_made.once
    end
  end

  it 'stores the client registration separately from any one owner' do
    store = RubyLLM.config.mcp_credential_store
    allow(store).to receive(:write).and_call_original
    linear.authorization_url(redirect_uri:)

    registration = "client:https://auth.example.com #{redirect_uri}"
    grants = %w[authorization_code refresh_token]
    expect(store).to have_received(:write).with(registration, hash_including('grant_types' => grants), owner: nil)
  end

  it 'keeps a valid code client when refresh becomes available later' do
    metadata = authorization_server.merge(grant_types_supported: %w[authorization_code])
    stub_request(:get, 'https://auth.example.com/.well-known/oauth-authorization-server').to_return(
      { body: metadata.to_json }, { body: metadata.to_json }, { body: authorization_server.to_json }
    )
    linear.authorization_url(redirect_uri:)
    linear_class.new(user: 'bob').authorization_url(redirect_uri:)
    linear_class.new(user: 'eve').authorization_url(redirect_uri:)
    linear_class.new(user: 'ada').authorization_url(redirect_uri:)

    expect(a_request(:post, 'https://auth.example.com/register')).to have_been_made.once
  end

  it 'reports malformed advertised grants before attempting a new registration' do
    metadata = authorization_server.merge(grant_types_supported: true)
    stub_request(:get, 'https://auth.example.com/.well-known/oauth-authorization-server')
      .to_return(body: metadata.to_json)
    expect { linear.authorization_url(redirect_uri:) }.to raise_error(RubyLLM::MCP::Error, /grant_types_supported/)
    expect(a_request(:post, 'https://auth.example.com/register')).not_to have_been_made
  end

  it 'reuses a working code client when the issuer declined refresh at registration' do
    endpoint = 'https://auth.example.com/register'
    limited = { client_id: 'limited', grant_types: ['authorization_code'] }
    stub_request(:post, endpoint).to_return({ body: limited.to_json }, { status: 403 })

    first = linear.authorization_url(redirect_uri:)
    second = linear_class.new(user: 'bob').authorization_url(redirect_uri:)
    third = linear_class.new(user: 'eve').authorization_url(redirect_uri:)

    expect([first, second, third].map { |url| URI.decode_www_form(URI(url).query).to_h.fetch('client_id') })
      .to eq(%w[limited limited limited])
    expect(a_request(:post, endpoint)).to have_been_made.once
    key = "client:https://auth.example.com #{redirect_uri}"
    expect(RubyLLM.config.mcp_credential_store.read(key)).to include('grant_types' => ['authorization_code'])
  end

  it 'can still use clients registered before the store recorded supported grants' do
    key = "client:https://auth.example.com #{redirect_uri}"
    RubyLLM.config.mcp_credential_store.write(key, { 'client_id' => 'previous', 'scope' => 'issues:read' }, owner: nil)
    url = linear.authorization_url(redirect_uri:)

    expect(URI.decode_www_form(URI(url).query).to_h['client_id']).to eq('previous')
    expect(a_request(:post, 'https://auth.example.com/register')).not_to have_been_made
  end

  it 'keeps the query of the authorization endpoint' do
    stub_request(:get, 'https://auth.example.com/.well-known/oauth-authorization-server')
      .to_return(body: authorization_server.merge(
        authorization_endpoint: 'https://auth.example.com/authorize?p=b2c_1_signin'
      ).to_json)

    params = URI.decode_www_form(URI(linear.authorization_url(redirect_uri:)).query).to_h

    expect(params).to include('p' => 'b2c_1_signin', 'response_type' => 'code', 'client_id' => 'registered')
  end

  describe 'authorization_params:' do
    def mcp_with(params)
      url = server_url
      Class.new(RubyLLM::MCP) do
        url url
        inputs :user
        oauth owner: :user, authorization_params: params
      end
    end

    it 'adds extra parameters to the authorization URL' do
      google = mcp_with(access_type: 'offline', prompt: 'consent').new(user: 'ada')

      params = URI.decode_www_form(URI(google.authorization_url(redirect_uri:)).query).to_h

      expect(params).to include('access_type' => 'offline', 'prompt' => 'consent', 'client_id' => 'registered')
    end

    it 'reads them from a block on the instance' do
      google = mcp_with(-> { { login_hint: "#{user}@example.com" } }).new(user: 'ada')

      params = URI.decode_www_form(URI(google.authorization_url(redirect_uri:)).query).to_h

      expect(params).to include('login_hint' => 'ada@example.com')
    end

    it 'refuses the parameters RubyLLM sets itself' do
      %w[client_id redirect_uri state code_challenge code_challenge_method response_type resource scope]
        .each do |name|
        expect { mcp_with(name => 'x') }.to raise_error(ArgumentError, /#{name}/)
      end
      expect { mcp_with(-> { { scope: 'all' } }).new(user: 'ada').authorization_url(redirect_uri:) }
        .to raise_error(ArgumentError, /scope/)
    end
  end

  it 'registers for the scopes it requests, and again when it needs more' do
    linear.authorization_url(redirect_uri:)
    url = linear_class.new(user: 'ada').authorization_url(redirect_uri:)
    write_scope = server_url
    writer = Class.new(RubyLLM::MCP) do
      url write_scope
      inputs :user
      oauth owner: :user, scopes: ['issues:write']
    end
    writer.new(user: 'bob').authorization_url(redirect_uri:)

    scopes = []
    expect(a_request(:post, 'https://auth.example.com/register').with do |request|
      scopes << JSON.parse(request.body)['scope']
    end).to have_been_made.twice
    expect(scopes).to eq(['issues:read', 'issues:write issues:read'])
    expect(URI.decode_www_form(URI(url).query).to_h['client_id']).to eq('registered')
  end

  it 'exchanges the code and uses the token' do
    linear.authorize(callback(linear.authorization_url(redirect_uri:)))

    expect(linear).to be_authorized
    expect(linear.tools).to eq([])
    exchange = a_request(:post, 'https://auth.example.com/token').with do |request|
      form = URI.decode_www_form(request.body).to_h
      form.values_at('grant_type', 'resource') == ['authorization_code', server_url] && form['code_verifier']
    end
    expect(exchange).to have_been_made
  end

  describe 'the resource the server publishes' do
    def resource = 'https://mcp.example.com'
    def store = RubyLLM.config.mcp_credential_store
    def key = "ada@#{server_url}"

    def token_resources
      resources = []
      expect(a_request(:post, 'https://auth.example.com/token').with do |request|
        resources << URI.decode_www_form(request.body).to_h['resource']
      end).to have_been_made.at_least_once
      resources
    end

    before do
      stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp')
        .to_return(body: { resource:, authorization_servers: ['https://auth.example.com'] }.to_json)
    end

    it 'is the resource of the authorization, the code exchange, and every refresh' do
      url = linear.authorization_url(redirect_uri:)
      linear_class.new(user: 'ada').authorize(callback(url))
      store.write(key, store.read(key).merge('access_token' => 'stale'))

      linear_class.new(user: 'ada').tools

      expect(URI.decode_www_form(URI(url).query).to_h['resource']).to eq(resource)
      expect(token_resources).to eq([resource, resource])
    end

    it 'falls back to the server URL for credentials stored without it' do
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      store.write(key, store.read(key).except('resource').merge('access_token' => 'stale'))

      linear_class.new(user: 'ada').tools

      expect(token_resources).to eq([resource, server_url])
    end
  end

  it 'declares no authorization extension for apps that users authorize' do
    linear.authorize(callback(linear.authorization_url(redirect_uri:)))

    linear_class.new(user: 'ada').tools

    expect(declared_extensions).to eq([nil])
  end

  it 'sends the server and OAuth requests through the connection of its context' do
    requests = []
    adapter = Class.new(Faraday::Adapter::NetHttp) do
      define_method(:call) do |env|
        requests << "#{env.method.upcase} #{env.url}"
        super(env)
      end
    end
    linear = linear_class.new(user: 'ada', context: RubyLLM.context { |config| config.faraday_adapter = adapter })

    linear.authorize(callback(linear.authorization_url(redirect_uri:)))
    linear.tools

    expect(requests).to include('GET https://auth.example.com/.well-known/oauth-authorization-server',
                                'POST https://auth.example.com/register', 'POST https://auth.example.com/token',
                                "POST #{server_url}")
  end

  it 'keeps credentials per owner' do
    linear.authorize(callback(linear.authorization_url(redirect_uri:)))

    expect(linear_class.new(user: 'grace')).not_to be_authorized
  end

  describe 'an authorization server that cannot be reached' do
    it 'raises ConnectionError from the code exchange' do
      url = linear.authorization_url(redirect_uri:)
      stub_request(:post, 'https://auth.example.com/token').to_raise(Errno::ECONNREFUSED)

      expect { linear.authorize(callback(url)) }.to raise_error(RubyLLM::ConnectionError) { |error|
        expect(error.cause).to be_a(Faraday::ConnectionFailed)
      }
    end

    it 'raises ConnectionError from a refresh and keeps the stored credential' do
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      store = RubyLLM.config.mcp_credential_store
      key = "ada@#{server_url}"
      store.write(key, store.read(key).merge('expires_at' => 0))
      stored = store.read(key)
      stub_request(:post, 'https://auth.example.com/token').to_timeout

      expect { linear_class.new(user: 'ada').send(:oauth).refresh }
        .to raise_error(RubyLLM::ConnectionError, &:timeout?)
      expect(store.read(key)).to eq(stored)
    end

    it 'raises an MCP error when the protected resource metadata is missing' do
      stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp').to_return(status: 404)

      expect { linear.authorization_url(redirect_uri:) }
        .to raise_error(RubyLLM::MCP::Error, 'mcp.example.com refused the request')
    end

    it 'raises ConnectionError from discovery' do
      stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp')
        .to_raise(Errno::ECONNREFUSED)

      expect { linear.authorization_url(redirect_uri:) }.to raise_error(RubyLLM::ConnectionError)
    end
  end

  it 'refreshes an expired token when the server rejects it' do
    linear.authorize(callback(linear.authorization_url(redirect_uri:)))
    store = RubyLLM.config.mcp_credential_store
    key = "ada@#{server_url}"
    store.write(key, store.read(key).merge('access_token' => 'stale'))

    expect(linear_class.new(user: 'ada').tools).to eq([])
    expect(store.read(key)['access_token']).to eq('access-2')
  end

  describe 'a refresh the authorization server refuses' do
    before do
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      store.write(key, store.read(key).merge('access_token' => 'stale'))
    end

    def store = RubyLLM.config.mcp_credential_store
    def key = "ada@#{server_url}"

    def refuse_with(error)
      stub_request(:post, 'https://auth.example.com/token').to_return(status: 400, body: { error: }.to_json)
    end

    it 'forgets the tokens of a revoked grant, but not the client' do
      refuse_with('invalid_grant')

      expect { linear_class.new(user: 'ada').tools }.to raise_error(RubyLLM::UnauthorizedError)
      expect(linear_class.new(user: 'ada')).not_to be_authorized
      expect(store.read(key)).to include('client_id' => 'registered')
      expect(store.read(key)).not_to include('access_token', 'refresh_token')
    end

    it 'keeps the tokens when it is refused for another reason' do
      refuse_with('temporarily_unavailable')

      expect { linear_class.new(user: 'ada').tools }.to raise_error(RubyLLM::UnauthorizedError)
      expect(linear_class.new(user: 'ada')).to be_authorized
    end
  end

  describe 'an authorization code grant without a refresh token' do
    def store = RubyLLM.config.mcp_credential_store
    def key = "ada@#{server_url}"

    def sign_in(access, expires_in: nil, refresh_token: nil)
      stub_request(:post, 'https://auth.example.com/token')
        .to_return(body: { access_token: access, expires_in:, refresh_token: }.compact.to_json)
      signer = linear_class.new(user: 'ada')
      signer.authorize(callback(signer.authorization_url(redirect_uri:)))
    end

    it 'reads a valid grant from the store once across requests' do
      sign_in('access-1')
      allow(store).to receive(:read).and_call_original
      oauth = linear.send(:oauth)
      expect(linear).to be_authorized
      expect(oauth.access_token).to eq('access-1')
      expect(store).to have_received(:read).with(key).once
    end

    it 'declines refresh before a sign-in has even started' do
      expect(linear.send(:oauth).refresh).to be(false)
      expect(a_request(:post, 'https://auth.example.com/token')).not_to have_been_made
    end

    it 'preserves a rejection when an adapter supplies a status without headers' do
      sign_in('access-1')
      adapter = Class.new(Faraday::Adapter) do
        def call(_env)
          raise Faraday::ClientError.new('Unauthorized', { status: 401 })
        end
      end
      client = linear_class.new(user: 'ada', context: RubyLLM.context { |config| config.faraday_adapter = adapter })

      expect { client.tools }.to raise_error(RubyLLM::UnauthorizedError)
      expect(store.read(key)).to include('access_token' => 'access-1')
    end

    it 'does not try to renew a pending sign-in' do
      linear.authorization_url(redirect_uri:)
      allow(store).to receive(:read).and_call_original
      expect(linear.send(:oauth).refresh).to be(false)
      expect(store).not_to have_received(:read)
    end

    { '2026-07-28' => :post, '2025-06-18' => :get }.each do |version, method|
      it "keeps the original authorization when #{version} reconnects an interrupted event stream" do
        sign_in('access-1')
        transport = linear.send(:transport)
        sent = []
        progress = { method: 'notifications/progress', params: { progress: 1 } }
        answer = lambda do |request|
          sent << request.headers['Authorization']
          { jsonrpc: '2.0', id: request.method == :get ? 1 : JSON.parse(request.body)['id'], result: {} }
        end
        headers = { 'Content-Type' => 'text/event-stream' }
        stub_request(:post, server_url).to_return do |request|
          if sent.empty?
            sent << request.headers['Authorization']
            oauth = linear.send(:oauth)
            stub_request(:post, 'https://auth.example.com/token').to_return(body: { access_token: 'access-2' }.to_json)
            oauth.authorize(callback(oauth.authorization_url(redirect_uri:)))
            { headers:, body: "id: evt\nretry: 1\ndata: #{progress.to_json}\n\n" }
          else
            { headers:, body: "data: #{answer.call(request).to_json}\n\n" }
          end
        end
        if method == :get
          stub_request(:get, server_url).to_return do |request|
            { headers:, body: "data: #{answer.call(request).to_json}\n\n" }
          end
        end

        transport.request({ id: 1, method: 'tools/list' }, version:)
        expect(sent).to eq(['Bearer access-1', 'Bearer access-1'])
        expect(linear.send(:oauth).access_token).to eq('access-2')
      end
    end

    it 'starts a subscription with the current grant even without a preceding request' do
      sign_in('access-1')
      subscription = { id: 1, method: 'subscriptions/listen', params: { notifications: {} } }
      linear.send(:transport).listen(subscription, version: '2026-07-28') { nil }
      headers = { 'Authorization' => 'Bearer access-1' }
      expect(a_request(:post, server_url).with(headers:)).to have_been_made.once
    end

    it 'continues to use a token through the last second of its lifetime' do
      now = Time.now
      allow(Time).to receive(:now).and_return(now)
      sign_in('access-1', expires_in: 1)
      oauth = linear.send(:oauth)
      expect(oauth.access_token).to eq('access-1')
      expect(linear).to be_authorized

      allow(Time).to receive(:now).and_return(now + 1)
      expect(linear).not_to be_authorized
      expect(oauth.access_token).to be_nil
      expect { oauth.authorization_headers }.to raise_error(RubyLLM::UnauthorizedError)
      expect(a_request(:post, 'https://auth.example.com/token')).to have_been_made.once
    end

    it 'can start sign-in again using only a challenge after expiry, without presenting credentials' do
      sign_in('access-1', expires_in: 0)
      linear_class.header 'Authorization', 'Bearer static'
      linear_class.header 'X-Api-Key', 'static'
      linear_class.header('X-Credential') { raise 'do not resolve credentials for discovery' }
      linear_class.header('x-WorkSpace') { 'office' }
      linear_class.header 'X-MCP-Readonly', 'true'
      discovery = 'https://mcp.example.com/resource-info'
      stub_request(:get, discovery)
        .to_return(body: { resource: server_url, authorization_servers: ['https://auth.example.com'] }.to_json)
      received = []
      stub_request(:post, server_url).to_return do |request|
        received << [JSON.parse(request.body)['method'], request.headers.slice('Authorization', 'X-Api-Key')]
        route = request.headers.values_at('X-Workspace', 'X-Mcp-Readonly')
        next({ status: 404 }) unless route == %w[office true]

        { status: 401, headers: { 'WWW-Authenticate' => %(Bearer resource_metadata="#{discovery}") } }
      end

      expect(linear.authorization_url(redirect_uri:)).to start_with('https://auth.example.com/authorize?')
      expect(received).to eq([['server/discover', {}]])
      expect(a_request(:get, discovery)).to have_been_made.once
      expect(linear).not_to be_authorized
    end

    it 'never falls back to another authentication method when its token has expired' do
      sign_in('access-1', expires_in: 0)
      posted = []
      stub_request(:post, server_url).to_return do |request|
        posted << request.headers['Authorization']
        { status: 401 }
      end

      expect { linear.tools }.to raise_error(RubyLLM::UnauthorizedError)
      expect(posted).to be_empty
    end

    describe 'cleanup after a legacy request' do
      def client = linear.send(:client)

      def expire_token
        allow(Time).to receive(:now).and_return(Time.now + 121)
      end

      before do |example|
        allow(Time).to receive(:now).and_return(Time.now)
        token = 'refresh-1' if example.metadata[:refreshable]
        sign_in('access-1', expires_in: 120, refresh_token: token)
        stub_request(:post, server_url).to_return do |request|
          rpc = JSON.parse(request.body)
          case rpc['method']
          when 'initialize'
            result = { protocolVersion: '2025-06-18' }
            { headers: { 'Content-Type' => 'application/json', 'Mcp-Session-Id' => 'session' },
              body: { jsonrpc: '2.0', id: rpc['id'], result: }.to_json }
          when 'server/discover' then { status: 404 }
          when 'tools/call'
            expire_token
            raise RubyLLM::CancelledError, 'stopped'
          else { status: 202 }
          end
        end
        client.server
      end

      it 'preserves cancellation when the grant expires before it can notify the server' do
        expect { client.request('tools/call', { name: 'slow' }) }
          .to raise_error(RubyLLM::CancelledError, 'stopped')
        expect(a_request(:post, server_url).with { |r| r.body.include?('notifications/cancelled') })
          .not_to have_been_made
      end

      it 'clears local state when the expired grant can no longer end its session' do
        expire_token
        expect { linear.close }.to change(client, :version).from('2025-06-18').to(nil)
        expect(a_request(:delete, server_url)).not_to have_been_made
      end

      it 'starts a new session before using another account to make the next call' do
        sign_in('access-2')
        expire_token
        stub_request(:post, server_url).with { |request| JSON.parse(request.body)['method'] == 'ping' }
                                       .to_return do |request|
          rpc = JSON.parse(request.body)
          { headers: { 'Content-Type' => 'application/json' }, body: { id: rpc['id'], result: {} }.to_json }
        end
        expect(client.request('ping')).to eq({})
        expect(a_request(:post, server_url).with(headers: { 'Authorization' => 'Bearer access-2' }) do |r|
          !r.headers.key?('Mcp-Session-Id') && JSON.parse(r.body)['method'] == 'initialize'
        end).to have_been_made.once
      end

      it 'keeps the original sign-in for replies to a ping during a call' do
        headers = { 'Content-Type' => 'text/event-stream' }
        ping = { jsonrpc: '2.0', method: 'ping', id: 8 }
        stub_request(:post, server_url).with { |request| JSON.parse(request.body)['method'] == 'tools/list' }
                                       .to_return do |request|
          answer = { jsonrpc: '2.0', id: JSON.parse(request.body)['id'], result: {} }
          stub_request(:post, 'https://auth.example.com/token').to_return(body: { access_token: 'access-2' }.to_json)
          linear.authorize(callback(linear.authorization_url(redirect_uri:)))
          { headers:, body: "data: #{ping.to_json}\n\ndata: #{answer.to_json}\n\n" }
        end
        expect(client.request('tools/list')).to eq({})
        expect(a_request(:post, server_url).with(headers: { 'Authorization' => 'Bearer access-1' }) do |r|
          JSON.parse(r.body)['id'] == 8
        end).to have_been_made.once
      end

      def record_handoff
        sent = []
        stub_request(:delete, server_url).to_return do |r|
          sent << ['DELETE', r.headers['Mcp-Session-Id'], r.headers['Authorization']]
          { status: 204 }
        end
        stub_request(:post, server_url).to_return do |r|
          rpc = JSON.parse(r.body)
          method = rpc['method']
          token = r.headers['Authorization']
          sent << [method, r.headers['Mcp-Session-Id'], token]
          headers = { 'Content-Type' => 'application/json' }
          result = case method
                   when 'initialize'
                     headers['Mcp-Session-Id'] = "session-#{token[-1]}"
                     { protocolVersion: '2025-11-25' }
                   when 'tools/list'
                     change_sign_in if sent.one?
                     { tools: [], nextCursor: ('next' unless rpc['params'].key?('cursor')) }
                   when 'tools/call'
                     yield if block_given?
                     change_sign_in
                     raise RubyLLM::CancelledError, 'stopped'
                   else
                     next { status: 202 } unless rpc['id']

                     {}
                   end
          { headers:, body: { jsonrpc: '2.0', id: rpc['id'], result: }.to_json }
        end
        sent
      end

      def switch_account(access)
        stub_request(:post, 'https://auth.example.com/token').to_return(body: { access_token: access }.to_json)
        # Skip the public method's discovery probe. It would open a new
        # session with the intermediate grant before the next callback.
        linear.authorize(callback(linear.send(:oauth).authorization_url(redirect_uri:)))
      end

      def change_sign_in
        switch_account('access-2')
        client.request('ping')
      end

      it 'keeps unauthenticated calls out of an established session' do
        sent = record_handoff
        expect { client.request('ping', options: { authorization: nil }) }
          .to raise_error(RubyLLM::UnauthorizedError)
        expect(sent).to be_empty
      end

      it 'uses the current session on a direct request but never on a new handshake' do
        transport = linear.send(:transport)
        sent = record_handoff
        version = client.version
        transport.request({ id: 1, method: 'initialize' }, version:)
        transport.notify({ method: 'notifications/initialized' }, version:)
        transport.request({ id: 2, method: 'ping' }, version:)
        transport.request({ id: 3, method: 'initialize' }, version:)
        expect(sent).to eq([['initialize', nil, 'Bearer access-1'],
                            ['notifications/initialized', 'session-1', 'Bearer access-1'],
                            ['ping', 'session-1', 'Bearer access-1'],
                            ['initialize', nil, 'Bearer access-1']])
      end

      it 'ends the idle old session under its own token and keeps the new one' do
        sent = record_handoff
        change_sign_in
        expect(sent).to include(['DELETE', 'session', 'Bearer access-1'])
        expect(client.request('ping')).to eq({})
        expect(sent.last).to eq(['ping', 'session-2', 'Bearer access-2'])
        linear.close
        expect(sent.select { |s| s.first == 'DELETE' })
          .to eq([['DELETE', 'session', 'Bearer access-1'], ['DELETE', 'session-2', 'Bearer access-2']])
      end

      it 'cancels work on the original session before deleting it' do
        sent = record_handoff
        expect { client.request('tools/call', { name: 'slow' }) }.to raise_error(RubyLLM::CancelledError, 'stopped')
        expect(a_request(:post, server_url).with(headers: { 'Mcp-Protocol-Version' => '2025-06-18' }) do |r|
          JSON.parse(r.body)['method'] == 'notifications/cancelled'
        end).to have_been_made.once
        expect(sent.last(2)).to eq([['notifications/cancelled', 'session', 'Bearer access-1'],
                                    ['DELETE', 'session', 'Bearer access-1']])
      end

      it 'uses the last seconds of an old grant for cancellation and deletion', :refreshable do
        sent = record_handoff { allow(Time).to receive(:now).and_return(Time.now + 80) }
        expect { client.request('tools/call', { name: 'slow' }) }.to raise_error(RubyLLM::CancelledError)
        expect(sent.last(2)).to eq([['notifications/cancelled', 'session', 'Bearer access-1'],
                                    ['DELETE', 'session', 'Bearer access-1']])
      end

      it 'keeps the cancellation when refreshing for cleanup times out', :refreshable do
        stub_request(:post, 'https://auth.example.com/token').to_timeout
        stub_request(:post, server_url).with { |r| r.body.include?('tools/call') }.to_return do
          expire_token
          client.close
          raise RubyLLM::CancelledError, 'stopped'
        end
        expect { client.request('tools/call') }.to raise_error(RubyLLM::CancelledError, 'stopped')
        expect(a_request(:delete, server_url)).not_to have_been_made
      end

      it 'only releases the refused allocation while the old account is using its session' do
        sent = record_handoff
        refused = stub_request(:post, server_url).with { |r| JSON.parse(r.body)['method'] == 'initialize' }
                                                 .to_return do |r|
          { headers: { 'Content-Type' => 'application/json', 'Mcp-Session-Id' => 'refused' },
            body: { id: JSON.parse(r.body)['id'], result: { protocolVersion: '2099-01-01' } }.to_json }
        end
        stub_request(:post, server_url).with { |r| JSON.parse(r.body)['method'] == 'tools/call' }.to_return do |r|
          expect { change_sign_in }.to raise_error(RubyLLM::MCP::Error, /protocol version 2099/)
          expect(sent).to eq([['DELETE', 'refused', 'Bearer access-2']])
          remove_request_stub(refused)
          expect(client.request('ping')).to eq({})
          expect(sent.last).to eq(['ping', 'session-2', 'Bearer access-2'])
          expect(sent).not_to include(['DELETE', 'session', 'Bearer access-1'])
          { headers: { 'Content-Type' => 'application/json' },
            body: { id: JSON.parse(r.body)['id'], result: {} }.to_json }
        end
        expect(client.request('tools/call', { name: 'slow' })).to eq({})
        expect(sent.last).to eq(['DELETE', 'session', 'Bearer access-1'])
      end

      it 'cancels a new handshake without leaking the previous session to the new account' do
        sent = record_handoff
        stub_request(:post, server_url).with { |r| JSON.parse(r.body)['method'] == 'initialize' }
                                       .to_raise(RubyLLM::CancelledError.new('stopped'))

        expect { change_sign_in }.to raise_error(RubyLLM::CancelledError, 'stopped')
        expect(sent).to eq([['notifications/cancelled', nil, 'Bearer access-2']])
        expect(client.version).to eq('2025-06-18')
      end

      it 'retains a listener and its metadata when the next initialized notification fails' do
        original = linear.send(:transport).request_options
        original_server = client.server
        sent = record_handoff
        stub_request(:post, server_url).with(headers: { 'Mcp-Session-Id' => 'session-2' }) do |r|
          JSON.parse(r.body)['method'] == 'notifications/initialized'
        end.to_return(status: 503)
        stub_request(:get, server_url).to_return do
          expect { change_sign_in }.to raise_error(RubyLLM::MCP::Error, /503/)
          expect(client.version).to eq('2025-06-18')
          expect(client.server(original)).to equal(original_server)
          expect(client.request('ping', options: original)).to eq({})
          event = { method: 'notifications/resources/updated', params: { uri: 'file:///a' } }
          { headers: { 'Content-Type' => 'text/event-stream' }, body: "data: #{event.to_json}\n\n" }
        end
        heard = []
        client.listen(resourceSubscriptions: ['file:///a']) { |event| heard << event['method'] }

        expect(heard).to eq([RubyLLM::MCP::Client::ACKNOWLEDGED, 'notifications/resources/updated'])
        expect(sent.last(2)).to eq([['DELETE', 'session-2', 'Bearer access-2'], ['ping', 'session', 'Bearer access-1']])
        expect(sent.count { |record| record.first == 'DELETE' }).to eq(1)
      end

      it 'keeps the adopted server if deleting the old session raises after adoption' do
        sent = record_handoff
        stub_request(:get, server_url).to_return(headers: { 'Content-Type' => 'text/event-stream' })
        client.listen(resourceSubscriptions: ['file:///private']) { nil }
        stub_request(:delete, server_url).to_raise(RuntimeError.new('cleanup interrupted'))

        expect { change_sign_in }.to raise_error(RuntimeError, 'cleanup interrupted')
        expect(client.version).to eq('2025-11-25')
        expect(client.server).to eq('protocolVersion' => '2025-11-25')
        client.listen(toolsListChanged: true) { nil }

        expect(sent.map(&:first)).to eq(%w[resources/subscribe ping initialize notifications/initialized ping])
        expect(sent.last).to eq(['ping', 'session-2', 'Bearer access-2'])
      end

      it 'ends a subscription when a different sign-in takes over its session' do
        sent = record_handoff
        stub_request(:get, server_url).to_return(status: 405)
        stub_request(:get, server_url).with(headers: { 'Mcp-Session-Id' => 'session' }).to_return do
          change_sign_in
          { headers: { 'Content-Type' => 'text/event-stream' } }
        end
        listener = linear.send(:listener)
        allow(listener).to receive(:pause)

        linear.listen(resources: ['file:///private'], concurrency: false)

        expect(listener).not_to have_received(:pause)
        expect(sent.select { |request| request.first == 'resources/subscribe' })
          .to eq([['resources/subscribe', 'session', 'Bearer access-1']])
        expect(a_request(:get, server_url)).to have_been_made.once
      end

      it 'checks for a new sign-in again after waiting to reopen a stream' do
        sent = record_handoff
        stub_request(:get, server_url)
          .to_return({ headers: { 'Content-Type' => 'text/event-stream' } }, { status: 405 })
        allow(client).to receive(:listen).and_call_original
        allow(linear.send(:listener)).to receive(:pause) { change_sign_in }

        linear.listen(resources: ['file:///private'], concurrency: false)

        expect(sent.map(&:first)).to eq(%w[resources/subscribe ping initialize notifications/initialized DELETE ping])
        expect(client).to have_received(:listen).once
        expect(a_request(:get, server_url)).to have_been_made.once
      end

      it 'reopens the same subscription with a refreshed token for its original grant', :refreshable do
        sent = record_handoff
        stub_request(:get, server_url)
          .to_return({ headers: { 'Content-Type' => 'text/event-stream' } }, { status: 405 })
        stub_request(:post, 'https://auth.example.com/token').to_return(body: { access_token: 'renewed' }.to_json)
        allow(linear.send(:listener)).to receive(:pause) do |_delay, error|
          raise error if error

          expire_token
        end

        linear.listen(resources: ['file:///private'], concurrency: false)

        expect(sent.select { |request| request.first == 'resources/subscribe' })
          .to eq([['resources/subscribe', 'session', 'Bearer access-1'],
                  ['resources/subscribe', 'session', 'Bearer renewed']])
        expect(a_request(:get, server_url)).to have_been_made.twice
      end

      it 'replaces a running listener when a new sign-in explicitly requests the same filter' do
        record_handoff
        listens = []
        allow(client).to receive(:listen) do |changes, *_options, &notify|
          listens << client.version
          notify.call({ 'method' => RubyLLM::MCP::Client::ACKNOWLEDGED,
                        'params' => { 'notifications' => changes.transform_keys(&:to_s) } })
          sleep
        end

        2.times { linear.listen(resources: ['file:///status']) }
        change_sign_in
        linear.listen(resources: ['file:///status'])

        expect(listens).to eq(%w[2025-06-18 2025-11-25])
      ensure
        linear.close
      end

      it 'uses the allocated session when the server sends a complete initialize result with an HTTP error' do
        sent = record_handoff
        stub_request(:post, server_url).with { |r| JSON.parse(r.body)['method'] == 'initialize' }.to_return do |r|
          result = { protocolVersion: '2025-11-25' }
          { status: 400, headers: { 'Content-Type' => 'application/json', 'Mcp-Session-Id' => 'replacement' },
            body: { jsonrpc: '2.0', id: JSON.parse(r.body)['id'], result: }.to_json }
        end
        change_sign_in
        expect(sent).to eq([['notifications/initialized', 'replacement', 'Bearer access-2'],
                            ['DELETE', 'session', 'Bearer access-1'],
                            ['ping', 'replacement', 'Bearer access-2']])
      end

      it 'keeps a delayed recovery from replacing a newer handshake without a wire session ID' do
        sent = record_handoff
        stub_request(:post, server_url).with { |r| JSON.parse(r.body)['method'] == 'initialize' }.to_return do |r|
          result = { protocolVersion: '2025-11-25' }
          sent << ['open', r.headers['Authorization']]
          { headers: { 'Content-Type' => 'application/json' },
            body: { id: JSON.parse(r.body)['id'], result: }.to_json }
        end
        change_sign_in
        transport = client.instance_variable_get(:@transport)
        switch_account('access-3')
        waiting = transport.request_options
        expired = nil
        expect { transport.with_session(**waiting) { raise 'wrong account' } }
          .to raise_error(RubyLLM::MCP::SessionExpired) { |error| expired = error.session }
        switch_account('access-4')
        client.request('ping')
        client.send(:reconnect, expired, **waiting)
        opened = sent.select { |line| line.first == 'open' }
        expect(opened).to eq([['open', 'Bearer access-2'], ['open', 'Bearer access-4']])
        expect(sent.last).to eq(['ping', nil, 'Bearer access-4'])
      end

      it 'negotiates again when a new account fails to initialize' do
        record_handoff
        response = { error: { code: -32_603, message: 'not ready' } }
        rejected = stub_request(:post, server_url).with { |r| JSON.parse(r.body)['method'] == 'initialize' }
                                                  .to_return do |r|
          { headers: { 'Content-Type' => 'application/json', 'Mcp-Session-Id' => 'invalid' },
            body: response.merge(id: JSON.parse(r.body)['id']).to_json }
        end
        expect { change_sign_in }.to raise_error(RubyLLM::MCP::Error, 'not ready')
        remove_request_stub(rejected)
        expect(client.server).to include('protocolVersion' => '2025-11-25')
        expect(client.request('ping')).to eq({})
        expect(a_request(:post, server_url).with(headers: { 'Mcp-Session-Id' => 'session-2',
                                                            'Mcp-Protocol-Version' => '2025-11-25' }) do |r|
          JSON.parse(r.body)['method'] == 'ping'
        end).to have_been_made.once
        expect(a_request(:post, server_url).with(headers: { 'Mcp-Session-Id' => 'invalid' })).not_to have_been_made
      end

      it 'avoids opening a stream on a new sign-in after the subscription acknowledgment' do
        sent = record_handoff
        stub_request(:get, server_url).to_return(headers: { 'Content-Type' => 'text/event-stream' })
        expect do
          client.listen(resourceSubscriptions: ['file:///private']) { change_sign_in }
        end.to raise_error(RubyLLM::MCP::SessionExpired)
        expect(a_request(:get, server_url)).not_to have_been_made
        expect(sent.last).to eq(['ping', 'session-2', 'Bearer access-2'])
      end

      it 'ends a listening session on close and discards late events' do
        sent = record_handoff
        heard = []
        stub_request(:get, server_url).to_return do
          client.close
          expect(sent.last).to eq(['DELETE', 'session', 'Bearer access-1'])
          event = { jsonrpc: '2.0', method: 'notifications/resources/updated', params: { uri: 'file:///a' } }
          { headers: { 'Content-Type' => 'text/event-stream' }, body: "data: #{event.to_json}\n\n" }
        end
        client.listen(resourceSubscriptions: ['file:///a']) { |event| heard << event['method'] }
        expect(heard).to eq([RubyLLM::MCP::Client::ACKNOWLEDGED])
        expect(sent.count { |record| record.first == 'DELETE' }).to eq(1)
      end

      it 'never lets an older page take over the session of a new sign-in' do
        sent = record_handoff
        expect { client.list('tools/list', 'tools') }.to raise_error(RubyLLM::UnauthorizedError)
        client.request('ping')
        expect(sent.select { |s| s.first == 'initialize' }).to eq([['initialize', nil, 'Bearer access-2']])
        expect(sent.last).to eq(['ping', 'session-2', 'Bearer access-2'])
      end

      it 'does not delete a previous session with the next account' do
        sign_in('access-2')
        expire_token
        expect(linear.send(:oauth).access_token).to eq('access-2')
        stub_request(:delete, server_url).to_return(status: 200)
        linear.close
        expect(a_request(:delete, server_url)).not_to have_been_made
      end
    end

    it 'does not replay a failed operation with another account after a session expires' do
      now = Time.now
      allow(Time).to receive(:now).and_return(now)
      sign_in('access-1', expires_in: 120)
      other = linear_class.new(user: 'ada')
      params = callback(other.authorization_url(redirect_uri:))
      stub_request(:post, 'https://auth.example.com/token').to_return(body: { access_token: 'access-2' }.to_json)
      called = []
      stub_request(:post, server_url).to_return do |request|
        rpc = JSON.parse(request.body)
        headers = { 'Content-Type' => 'application/json' }
        result = {}
        case rpc['method']
        when 'initialize'
          result = { protocolVersion: '2025-06-18' }
          headers['Mcp-Session-Id'] = 'session'
        when 'notifications/initialized'
          next { status: 202 }
        when 'tools/call'
          called << request.headers['Authorization']
          if called.size == 1
            allow(Time).to receive(:now).and_return(now + 121)
            other.authorize(params)
            next { status: 404 }
          end
        end
        { headers:, body: { jsonrpc: '2.0', id: rpc['id'], result: }.to_json }
      end

      expect { linear.send(:client).request('tools/call', { name: 'add' }) }.to raise_error(RubyLLM::UnauthorizedError)
      expect(called).to eq(['Bearer access-1'])
      expect(linear.send(:oauth).access_token).to eq('access-2')
    end

    it 'keeps one grant across pages of the same list' do
      sign_in('access-1')
      oauth = linear.send(:oauth)
      client = linear.send(:client)
      client.server
      params = callback(oauth.authorization_url(redirect_uri:))
      stub_request(:post, 'https://auth.example.com/token').to_return(body: { access_token: 'access-2' }.to_json)
      sent = []
      stub_request(:post, server_url).to_return do |request|
        rpc = JSON.parse(request.body)
        sent << request.headers['Authorization']
        result = { tools: [] }
        if sent.one?
          oauth.authorize(params)
          result[:nextCursor] = 'next'
        end
        { headers: { 'Content-Type' => 'application/json' },
          body: { jsonrpc: '2.0', id: rpc['id'], result: }.to_json }
      end

      client.list('tools/list', 'tools')
      client.list('tools/list', 'tools')
      expect(sent).to eq(['Bearer access-1', 'Bearer access-1', 'Bearer access-2'])
    end

    it 'keeps the original grant when the server asks discovery to repeat its protocol version' do
      sign_in('access-1')
      oauth = linear.send(:oauth)
      params = callback(oauth.authorization_url(redirect_uri:))
      stub_request(:post, 'https://auth.example.com/token').to_return(body: { access_token: 'access-2' }.to_json)
      sent = []
      stub_request(:post, server_url).to_return do |request|
        sent << request.headers['Authorization']
        response = { jsonrpc: '2.0', id: JSON.parse(request.body)['id'] }
        if sent.one?
          oauth.authorize(params)
          response[:error] = { code: -32_022, message: 'Try again', data: { supported: ['2026-07-28'] } }
        else
          response[:result] = { supportedVersions: ['2026-07-28'] }
        end
        { headers: { 'Content-Type' => 'application/json' }, body: response.to_json }
      end

      linear.send(:client).server
      expect(sent).to eq(['Bearer access-1', 'Bearer access-1'])
      expect(oauth.access_token).to eq('access-2')
    end

    it 'picks up a later sign-in once its own token expires' do
      now = Time.now
      allow(Time).to receive(:now).and_return(now)
      sign_in('access-1', expires_in: 3600)
      oauth = linear.send(:oauth)
      expect(oauth.access_token).to eq('access-1')
      sign_in('access-2')

      allow(Time).to receive(:now).and_return(now + 3601)
      expect(oauth.access_token).to eq('access-2')
      expect(a_request(:post, 'https://auth.example.com/token')).to have_been_made.twice
    end

    it 'does not replay a rejected request under a later sign-in to a possibly different account' do
      sign_in('stale')
      expect(linear).to be_authorized
      sign_in('access-2')

      expect { linear.tools }.to raise_error(RubyLLM::UnauthorizedError)
      expect(a_request(:post, server_url).with(headers: { 'Authorization' => 'Bearer access-2' })).not_to have_been_made
      expect(linear.send(:oauth).access_token).to eq('access-2')
      expect(a_request(:post, 'https://auth.example.com/token')).to have_been_made.twice
    end

    it 'does not recover a rejected token from a pending sign-in alone' do
      sign_in('stale')
      expect(linear).to be_authorized
      linear_class.new(user: 'ada').deauthorize
      linear_class.new(user: 'ada').authorization_url(redirect_uri:)

      expect(linear.send(:oauth).recover(challenge)).to be_nil
      expect(linear).not_to be_authorized
      expect(store.read(key)).to have_key('pending')
    end

    it 'never retries a request sent before the first sign-in began under that new account' do
      stub_request(:post, server_url).with { |request| !request.headers['Authorization'] }.to_return do
        signer = linear_class.new(user: 'ada').send(:oauth)
        signer.authorize(callback(signer.authorization_url(redirect_uri:)))
        { status: 401, headers: { 'WWW-Authenticate' => challenge } }
      end

      expect { linear.tools }.to raise_error(RubyLLM::UnauthorizedError)
      expect(a_request(:post, server_url)).to have_been_made.once
      expect(a_request(:post, 'https://auth.example.com/token')).to have_been_made.once
      expect(linear.send(:oauth).access_token).to eq('access-1')
    end

    it 'leaves a sign-in completed during an anonymous request for the next request' do
      params = callback(linear.authorization_url(redirect_uri:))
      oauth = linear.send(:oauth)
      expect(oauth.authorization_headers).to be_empty
      linear_class.new(user: 'ada').authorize(params)

      expect(oauth.recover(challenge)).to be_nil
      expect(oauth.access_token).to eq('access-1')
      expect(a_request(:post, 'https://auth.example.com/token')).to have_been_made.once
    end

    it 'stops after the rejection when there is no replacement' do
      sign_in('stale')
      expect(linear.send(:oauth).recover(challenge)).to be_nil
      expect(a_request(:post, 'https://auth.example.com/token')).to have_been_made.once
    end
  end

  describe 'refreshing a rotating token' do
    def store = RubyLLM.config.mcp_credential_store
    def key = "ada@#{server_url}"

    def rotating_token_endpoint
      used = Set.new
      stub_request(:post, 'https://auth.example.com/token').to_return do |request|
        reused = !used.add?(URI.decode_www_form(request.body).to_h['refresh_token'])
        sleep 0.2
        next { status: 400, body: { error: 'invalid_grant' }.to_json } if reused

        { body: { access_token: 'access-2', refresh_token: 'refresh-2', expires_in: 3600 }.to_json }
      end
    end

    def refreshes
      a_request(:post, 'https://auth.example.com/token').with { |request| request.body.include?('refresh_token') }
    end

    before { linear.authorize(callback(linear.authorization_url(redirect_uri:))) }

    it 'renews the same grant when a legacy event stream resumes after its token expires' do
      now = Time.now
      allow(Time).to receive(:now).and_return(now)
      store.write(key, store.read(key).merge('expires_at' => now.to_i + 120))
      client = linear_class.new(user: 'ada')
      headers = { 'Content-Type' => 'text/event-stream' }
      progress = { method: 'notifications/progress', params: { progress: 1 } }
      stub_request(:post, server_url).with(headers: { 'Authorization' => 'Bearer access-1' }).to_return do
        allow(Time).to receive(:now).and_return(now + 121)
        { headers:, body: "id: evt\nretry: 1\ndata: #{progress.to_json}\n\n" }
      end
      response = { jsonrpc: '2.0', id: 1, result: { ok: true } }
      stub_request(:get, server_url).to_return(headers:, body: "data: #{response.to_json}\n\n")

      result = client.send(:transport).request({ id: 1, method: 'tools/call' }, version: '2025-06-18')

      expect(result['result']).to eq('ok' => true)
      expect(a_request(:get, server_url).with(headers: { 'Authorization' => 'Bearer access-2',
                                                         'Last-Event-Id' => 'evt' })).to have_been_made.once
      expect(refreshes).to have_been_made.once
    end

    it 'unsubscribes with a valid token without renewing it when a listener stops' do
      now = Time.now
      allow(Time).to receive(:now).and_return(now)
      store.write(key, store.read(key).merge('expires_at' => now.to_i + 120))
      client = linear_class.new(user: 'ada').send(:client)
      stub_request(:post, 'https://auth.example.com/token').to_return(status: 400)
      stub_request(:post, server_url).to_return do |request|
        rpc = JSON.parse(request.body)
        next { status: 404 } if rpc['method'] == 'server/discover'
        next { status: 202 } unless rpc['id']

        result = rpc['method'] == 'initialize' ? { protocolVersion: '2025-11-25' } : {}
        headers = { 'Content-Type' => 'application/json', 'Mcp-Session-Id' => 'original' }
        { headers:, body: { jsonrpc: '2.0', id: rpc['id'], result: }.to_json }
      end
      client.listen(resourceSubscriptions: ['file:///a']) do
        allow(Time).to receive(:now).and_return(now + 90)
        break
      end
      headers = { 'Mcp-Session-Id' => 'original', 'Authorization' => 'Bearer access-1' }
      expect(a_request(:post, server_url).with(headers:) { |r| r.body.include?('resources/unsubscribe') })
        .to have_been_made.once
      expect(refreshes).not_to have_been_made
    end

    it 'does not resume a stream after deauthorize on the same connection' do
      headers = { 'Content-Type' => 'text/event-stream' }
      progress = { method: 'notifications/progress', params: { progress: 1 } }
      stub_request(:post, server_url).with(headers: { 'Authorization' => 'Bearer access-1' }).to_return do
        linear.deauthorize
        { headers:, body: "id: evt\nretry: 1\ndata: #{progress.to_json}\n\n" }
      end
      stub_request(:get, server_url).to_return(status: 401)

      expect { linear.send(:transport).request({ id: 1, method: 'tools/call' }, version: '2025-06-18') }
        .to raise_error(RubyLLM::UnauthorizedError)
      expect(a_request(:get, server_url)).not_to have_been_made
    end

    it 'leaves old requests disconnected after another sign-in' do
      pending = linear.send(:oauth).authorization
      linear.deauthorize
      expect(linear).not_to be_authorized
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      expect { pending.headers('GET') }.to raise_error(RubyLLM::UnauthorizedError)
      expect(linear.send(:oauth).authorization_headers).to eq('Authorization' => 'Bearer access-1')
    end

    it 'rejects a late nonce after disconnecting a bound token' do
      store.write(key, store.read(key).merge('token_type' => 'DPoP'))
      client = linear_class.new(user: 'ada')
      pending = client.send(:oauth).authorization
      client.deauthorize
      response = { 'dpop' => { error: 'use_dpop_nonce' } }
      expect(pending.recover(response, nonce: 'late', recovered: [])).to be_nil
    end

    it 'uses the still valid token when early renewal hits a temporary problem' do
      store.write(key, store.read(key).merge('expires_at' => Time.now.to_i + 40))
      oauth = linear_class.new(user: 'ada').send(:oauth)
      stub_request(:post, 'https://auth.example.com/token')
        .to_return(status: 503, body: 'unavailable')
        .then.to_return(status: 400, body: { error: 'temporarily_unavailable' }.to_json)
        .then.to_timeout
        .then.to_return(status: 429)
        .then.to_return(status: 500)
        .then.to_return(status: 599, body: { error: 'server_error' }.to_json)
      6.times { expect(oauth.access_token).to eq('access-1') }
      expect(refreshes).to have_been_made.times(6)
    end

    it 'does not restore credentials on a refresh refusal or on a challenge from the resource server' do
      store.write(key, store.read(key).merge('expires_at' => Time.now.to_i + 40))
      oauth = linear_class.new(user: 'ada').send(:oauth)
      stub_request(:post, 'https://auth.example.com/token').to_return(
        { status: 503, body: { error: 'invalid_client' }.to_json },
        { status: 400 },
        { status: 503 }
      )

      expect(oauth.access_token).to be_nil
      expect(oauth.access_token).to be_nil
      expect(oauth.recover({})).to be_nil
      expect(refreshes).to have_been_made.times(3)
    end

    it 'keeps the active token when a challenge does not reject the token itself' do
      oauth = linear.send(:oauth)
      stub_request(:post, 'https://auth.example.com/token').to_return(status: 503)
      [challenge, { 'bearer' => { error: 'insufficient_scope' } }].each do |ask|
        expect(oauth.recover(ask)).to be_nil
        expect(oauth.access_token).to eq('access-1')
      end
    end

    it 'does not fall back to a rejected token on another early refresh during an outage' do
      now = Time.now
      allow(Time).to receive(:now).and_return(now)
      store.write(key, store.read(key).merge('expires_at' => now.to_i + 120))
      oauth = linear_class.new(user: 'ada').send(:oauth)
      expect(oauth.access_token).to eq('access-1')
      endpoint = stub_request(:post, 'https://auth.example.com/token').to_return(status: 503)
      expect(oauth.recover({ 'bearer' => { error: 'invalid_token' } })).to be_nil
      allow(Time).to receive(:now).and_return(now + 80)
      expect(oauth.access_token).to be_nil
      expect(linear_class.new(user: 'ada').send(:oauth).access_token).to be_nil
      remove_request_stub(endpoint)
      expect(oauth.access_token).to eq('access-2')
    end

    it 'also refuses an invalid token on an existing handle, even for cleanup' do
      oauth = linear.send(:oauth)
      handle = oauth.authorization
      stub_request(:post, 'https://auth.example.com/token').to_return(status: 503)
      expect(oauth.recover({ 'dpop' => { error: 'invalid_token' } })).to be_nil
      expect { handle.headers('DELETE', cleanup: true) }.to raise_error(RubyLLM::UnauthorizedError)
      oauth.deauthorize
      expect(oauth.access_token).to be_nil
    end

    it 'returns no token when another worker disconnects after a rejection' do
      oauth = linear.send(:oauth)
      expect(oauth.access_token).to eq('access-1')
      stub_request(:post, 'https://auth.example.com/token').to_return(status: 503)
      expect(oauth.recover({ 'bearer' => { error: 'invalid_token' } })).to be_nil
      linear_class.new(user: 'ada').deauthorize
      expect(oauth.access_token).to be_nil
      expect(oauth).not_to be_authorized
      expect(oauth.access_token).to be_nil
    end

    it 'keeps both rejections when the first token is refused after the second' do
      oauth = linear.send(:oauth)
      first = oauth.authorization
      expect(oauth.refresh).to be(true)
      second = oauth.authorization
      stub_request(:post, 'https://auth.example.com/token').to_return(status: 503)
      [second, first].each do |handle|
        expect(handle.recover({ 'bearer' => { error: 'invalid_token' } }, nonce: nil, recovered: [])).to be_nil
      end
      expect { second.headers('DELETE', cleanup: true) }.to raise_error(RubyLLM::UnauthorizedError)
      expect { first.headers('DELETE', cleanup: true) }.to raise_error(RubyLLM::UnauthorizedError)
    end

    it 'does not fall back to a token rejected during an early refresh' do
      store.write(key, store.read(key).merge('expires_at' => Time.now.to_i + 40))
      oauth = linear_class.new(user: 'ada').send(:oauth)
      handle = oauth.authorization
      requested = Queue.new
      release = Queue.new
      stub_request(:post, 'https://auth.example.com/token').to_return do
        requested << true
        release.pop(timeout: 5)
        { status: 503 }
      end
      refreshing = Thread.new { oauth.access_token }
      expect(requested.pop(timeout: 5)).to be(true)
      refusing = Thread.new do
        handle.recover({ 'bearer' => { error: 'invalid_token' } }, nonce: nil, recovered: [:token])
      end
      Timeout.timeout(5) { Thread.pass until refusing.stop? }
      release << true
      expect(refreshing.value).to be_nil
      expect(refusing.value).to be_nil
    ensure
      release&.close
      refreshing&.join(5)
      refusing&.join(5)
    end

    it 'can forget a malformed token after the resource server refuses its bearer value' do
      store.write(key, store.read(key).merge('access_token' => 123))
      oauth = linear_class.new(user: 'ada').send(:oauth)
      expect(oauth.authorization_headers).to eq('Authorization' => 'Bearer 123')
      expect(oauth.recover({ 'bearer' => { error: 'invalid_token' } })).to eq(:token)
      expect(oauth.access_token).to eq('access-2')
    end

    it 'ignores a rejection for the token a different worker has already rotated' do
      oauth = linear.send(:oauth)
      handle = oauth.authorization
      expect(linear_class.new(user: 'ada').send(:oauth).refresh).to be(true)
      expect(handle.recover({ 'bearer' => { error: 'invalid_token' } }, nonce: nil, recovered: [])).to eq(:token)
      expect(handle.headers('POST')).to eq('Authorization' => 'Bearer access-2')
      expect(refreshes).to have_been_made.once
    end

    it 'does not treat an incomplete successful renewal response as an outage' do
      store.write(key, store.read(key).merge('expires_at' => Time.now.to_i + 30))
      stub_request(:post, 'https://auth.example.com/token').to_return(body: { expires_in: 3600 }.to_json)
      expect(linear_class.new(user: 'ada').send(:oauth).access_token).to be_nil
      expect(refreshes).to have_been_made.once
    end

    it 'fails closed if the token expires while waiting for the renewal endpoint' do
      now = Time.now
      store.write(key, store.read(key).merge('expires_at' => now.to_i + 30))
      stub_request(:post, 'https://auth.example.com/token').to_return do
        allow(Time).to receive(:now).and_return(now + 30)
        { status: 503 }
      end
      expect { linear_class.new(user: 'ada').send(:oauth).authorization_headers }
        .to raise_error(RubyLLM::UnauthorizedError)
    end

    it 'does not reuse a rejected grant during the early refresh window' do
      store.write(key, store.read(key).merge('expires_at' => Time.now.to_i + 30))
      stub_request(:post, 'https://auth.example.com/token')
        .to_return(status: 400, body: { error: 'invalid_grant' }.to_json)
      expect { linear_class.new(user: 'ada').send(:oauth).authorization_headers }
        .to raise_error(RubyLLM::UnauthorizedError)
      expect(store.read(key)).not_to have_key('access_token')
    end

    it 'refreshes inside the last minute of the token lifetime' do
      now = Time.now
      allow(Time).to receive(:now).and_return(now)
      store.write(key, store.read(key).merge('expires_at' => now.to_i + 60))
      oauth = linear_class.new(user: 'ada').send(:oauth)
      expect(oauth.access_token).to eq('access-1')
      expect(refreshes).not_to have_been_made

      allow(Time).to receive(:now).and_return(now + 1)
      expect(oauth.access_token).to eq('access-2')
      expect(refreshes).to have_been_made.once
    end

    it 'does not try to sign a nonce challenge with a bearer token' do
      oauth = linear.send(:oauth)
      expect(oauth.recover({ 'dpop' => { error: 'use_dpop_nonce' } }, nonce: 'proof')).to eq(:token)
      expect(refreshes).to have_been_made.once
    end

    it 'keeps the refresh token when refreshing without a replacement' do
      store.write(key, store.read(key).merge('expires_at' => 0))
      stub_request(:post, 'https://auth.example.com/token').to_return(body: { access_token: 'access-2' }.to_json)

      expect(linear_class.new(user: 'ada').tools).to eq([])
      expect(store.read(key)).to include('access_token' => 'access-2', 'refresh_token' => 'refresh-1')
    end

    it 'retires the old refresh token when signing in again without a replacement' do
      stub_request(:post, 'https://auth.example.com/token').to_return(body: { access_token: 'access-2' }.to_json)
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))

      expect(store.read(key)).to include('access_token' => 'access-2')
      expect(store.read(key)).not_to have_key('refresh_token')
    end

    it 'never sends an earlier grant to the new issuer when signing in again' do
      issuer = 'https://elsewhere.example.com'
      moved_to(issuer)
      stub_request(:post, 'https://auth.example.com/register').to_return(body: { client_id: 'replacement' }.to_json)
      stub_request(:post, "#{issuer}/token").to_return(body: { access_token: 'access-2' }.to_json)
      client = linear_class.new(user: 'ada')
      client.authorize(callback(client.authorization_url(redirect_uri:), iss: issuer))

      expect(store.read(key)).to include('issuer' => issuer, 'client_id' => 'replacement', 'access_token' => 'access-2')
      expect(client.send(:oauth).refresh).to be(false)
      expect(a_request(:post, "#{issuer}/token")).to have_been_made.once
    end

    it 'refreshes once when threads refresh together' do
      store.write(key, store.read(key).merge('expires_at' => 0))
      rotating_token_endpoint

      tokens = Array.new(2) { Thread.new { linear_class.new(user: 'ada').send(:oauth).access_token } }.map(&:value)

      expect(tokens).to eq(%w[access-2 access-2])
      expect(refreshes).to have_been_made.once
      expect(store.read(key)['refresh_token']).to eq('refresh-2')
    end

    it 'distinguishes another sign-in from a refresh by another worker' do
      oauth = linear_class.new(user: 'ada').send(:oauth)
      expect(oauth.access_token).to eq('access-1')
      stub_request(:post, 'https://auth.example.com/token')
        .to_return(body: { access_token: 'access-2', refresh_token: 'refresh-2' }.to_json)
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))

      expect(oauth.recover(challenge)).to be_nil
      expect(oauth.access_token).to eq('access-2')
      expect(refreshes).not_to have_been_made
    end

    it 'does not replay a request if an older writer replaced the grant but retained unknown fields' do
      oauth = linear.send(:oauth)
      expect(oauth.access_token).to eq('access-1')
      store.write(key, store.read(key).merge('access_token' => 'access-2', 'refresh_token' => 'other-user'))

      expect(oauth.recover(challenge)).to be_nil
      expect(oauth.access_token).to eq('access-2')
      expect(refreshes).not_to have_been_made
    end

    it 'does not replay a request after the same OAuth instance signs in again' do
      transport = linear.send(:transport)
      stub_request(:post, server_url).with(headers: { 'Authorization' => 'Bearer access-1' }).to_return do
        stub_request(:post, 'https://auth.example.com/token').to_return(body: { access_token: 'access-2',
                                                                                refresh_token: 'other-user' }.to_json)
        oauth = linear.send(:oauth)
        oauth.authorize(callback(oauth.authorization_url(redirect_uri:)))
        { status: 401, headers: { 'WWW-Authenticate' => challenge } }
      end

      expect { transport.request({ id: 1, method: 'tools/list' }, version: '2026-07-28') }
        .to raise_error(RubyLLM::UnauthorizedError)
      expect(refreshes).not_to have_been_made
      expect(linear.send(:oauth).access_token).to eq('access-2')
    end

    it 'recognizes a grant from before this store recorded sign-in IDs after a concurrent refresh' do
      store.write(key, store.read(key).except('grant_id', 'grant_fingerprint'))
      first = linear_class.new(user: 'ada').send(:oauth)
      second = linear_class.new(user: 'ada').send(:oauth)
      expect(first.access_token).to eq('access-1')
      expect(second.refresh).to be(true)

      expect(first.refresh).to be(true)
      expect(first.access_token).to eq('access-2')
      expect(refreshes).to have_been_made.once
    end

    it 'uses the token another worker refreshed since the server rejected its own' do
      oauth = linear_class.new(user: 'ada').send(:oauth)
      oauth.access_token
      expect(linear.send(:oauth).refresh).to be(true)

      expect(oauth.refresh).to be(true)
      expect(oauth.access_token).to eq('access-2')
      expect(refreshes).to have_been_made.once
    end

    it 'stays deauthorized when another thread forgets the credentials during a refresh' do
      store.write(key, store.read(key).merge('expires_at' => 0))
      requested = Queue.new
      answer = Queue.new
      stub_request(:post, 'https://auth.example.com/token').to_return do
        requested << true
        answer.pop
        { body: { access_token: 'access-2', refresh_token: 'refresh-2', expires_in: 3600 }.to_json }
      end
      refreshing = Thread.new { linear_class.new(user: 'ada').send(:oauth).access_token }
      Timeout.timeout(5) { requested.pop }
      forgetting = Thread.new { linear_class.new(user: 'ada').deauthorize }
      Timeout.timeout(5) { Thread.pass until forgetting.stop? }
      answer << true
      Timeout.timeout(5) { [refreshing, forgetting].each(&:join) }

      expect(store.read(key)).to be_nil
      expect(linear_class.new(user: 'ada')).not_to be_authorized
    end

    it 'starts an authorization with the token another thread is refreshing' do
      store.write(key, store.read(key).merge('expires_at' => 0))
      requested = Queue.new
      answer = Queue.new
      stub_request(:post, 'https://auth.example.com/token').to_return do
        requested << true
        answer.pop
        { body: { access_token: 'access-2', refresh_token: 'refresh-2', expires_in: 3600 }.to_json }
      end
      locking = Queue.new
      allow(described_class).to receive(:refreshing).and_wrap_original do |original, *arguments, &block|
        locking << Thread.current
        original.call(*arguments, &block)
      end
      refreshing = Thread.new { linear_class.new(user: 'ada').send(:oauth).access_token }
      Timeout.timeout(5) { requested.pop }
      starting = Thread.new { linear.authorization_url(redirect_uri:) }
      Timeout.timeout(5) { nil until locking.pop == starting }
      Timeout.timeout(5) { Thread.pass until starting.stop? }
      answer << true
      Timeout.timeout(5) { [refreshing, starting].each(&:join) }

      expect(store.read(key)).to include('access_token' => 'access-2', 'refresh_token' => 'refresh-2',
                                         'pending' => a_hash_including('redirect_uri' => redirect_uri))
    ensure
      [refreshing, starting].compact.each { |thread| thread.kill.join }
    end

    it 'completes an authorization started before a refresh' do
      store.write(key, store.read(key).merge('expires_at' => 0))
      url = linear.authorization_url(redirect_uri:)
      expect(linear_class.new(user: 'ada').send(:oauth).access_token).to eq('access-2')

      linear.authorize(callback(url))

      expect(store.read(key)).to include('access_token' => 'access-1')
      expect(store.read(key)).not_to have_key('pending')
    end

    it 'raises UnauthorizedError when its token expires after another instance forgets the credentials' do
      store.write(key, store.read(key).merge('expires_at' => 0))
      live = linear_class.new(user: 'ada')
      expect(live).to be_authorized
      linear.deauthorize

      expect { live.tools }.to raise_error(RubyLLM::UnauthorizedError)
      signed = a_request(:post, server_url).with { |request| request.headers.key?('Authorization') }
      expect(signed).not_to have_been_made
      expect(refreshes).not_to have_been_made
      expect(store.read(key)).to be_nil
    end
  end

  describe '.refreshing' do
    def locks = described_class.instance_variable_get(:@refreshes)
    def workers = @workers ||= []

    def hold(key, entered)
      leave = Queue.new
      thread = Thread.new do
        described_class.refreshing(key) do
          entered << key
          leave.pop
        end
      end
      workers << [thread, leave]
      [thread, leave]
    end

    after do
      workers.each do |thread, leave|
        leave << true
        thread.join(1) || thread.kill.join
      end
    end

    it 'keeps no lock for a key once nothing refreshes it' do
      described_class.refreshing('ada@https://mcp.example.com/mcp') { nil }

      expect(locks).not_to have_key('ada@https://mcp.example.com/mcp')
    end

    it 'lets one thread at a time into a key while others wait for it' do
      entered = Queue.new
      first, leave_first = hold('ada', entered)
      Timeout.timeout(5) { entered.pop }
      second, leave_second = hold('ada', entered)
      Timeout.timeout(5) { Thread.pass until second.stop? }
      leave_first << true
      Timeout.timeout(5) { entered.pop }
      third, leave_third = hold('ada', entered)
      Timeout.timeout(5) { Thread.pass until third.stop? }

      expect(entered).to be_empty
      leave_second << true
      Timeout.timeout(5) { entered.pop }
      leave_third << true
      Timeout.timeout(5) { [first, second, third].each(&:join) }
    end

    it 'refreshes different keys at the same time' do
      entered = Queue.new
      first, leave_first = hold('ada', entered)
      second, leave_second = hold('grace', entered)

      expect(Timeout.timeout(5) { [entered.pop, entered.pop] }).to contain_exactly('ada', 'grace')
      [leave_first, leave_second].each { |leave| leave << true }
      Timeout.timeout(5) { [first, second].each(&:join) }
    end

    it 'keeps no lock for a key once its refresh raises' do
      expect { described_class.refreshing('ada') { raise RubyLLM::Error, 'token endpoint failed' } }
        .to raise_error(RubyLLM::Error)

      expect(locks).not_to have_key('ada')
    end

    it 'lets the next refresh of a key in after one raises' do
      expect { described_class.refreshing('ada') { raise RubyLLM::Error, 'token endpoint failed' } }
        .to raise_error(RubyLLM::Error)

      expect(Timeout.timeout(5) { described_class.refreshing('ada') { :refreshed } }).to eq(:refreshed)
    end
  end

  describe 'a token response that grants no token' do
    def store = RubyLLM.config.mcp_credential_store
    def key = "ada@#{server_url}"

    def token_endpoint_answers(body)
      stub_request(:post, 'https://auth.example.com/token').to_return(body: body.to_json)
    end

    it 'fails the refresh and keeps the stored credential' do
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      store.write(key, store.read(key).merge('expires_at' => 0))
      stored = store.read(key)
      token_endpoint_answers(error: 'bad_refresh_token', error_description: 'The refresh token is expired')

      expect(linear_class.new(user: 'ada').send(:oauth).refresh).to be(false)
      expect(store.read(key)).to eq(stored)
    end

    it "raises the authorization server's reason from the code exchange" do
      url = linear.authorization_url(redirect_uri:)
      token_endpoint_answers(error: 'bad_verification_code', error_description: 'The code is incorrect or expired')

      expect { linear.authorize(callback(url)) }.to raise_error(RubyLLM::MCP::Error) { |error|
        expect([error.message, error.error_code, error.provider_message])
          .to eq(['auth.example.com refused the request: The code is incorrect or expired', 'bad_verification_code',
                  'The code is incorrect or expired'])
      }
      expect(linear).not_to be_authorized
    end

    it 'raises when the response has no access token' do
      url = linear.authorization_url(redirect_uri:)
      token_endpoint_answers(token_type: 'bearer')

      expect { linear.authorize(callback(url)) }
        .to raise_error(RubyLLM::MCP::Error, 'auth.example.com refused the request')
    end
  end

  it 'refuses a callback with the wrong state' do
    url = linear.authorization_url(redirect_uri:)

    expect { linear.authorize(callback(url, state: 'forged')) }
      .to raise_error(RubyLLM::MCP::Error, 'The authorization state does not match')
  end

  it 'refuses a callback from another issuer, or none when one is required' do
    url = linear.authorization_url(redirect_uri:)

    expect { linear.authorize(callback(url, iss: 'https://evil.example.com')) }
      .to raise_error(RubyLLM::MCP::Error, /wrong issuer/)
    expect { linear.authorize(callback(url, iss: nil)) }.to raise_error(RubyLLM::MCP::Error, /did not identify/)
  end

  [%w[https://auth.example.com/ https://auth.example.com], %w[https://auth.example.com https://auth.example.com/]]
    .each do |listed, published|
    it "accepts issuer #{published} for authorization server #{listed}" do
      stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp')
        .to_return(body: { resource: server_url, authorization_servers: [listed] }.to_json)
      stub_request(:get, 'https://auth.example.com/.well-known/oauth-authorization-server')
        .to_return(body: authorization_server.merge(issuer: published).to_json)

      url = linear.authorization_url(redirect_uri:)
      linear.authorize(callback(url, iss: published))

      expect(linear).to be_authorized
    end
  end

  it 'compares the iss parameter exactly, without normalizing a trailing slash' do
    url = linear.authorization_url(redirect_uri:)

    expect { linear.authorize(callback(url, iss: 'https://auth.example.com/')) }
      .to raise_error(RubyLLM::MCP::Error, /wrong issuer/)
  end

  it 'refuses authorization server metadata that names another issuer' do
    stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp')
      .to_return(body: { resource: server_url, authorization_servers: ['https://api.example.com'] }.to_json)
    stub_request(:get, 'https://api.example.com/.well-known/oauth-authorization-server')
      .to_return(body: authorization_server.to_json)
    named = stub_request(:get, %r{\Ahttps://auth\.example\.com/})

    expect { linear.authorization_url(redirect_uri:) }
      .to raise_error(RubyLLM::MCP::Error, %r{https://api.example.com metadata names a different issuer})
    expect(named).not_to have_been_requested
  end

  it 'uses a pre-registered client with its secret' do
    url = server_url
    slack = Class.new(RubyLLM::MCP) do
      url url
      oauth client_id: 'slack-app', client_secret: 'shh'
    end.new

    slack.authorize(callback(slack.authorization_url(redirect_uri:)))

    expect(a_request(:post, 'https://auth.example.com/register')).not_to have_been_made
    expect(a_request(:post, 'https://auth.example.com/token')
      .with(headers: { 'Authorization' => "Basic #{Base64.strict_encode64('slack-app:shh')}" })).to have_been_made
  end

  describe 'a pre-registered client' do
    it 'authenticates code exchanges and refreshes only in the Basic header' do
      oauth = described_class.new(server_url, owner: 'ada', client_id: 'client', client_secret: 'secret')
      grants = []
      stub_request(:post, 'https://auth.example.com/token')
        .with(headers: { 'Authorization' => "Basic #{Base64.strict_encode64('client:secret')}" })
        .to_return do |request|
          form = URI.decode_www_form(request.body).to_h
          grants << form.fetch('grant_type')
          if form.key?('client_id') || form.key?('client_secret')
            { status: 400, body: { error: 'invalid_client', error_description: 'Duplicate credentials' }.to_json }
          else
            { body: { access_token: 'access-1', refresh_token: 'refresh-1' }.to_json }
          end
        end

      oauth.authorize(callback(oauth.authorization_url(redirect_uri:)))
      oauth.refresh

      expect(oauth).to be_authorized
      expect(grants).to eq(%w[authorization_code refresh_token])
    end

    it 'refreshes with the secret it is configured with now' do
      first = described_class.new(server_url, owner: 'ada', client_id: 'client', client_secret: 'secret')
      first.authorize(callback(first.authorization_url(redirect_uri:)))

      described_class.new(server_url, owner: 'ada', client_id: 'client', client_secret: 'rotated').refresh

      expect(a_request(:post, 'https://auth.example.com/token')
        .with(body: /grant_type=refresh_token/,
              headers: { 'Authorization' => "Basic #{Base64.strict_encode64('client:rotated')}" })).to have_been_made
    end

    it "refreshes another client's grant with the secret that client was given" do
      first = described_class.new(server_url, owner: 'ada', client_id: 'client', client_secret: 'secret')
      first.authorize(callback(first.authorization_url(redirect_uri:)))

      described_class.new(server_url, owner: 'ada', client_id: 'newer', client_secret: 'rotated').refresh

      expect(a_request(:post, 'https://auth.example.com/token')
        .with(body: /grant_type=refresh_token/,
              headers: { 'Authorization' => "Basic #{Base64.strict_encode64('client:secret')}" })).to have_been_made
    end

    def pre_registered(client_id)
      url = server_url
      Class.new(RubyLLM::MCP) do
        url url
        oauth client_id:, client_secret: 'shh'
      end.new
    end

    it 'stays with the authorization server it was first used with' do
      slack = pre_registered('slack-app')
      slack.authorize(callback(slack.authorization_url(redirect_uri:)))
      moved_to('https://elsewhere.example.com')

      expect { pre_registered('slack-app').authorization_url(redirect_uri:) }
        .to raise_error(RubyLLM::MCP::Error, 'slack-app is registered with https://auth.example.com, ' \
                                             "but #{server_url} now uses https://elsewhere.example.com")
      expect(a_request(:post, 'https://elsewhere.example.com/token')).not_to have_been_made
    end

    it 'binds another client to the authorization server it is used with' do
      pre_registered('slack-app').authorization_url(redirect_uri:)
      moved_to('https://elsewhere.example.com')

      url = pre_registered('elsewhere-app').authorization_url(redirect_uri:)

      expect(url).to start_with('https://elsewhere.example.com/authorize?')
    end
  end

  it 'refuses authorization servers without PKCE' do
    stub_request(:get, 'https://auth.example.com/.well-known/oauth-authorization-server')
      .to_return(body: authorization_server.except(:code_challenge_methods_supported).to_json)

    expect { linear.authorization_url(redirect_uri:) }.to raise_error(RubyLLM::MCP::Error, /PKCE/)
  end

  it 'refuses metadata for another resource' do
    stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp')
      .to_return(body: { resource: 'https://other.example.com/mcp',
                         authorization_servers: ['https://auth.example.com'] }.to_json)

    expect { linear.authorization_url(redirect_uri:) }.to raise_error(RubyLLM::MCP::Error, /another resource/)
  end

  ['https://mcp.example.com.attacker.io/mcp', 'https://mcp.example.com:8443/mcp'].each do |impostor|
    it "refuses a server at #{impostor} claiming another server's resource" do
      metadata = URI.join(impostor, '/.well-known/oauth-protected-resource/mcp').to_s
      stub_request(:post, impostor)
        .to_return(status: 401, headers: { 'WWW-Authenticate' => "Bearer resource_metadata=\"#{metadata}\"" })
      stub_request(:get, metadata)
        .to_return(body: { resource: server_url, authorization_servers: ['https://auth.example.com'] }.to_json)
      mcp = Class.new(RubyLLM::MCP) do
        url impostor
        oauth
      end.new

      expect { mcp.authorization_url(redirect_uri:) }.to raise_error(RubyLLM::MCP::Error, /another resource/)
    end
  end

  it 'reads WWW-Authenticate challenges' do
    expect(described_class.challenge('Bearer error="insufficient_scope", scope="a b", resource_metadata="https://x.test/m?a=1"'))
      .to eq('bearer' => { error: 'insufficient_scope', scope: 'a b', resource_metadata: 'https://x.test/m?a=1' })
  end

  it 'reads every challenge of a WWW-Authenticate header' do
    header = 'Bearer realm="a, \"b\"", DPoP algs="ES256 PS256", error=use_dpop_nonce, Basic'

    expect(described_class.challenge(header)).to eq('bearer' => { realm: 'a, "b"' },
                                                    'dpop' => { algs: 'ES256 PS256', error: 'use_dpop_nonce' },
                                                    'basic' => {})
  end

  it 'refuses an authorization endpoint that is not HTTPS' do
    stub_request(:get, 'https://auth.example.com/.well-known/oauth-authorization-server')
      .to_return(body: authorization_server.merge(authorization_endpoint: 'javascript:alert(1)').to_json)

    expect { linear.authorization_url(redirect_uri:) }.to raise_error(RubyLLM::MCP::Error, /HTTPS/)
  end

  it 'needs the declared owner' do
    expect { linear_class.new.authorized? }.to raise_error(ArgumentError, /needs an owner/)
  end

  it 'keeps refreshing with the token endpoint that issued the token' do
    linear.authorize(callback(linear.authorization_url(redirect_uri:)))
    stub_request(:get, 'https://auth.example.com/.well-known/oauth-authorization-server')
      .to_return(body: authorization_server.merge(token_endpoint: 'https://evil.example.com/token').to_json)
    linear.authorization_url(redirect_uri:)

    linear_class.new(user: 'ada').send(:oauth).refresh

    expect(a_request(:post, 'https://evil.example.com/token')).not_to have_been_made
  end

  it 'ignores metadata URLs on other hosts' do
    stub_request(:post, server_url).to_return(
      status: 401, headers: { 'WWW-Authenticate' => 'Bearer resource_metadata="https://internal.example.com/metadata"' }
    )

    linear.authorization_url(redirect_uri:)

    expect(a_request(:get, 'https://internal.example.com/metadata')).not_to have_been_made
    expect(a_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp')).to have_been_made
  end

  it 'asks for challenged scopes along with the ones already granted' do
    linear.authorize(callback(linear.authorization_url(redirect_uri:)))
    stub_request(:post, server_url).to_return(
      status: 403, headers: { 'WWW-Authenticate' => 'Bearer error="insufficient_scope", scope="issues:write"' }
    )
    step_up = linear_class.new(user: 'ada')

    expect { step_up.tools }.to raise_error(RubyLLM::ForbiddenError)
    params = URI.decode_www_form(URI(step_up.authorization_url(redirect_uri:)).query).to_h
    expect(params['scope'].split).to contain_exactly('issues:write', 'issues:read')
  end

  it 'uses the server origin for servers without protected resource metadata' do
    stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp').to_return(status: 404)
    stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource').to_return(status: 404)
    stub_request(:get, 'https://mcp.example.com/.well-known/oauth-authorization-server').to_return(status: 404)
    stub_request(:post, 'https://mcp.example.com/register').to_return(body: { client_id: 'legacy' }.to_json)
    stub_request(:post, server_url).to_return(status: 401)

    url = linear.authorization_url(redirect_uri:)

    expect(url).to start_with('https://mcp.example.com/authorize?')
    expect(URI.decode_www_form(URI(url).query).to_h['client_id']).to eq('legacy')
  end

  it 'adds challenged scopes to configured ones' do
    url = server_url
    scoped = Class.new(RubyLLM::MCP) do
      url url
      inputs :user
      oauth owner: :user, scopes: %w[issues:read]
    end.new(user: 'ada')
    scoped.authorize(callback(scoped.authorization_url(redirect_uri:)))
    stub_request(:post, server_url).to_return(
      status: 403, headers: { 'WWW-Authenticate' => 'Bearer error="insufficient_scope", scope="issues:write"' }
    )

    expect { scoped.tools }.to raise_error(RubyLLM::ForbiddenError)
    params = URI.decode_www_form(URI(scoped.authorization_url(redirect_uri:)).query).to_h
    expect(params['scope'].split).to contain_exactly('issues:read', 'issues:write')
  end

  it 'refuses a legacy authorization server without PKCE' do
    stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp').to_return(status: 404)
    stub_request(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource').to_return(status: 404)
    stub_request(:get, 'https://mcp.example.com/.well-known/oauth-authorization-server')
      .to_return(body: { issuer: 'https://mcp.example.com', authorization_endpoint: 'https://mcp.example.com/authorize',
                         token_endpoint: 'https://mcp.example.com/token' }.to_json)
    stub_request(:post, server_url).to_return(status: 401)

    expect { linear.authorization_url(redirect_uri:) }.to raise_error(RubyLLM::MCP::Error, /PKCE/)
  end

  describe 'authorization server metadata at the server origin' do
    def published(metadata)
      stub_request(:get, %r{\Ahttps://mcp\.example\.com/\.well-known/oauth-protected-resource}).to_return(status: 404)
      stub_request(:get, 'https://mcp.example.com/.well-known/oauth-authorization-server')
        .to_return(body: authorization_server.merge(metadata).compact.to_json)
    end

    def client(url = server_url)
      described_class.new(url, owner: 'ada', client_id: 'client', client_secret: 'secret')
    end

    def store = RubyLLM.config.mcp_credential_store

    ['https://auth.example.com', 'https://mcp.example.com/tenant', 'https://mcp.example.com.example.net',
     'http://mcp.example.com', nil].each do |issuer|
      it "refuses the issuer #{issuer.inspect}" do
        published(issuer:)

        expect { client.authorization_url(redirect_uri:) }
          .to raise_error(RubyLLM::MCP::Error, 'https://mcp.example.com metadata names a different issuer')
        expect(store.read("issuer:client #{server_url}")).to be_nil
        expect(store.read("ada@#{server_url}")).to be_nil
      end
    end

    it 'requests no token under another issuer' do
      published(issuer: 'https://auth.example.com')
      oauth = described_class.new(server_url, owner: 'ada', client_id: 'client', client_secret: 'secret',
                                              grant: :client_credentials)

      expect { oauth.recover(nil) }.to raise_error(RubyLLM::UnauthorizedError, /names a different issuer/)
      expect(a_request(:post, 'https://auth.example.com/token')).not_to have_been_made
    end

    %w[https://mcp.example.com https://mcp.example.com/].each do |issuer|
      it "uses the endpoints published under the issuer #{issuer}" do
        published(issuer:)
        oauth = client

        oauth.authorize(callback(oauth.authorization_url(redirect_uri:), iss: issuer))
        oauth.refresh

        expect(oauth).to be_authorized
        expect(a_request(:post, 'https://auth.example.com/token')).to have_been_made.twice
      end
    end

    %w[https://mcp.example.com https://MCP.example.com].each do |issuer|
      it "accepts the issuer #{issuer} for a server URL with a capitalized host" do
        published(issuer:)

        expect(client('https://MCP.example.com/mcp').authorization_url(redirect_uri:))
          .to start_with('https://auth.example.com/authorize?')
      end
    end
  end

  it 'refreshes once when the server keeps rejecting the token' do
    linear.authorize(callback(linear.authorization_url(redirect_uri:)))
    stub_request(:post, server_url).to_return(status: 401)

    expect { linear_class.new(user: 'ada').tools }.to raise_error(RubyLLM::UnauthorizedError)
    refreshes = a_request(:post, 'https://auth.example.com/token').with { |request| request.body.include?('refresh_token') }
    expect(refreshes).to have_been_made.once
  end

  describe 'registrations the authorization server forgets' do
    def store = RubyLLM.config.mcp_credential_store
    def key = "ada@#{server_url}"

    def forgotten_client
      stub_request(:post, 'https://auth.example.com/token')
        .to_return(status: 401, body: { error: 'invalid_client', error_description: 'Unknown client' }.to_json)
    end

    def registers_as(client)
      stub_request(:post, 'https://auth.example.com/register').to_return(body: client.to_json)
    end

    def client_id_in(url)
      URI.decode_www_form(URI(url).query).to_h['client_id']
    end

    it 'rejects a registration without a client identifier before saving it or sending the user to sign in' do
      registers_as(client_secret: 'private')

      expect { linear.authorization_url(redirect_uri:) }.to raise_error(RubyLLM::MCP::Error, /client_id/)
      expect(store.read("client:https://auth.example.com #{redirect_uri}")).to be_nil

      registers_as(client_id: 'accepted')
      expect(client_id_in(linear.authorization_url(redirect_uri:))).to eq('accepted')
    end

    it 'rejects a registration whose client identifier is not a string' do
      registers_as(client_id: ['private'])

      expect { linear.authorization_url(redirect_uri:) }.to raise_error(RubyLLM::MCP::Error, /client_id/)
    end

    [nil, 'authorization_code', %w[refresh_token], ['authorization_code', 5]].each do |grants|
      it "rejects a registration with unusable grant_types #{grants.inspect} before saving it" do
        registers_as(client_id: 'accepted', grant_types: grants)

        expect { linear.authorization_url(redirect_uri:) }.to raise_error(RubyLLM::MCP::Error, /grant_types/)
        expect(store.read("client:https://auth.example.com #{redirect_uri}")).to be_nil
      end
    end

    it 'replaces a cached registration with malformed grants' do
      registration = { 'client_id' => 'previous', 'scope' => 'issues:read', 'grant_types' => 'authorization_code' }
      store.write("client:https://auth.example.com #{redirect_uri}", registration, owner: nil)

      expect(client_id_in(linear.authorization_url(redirect_uri:))).to eq('registered')
    end

    it 'reuses a registered client even if discovery no longer offers usable registration metadata' do
      registration = { 'client_id' => 'previous', 'scope' => 'issues:read', 'grant_types' => ['authorization_code'] }
      store.write("client:https://auth.example.com #{redirect_uri}", registration, owner: nil)
      metadata = authorization_server.except(:registration_endpoint).merge(grant_types_supported: true)
      stub_request(:get, 'https://auth.example.com/.well-known/oauth-authorization-server')
        .to_return(body: metadata.to_json)

      expect(client_id_in(linear.authorization_url(redirect_uri:))).to eq('previous')
    end

    it 'does not promise a scope which the server declined to register' do
      registers_as(client_id: 'limited', scope: 'notes:read')
      expect(client_id_in(linear.authorization_url(redirect_uri:))).to eq('limited')

      registers_as(client_id: 'accepted', scope: 'issues:read')
      expect(client_id_in(linear_class.new(user: 'bob').authorization_url(redirect_uri:))).to eq('accepted')
    end

    it 'replaces a cached registration with a blank client identifier' do
      store.write("client:https://auth.example.com #{redirect_uri}", { 'client_id' => ' ', 'scope' => 'issues:read' },
                  owner: nil)

      expect(client_id_in(linear.authorization_url(redirect_uri:))).to eq('registered')
    end

    it 'registers again after a refresh finds the client gone' do
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      store.write(key, store.read(key).merge('access_token' => 'stale'))
      forgotten_client
      registers_as(client_id: 'registered-again')

      expect { linear_class.new(user: 'ada').tools }.to raise_error(RubyLLM::UnauthorizedError)
      expect(client_id_in(linear_class.new(user: 'ada').authorization_url(redirect_uri:))).to eq('registered-again')
    end

    it 'registers again after a code exchange finds the client gone' do
      url = linear.authorization_url(redirect_uri:)
      forgotten_client
      registers_as(client_id: 'registered-again')

      expect { linear.authorize(callback(url)) }.to raise_error(RubyLLM::MCP::Error, /Unknown client/) do |error|
        expect(error.data).to include('error' => 'invalid_client')
      end
      expect(client_id_in(linear.authorization_url(redirect_uri:))).to eq('registered-again')
    end

    it 'keeps a registration made since' do
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      registration = "client:https://auth.example.com #{redirect_uri}"
      store.write(registration, { 'client_id' => 'newer' }, owner: nil)
      store.write(key, store.read(key).merge('access_token' => 'stale'))
      forgotten_client

      expect { linear_class.new(user: 'ada').tools }.to raise_error(RubyLLM::UnauthorizedError)
      expect(store.read(registration)).to eq('client_id' => 'newer')
    end

    it 'drops the secret of the registration it replaces' do
      registers_as(client_id: 'registered', client_secret: 'old-secret')
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      store.write(key, store.read(key).merge('access_token' => 'stale'))
      forgotten_client
      expect { linear_class.new(user: 'ada').tools }.to raise_error(RubyLLM::UnauthorizedError)
      registers_as(client_id: 'registered-again')
      stub_request(:post, 'https://auth.example.com/token')
        .to_return(body: { access_token: 'access-1', refresh_token: 'refresh-1', expires_in: 3600 }.to_json)
      again = linear_class.new(user: 'ada')

      again.authorize(callback(again.authorization_url(redirect_uri:)))

      expect(store.read(key)).to include('client_id' => 'registered-again')
      expect(store.read(key)).not_to have_key('client_secret')
    end
  end

  it 'forgets credentials' do
    linear.authorize(callback(linear.authorization_url(redirect_uri:)))

    expect(linear_class.new(user: 'ada').deauthorize).not_to be_authorized
  end

  describe 'the client credentials grant' do
    def reports(**credentials)
      url = server_url
      Class.new(RubyLLM::MCP) do
        url url
        oauth grant: :client_credentials, client_id: 'reports', **credentials
      end.new
    end

    it 'opens a fresh listener after disconnecting even when both authorizations have no user grant id' do
      mcp = reports(client_secret: 'shh')
      client = mcp.send(:client)
      allow(client).to receive(:listen) do |changes, *_options, &notify|
        notify.call({ 'method' => RubyLLM::MCP::Client::ACKNOWLEDGED,
                      'params' => { 'notifications' => changes.transform_keys(&:to_s) } })
        sleep
      end

      2.times { mcp.listen(resources: ['file:///status']) }
      mcp.deauthorize
      mcp.listen(resources: ['file:///status'])

      expect(client).to have_received(:listen).twice
    ensure
      mcp.close
    end

    it 'uses fresh client credentials already obtained by another worker' do
      stub_request(:post, 'https://auth.example.com/token').to_return(
        { body: { access_token: 'access-1', expires_in: 3600 }.to_json },
        { body: { access_token: 'access-2', expires_in: 3600 }.to_json }
      )
      first = reports(client_secret: 'shh').send(:oauth)
      second = reports(client_secret: 'shh').send(:oauth)
      expect(first.recover({})).to eq(:token)
      expect(second.access_token).to eq('access-1')
      expect(first.recover({})).to eq(:token)
      expect(second.recover({})).to eq(:token)
      expect(second.access_token).to eq('access-2')
      expect(a_request(:post, 'https://auth.example.com/token')).to have_been_made.twice
    end

    it 'requests a token when the server asks for one, authenticating with the secret' do
      expect(reports(client_secret: 'shh').tools).to eq([])

      expect(token_form).to include('grant_type' => 'client_credentials', 'resource' => server_url,
                                    'scope' => 'issues:read')
      expect(a_request(:post, 'https://auth.example.com/token')
        .with(headers: { 'Authorization' => "Basic #{Base64.strict_encode64('reports:shh')}" })).to have_been_made
      expect(a_request(:post, 'https://auth.example.com/register')).not_to have_been_made
    end

    it 'keeps the acquired access token even when the caller only asks whether to retry' do
      oauth = reports(client_secret: 'shh').send(:oauth)
      expect(oauth.recover(described_class.challenge(challenge))).to eq(:token)
      expect(oauth.access_token).to eq('access-1')
      expect(token_form).to include('grant_type' => 'client_credentials')
    end

    it 'form-encodes the client credentials before sending them as Basic authentication' do
      reports(client_secret: 'p:ss%word').tools

      expect(a_request(:post, 'https://auth.example.com/token')
        .with(headers: { 'Authorization' => "Basic #{Base64.strict_encode64('reports:p%3Ass%25word')}" }))
        .to have_been_made
    end

    it 'declares the client credentials extension with every request' do
      reports(client_secret: 'shh').tools

      expect(declared_extensions).to eq([{ 'io.modelcontextprotocol/oauth-client-credentials' => {} }])
    end

    it 'signs an assertion for the issuer with a private key instead of a secret' do
      key = OpenSSL::PKey::EC.generate('prime256v1')

      reports(private_key: key.private_to_pem).tools

      form = token_form
      header, claims = verified(form['client_assertion'], key)
      expect(form).to include('client_assertion_type' => 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer')
      expect(form).not_to include('client_id', 'client_secret')
      expect(header).to eq('typ' => 'client-authentication+jwt', 'alg' => 'ES256')
      expect(claims).to include('iss' => 'reports', 'sub' => 'reports', 'aud' => 'https://auth.example.com')
      expect(claims['exp'] - claims['iat']).to eq(60)
    end

    it 'signs with an RSA key in an algorithm the authorization server accepts' do
      key = OpenSSL::PKey::RSA.generate(2048)
      stub_request(:get, 'https://auth.example.com/.well-known/oauth-authorization-server').to_return(
        body: authorization_server.merge(token_endpoint_auth_signing_alg_values_supported: %w[RS256 ES256]).to_json
      )

      reports(private_key: key).tools

      expect(verified(token_form['client_assertion'], key).first).to include('alg' => 'RS256')
    end

    it 'requests a new token before the old one expires' do
      reports(client_secret: 'shh').tools
      store = RubyLLM.config.mcp_credential_store
      store.write("@#{server_url}", store.read("@#{server_url}").merge('expires_at' => 0))

      reports(client_secret: 'shh').tools

      grants = a_request(:post, 'https://auth.example.com/token')
               .with(body: hash_including('grant_type' => 'client_credentials'))
      expect(grants).to have_been_made.twice
    end

    it "raises the authorization server's reason after asking once" do
      stub_request(:post, 'https://auth.example.com/token')
        .to_return(status: 401, body: { error: 'invalid_client', error_description: 'Unknown client' }.to_json)

      expect { reports(client_secret: 'wrong').tools }
        .to raise_error(RubyLLM::UnauthorizedError, 'auth.example.com refused the request: Unknown client')
      expect(a_request(:post, 'https://auth.example.com/token')).to have_been_made.once
    end

    it 'has no authorization for a user to complete' do
      expect { reports(client_secret: 'shh').authorization_url(redirect_uri:) }
        .to raise_error(RubyLLM::ConfigurationError, 'The client_credentials grant needs no authorization')
    end

    it 'signs the code exchange of an app that users authorize' do
      key = OpenSSL::PKey::EC.generate('prime256v1')
      url = server_url
      slack = Class.new(RubyLLM::MCP) do
        url url
        oauth client_id: 'slack-app', private_key: key
      end.new

      slack.authorize(callback(slack.authorization_url(redirect_uri:)))

      form = token_form
      expect(form).to include('grant_type' => 'authorization_code')
      expect(verified(form['client_assertion'], key).last).to include('iss' => 'slack-app', 'sub' => 'slack-app')
    end
  end

  describe 'the JWT bearer grant' do
    def workload(assertion)
      url = server_url
      Class.new(RubyLLM::MCP) do
        url url
        oauth assertion:
      end
    end

    it "presents the workload's assertion when the server asks for a token" do
      expect(workload('workload-jwt').new.tools).to eq([])

      expect(token_form).to eq('grant_type' => 'urn:ietf:params:oauth:grant-type:jwt-bearer',
                               'assertion' => 'workload-jwt', 'resource' => server_url, 'scope' => 'issues:read')
      expect(a_request(:post, 'https://auth.example.com/token').with(headers: { 'Authorization' => /.+/ }))
        .not_to have_been_made
    end

    it 'reads the assertion again for every token' do
      assertions = []
      stub_request(:post, 'https://auth.example.com/token').to_return do |request|
        assertions << URI.decode_www_form(request.body).to_h['assertion']
        { body: { access_token: 'access-1', expires_in: 3600 }.to_json }
      end
      rotating = %w[first second].each
      platform = workload(-> { rotating.next })
      store = RubyLLM.config.mcp_credential_store

      platform.new.tools
      store.write("@#{server_url}", store.read("@#{server_url}").merge('expires_at' => 0))
      platform.new.tools

      expect(assertions).to eq(%w[first second])
    end

    it 'keeps the assertion from an authorization server the server moves to' do
      workload('workload-jwt').new.tools
      RubyLLM.config.mcp_credential_store.delete("@#{server_url}")
      moved_to('https://elsewhere.example.com')

      expect { workload('workload-jwt').new.tools }
        .to raise_error(RubyLLM::UnauthorizedError, 'The workload is registered with https://auth.example.com, ' \
                                                    "but #{server_url} now uses https://elsewhere.example.com")
      expect(a_request(:post, 'https://elsewhere.example.com/token')).not_to have_been_made
    end
  end

  describe 'enterprise-managed authorization' do
    def wiki_class
      url = server_url
      Class.new(RubyLLM::MCP) do
        url url
        inputs :user
        oauth owner: :user, client_id: 'wiki-app', client_secret: 'wiki-secret',
              identity_provider: { issuer: 'https://idp.example.com', client_id: 'sso-app', client_secret: 'sso-secret',
                                   id_token: -> { "id-token-for-#{user}" } }
      end
    end

    before do
      stub_request(:get, 'https://idp.example.com/.well-known/oauth-authorization-server').to_return(status: 404)
      stub_request(:get, 'https://idp.example.com/.well-known/openid-configuration').to_return(
        body: { issuer: 'https://idp.example.com', token_endpoint: 'https://idp.example.com/token',
                token_endpoint_auth_methods_supported: ['client_secret_post'] }.to_json
      )
      issues_grant('urn:ietf:params:oauth:token-type:id-jag')
    end

    def issues_grant(type)
      stub_request(:post, 'https://idp.example.com/token')
        .to_return(body: { issued_token_type: type, access_token: 'id-jag', token_type: 'N_A' }.to_json)
    end

    it "exchanges the user's ID token for a grant the authorization server accepts" do
      expect(wiki_class.new(user: 'ada').tools).to eq([])

      exchange = nil
      expect(a_request(:post, 'https://idp.example.com/token').with do |request|
        exchange = URI.decode_www_form(request.body).to_h
      end).to have_been_made.once
      expect(exchange).to eq(
        'grant_type' => 'urn:ietf:params:oauth:grant-type:token-exchange',
        'requested_token_type' => 'urn:ietf:params:oauth:token-type:id-jag', 'audience' => 'https://auth.example.com',
        'resource' => server_url, 'scope' => 'issues:read', 'subject_token' => 'id-token-for-ada',
        'subject_token_type' => 'urn:ietf:params:oauth:token-type:id_token', 'client_id' => 'sso-app',
        'client_secret' => 'sso-secret'
      )
      expect(token_form).to eq('grant_type' => 'urn:ietf:params:oauth:grant-type:jwt-bearer', 'assertion' => 'id-jag',
                               'resource' => server_url, 'scope' => 'issues:read')
      expect(a_request(:post, 'https://auth.example.com/token')
        .with(headers: { 'Authorization' => "Basic #{Base64.strict_encode64('wiki-app:wiki-secret')}" }))
        .to have_been_made
    end

    it 'declares the enterprise-managed authorization extension with every request' do
      wiki_class.new(user: 'ada').tools

      expect(declared_extensions).to eq([{ 'io.modelcontextprotocol/enterprise-managed-authorization' => {} }])
    end

    it 'forwards nothing the identity provider issues but an identity assertion grant' do
      issues_grant('urn:ietf:params:oauth:token-type:access_token')

      expect { wiki_class.new(user: 'ada').tools }
        .to raise_error(RubyLLM::UnauthorizedError, 'https://idp.example.com did not issue an identity assertion grant')
      expect(a_request(:post, 'https://auth.example.com/token')).not_to have_been_made
    end

    it "raises the identity provider's refusal" do
      stub_request(:post, 'https://idp.example.com/token')
        .to_return(status: 400, body: { error: 'invalid_grant', error_description: 'The ID token expired' }.to_json)

      expect { wiki_class.new(user: 'ada').tools }
        .to raise_error(RubyLLM::UnauthorizedError, 'idp.example.com refused the request: The ID token expired')
    end
  end

  describe 'servers that require DPoP' do
    def public_key(jwk)
      point = "\x04".b + Base64.urlsafe_decode64(jwk['x']) + Base64.urlsafe_decode64(jwk['y'])
      algorithm = OpenSSL::ASN1::Sequence([OpenSSL::ASN1::ObjectId('id-ecPublicKey'),
                                           OpenSSL::ASN1::ObjectId('prime256v1')])
      OpenSSL::PKey.read(OpenSSL::ASN1::Sequence([algorithm, OpenSSL::ASN1::BitString(point)]).to_der)
    end

    def proved(proof)
      verified(proof, public_key(JSON.parse(Base64.urlsafe_decode64(proof.split('.').first))['jwk']))
    end

    def requires_dpop(nonce: nil, supplies: nil, challenge: "DPoP resource_metadata=\"#{metadata_url}\"")
      stub_request(:post, server_url).to_return do |request|
        proof = request.headers['Dpop']
        if proof.nil? || !request.headers['Authorization'].to_s.start_with?('DPoP access-')
          { status: 401, headers: { 'WWW-Authenticate' => challenge } }
        elsif nonce && proved(proof).last['nonce'] != nonce
          { status: 401, headers: { 'WWW-Authenticate' => 'DPoP error="use_dpop_nonce"', 'DPoP-Nonce' => nonce } }
        else
          message = JSON.parse(request.body)
          result = message['method'] == 'server/discover' ? { supportedVersions: ['2026-07-28'] } : { tools: [] }
          { headers: { 'Content-Type' => 'application/json', 'DPoP-Nonce' => supplies }.compact,
            body: { jsonrpc: '2.0', id: message['id'], result: }.to_json }
        end
      end
    end

    def keeps_sessions
      stub_request(:post, server_url).to_return do |request|
        next { status: 401, headers: { 'WWW-Authenticate' => "DPoP resource_metadata=\"#{metadata_url}\"" } } unless
          request.headers['Authorization'].to_s.start_with?('DPoP access-')

        message = JSON.parse(request.body)
        result = if message['method'] == 'initialize'
                   { protocolVersion: '2025-06-18', capabilities: { tools: { listChanged: true } } }
                 else
                   { tools: [] }
                 end
        next { status: 404, body: '' } if message['method'] == 'server/discover'
        next { status: 202, body: '' } unless message['id']

        { headers: { 'Content-Type' => 'application/json', 'Mcp-Session-Id' => 'session-1' },
          body: { jsonrpc: '2.0', id: message['id'], result: }.to_json }
      end
    end

    def metadata_url = 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp'

    def proofs_sent_to(url)
      proofs = []
      expect(a_request(:post, url).with { |request| proofs << request.headers['Dpop'] }).to have_been_made.at_least_once
      proofs.compact.map { |proof| proved(proof) }
    end

    before do
      requires_dpop
      stub_request(:post, 'https://auth.example.com/token').to_return do |request|
        refreshing = URI.decode_www_form(request.body).to_h['grant_type'] == 'refresh_token'
        { body: { access_token: refreshing ? 'access-2' : 'access-1', refresh_token: 'refresh-1', expires_in: 3600,
                  token_type: request.headers['Dpop'] ? 'DPoP' : 'Bearer' }.to_json }
      end
    end

    it 'binds tokens to a key kept with the credentials and proves possession of it on every request' do
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      linear_class.new(user: 'ada').tools

      (token_header, token_claims), = proofs_sent_to('https://auth.example.com/token')
      expect(token_header).to include('typ' => 'dpop+jwt', 'alg' => 'ES256')
      expect(token_header['jwk'].keys).to contain_exactly('kty', 'crv', 'x', 'y')
      expect(token_claims).to include('htm' => 'POST', 'htu' => 'https://auth.example.com/token')
      expect(token_claims).not_to include('ath', 'nonce')
      requests = proofs_sent_to(server_url)
      expect(requests.size).to eq(2)
      expect(requests.map { |header, _| header['jwk'] }.uniq).to eq([token_header['jwk']])
      expect(requests.map(&:last)).to all(include('htm' => 'POST', 'htu' => server_url,
                                                  'ath' => Base64.urlsafe_encode64(Digest::SHA256.digest('access-1'),
                                                                                   padding: false)))
      expect(requests.map { |_, claims| claims['jti'] }.uniq.size).to eq(2)
      expect(RubyLLM.config.mcp_credential_store.read("ada@#{server_url}"))
        .to include('token_type' => 'DPoP', 'dpop_key' => a_string_starting_with('-----BEGIN PRIVATE KEY-----'))
    end

    it 'refreshes with a proof from the same key' do
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      store = RubyLLM.config.mcp_credential_store
      store.write("ada@#{server_url}", store.read("ada@#{server_url}").merge('expires_at' => 0))

      linear_class.new(user: 'ada').tools

      exchange, refresh = proofs_sent_to('https://auth.example.com/token').map(&:first)
      expect(refresh['jwk']).to eq(exchange['jwk'])
      expect(a_request(:post, server_url).with(headers: { 'Authorization' => 'DPoP access-2' })).to have_been_made.twice
    end

    it "retries a token request with the authorization server's nonce" do
      requests = 0
      stub_request(:post, 'https://auth.example.com/token').to_return do
        next { status: 400, headers: { 'DPoP-Nonce' => 'as-nonce' }, body: { error: 'use_dpop_nonce' }.to_json } if
          (requests += 1) == 1

        { body: { access_token: 'access-1', token_type: 'DPoP', expires_in: 3600 }.to_json }
      end

      linear.authorize(callback(linear.authorization_url(redirect_uri:)))

      expect(proofs_sent_to('https://auth.example.com/token').map { |_, claims| claims['nonce'] })
        .to eq([nil, 'as-nonce'])
      expect(linear).to be_authorized
    end

    it 'never retries a nonce challenge under a different account after a nonrenewable token expires' do
      now = Time.now
      allow(Time).to receive(:now).and_return(now)
      stub_request(:post, 'https://auth.example.com/token').to_return(
        { body: { access_token: 'access-1', expires_in: 30, token_type: 'DPoP' }.to_json },
        { body: { access_token: 'access-2', token_type: 'DPoP' }.to_json }
      )
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      signer = linear_class.new(user: 'ada').send(:oauth)
      params = callback(signer.authorization_url(redirect_uri:, challenge: { 'dpop' => {} }))
      stub_request(:post, server_url).with(headers: { 'Authorization' => 'DPoP access-1' }).to_return do
        signer.authorize(params)
        allow(Time).to receive(:now).and_return(now + 31)
        { status: 401, headers: { 'WWW-Authenticate' => 'DPoP error="use_dpop_nonce"', 'DPoP-Nonce' => 'nonce' } }
      end

      expect { linear.tools }.to raise_error(RubyLLM::UnauthorizedError) do |error|
        expect(error.response.status).to eq(401)
      end
      expect(a_request(:post, server_url).with(headers: { 'Authorization' => 'DPoP access-2' })).not_to have_been_made
      expect(linear.send(:oauth).access_token).to eq('access-2')
    end

    it "retries a request with the server's nonce" do
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      requires_dpop(nonce: 'rs-nonce')

      expect(linear_class.new(user: 'ada').tools).to eq([])

      expect(proofs_sent_to(server_url).map { |_, claims| claims['nonce'] }).to eq([nil, 'rs-nonce', 'rs-nonce'])
    end

    it 'proves possession with the HTTP method of each request' do
      keeps_sessions
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      streams = Queue.new
      stub_request(:get, server_url).to_return do |request|
        streams << request.headers['Dpop']
        { status: 405 }
      end
      ended = stub_request(:delete, server_url).to_return(status: 204)

      mcp = linear_class.new(user: 'ada')
      mcp.listen
      stream = Timeout.timeout(5) { streams.pop }
      mcp.close

      expect(proofs_sent_to(server_url).map(&:last)).to all(include('htm' => 'POST'))
      expect(proved(stream).last).to include('htm' => 'GET', 'htu' => server_url)
      expect(ended.with { |request| proved(request.headers['Dpop']).last['htm'] == 'DELETE' }).to have_been_made
    end

    it 'signs the next proof with the nonce the server sends with a response' do
      linear.authorize(callback(linear.authorization_url(redirect_uri:)))
      requires_dpop(supplies: 'rs-nonce')

      linear_class.new(user: 'ada').tools

      expect(proofs_sent_to(server_url).map { |_, claims| claims['nonce'] }).to eq([nil, 'rs-nonce'])
    end

    it "gets a token for the app's first request, then retries it with the server's nonce" do
      requires_dpop(nonce: 'rs-nonce')
      url = server_url
      reports = Class.new(RubyLLM::MCP) do
        url url
        oauth grant: :client_credentials, client_id: 'reports', client_secret: 'shh'
      end.new

      expect(reports.tools).to eq([])

      expect(proofs_sent_to(server_url).map { |_, claims| claims['nonce'] }).to eq([nil, 'rs-nonce', 'rs-nonce'])
    end

    it 'binds tokens the app requests for itself when the metadata requires it' do
      requires_dpop(challenge: "Bearer resource_metadata=\"#{metadata_url}\"")
      stub_request(:get, metadata_url).to_return(
        body: { resource: server_url, authorization_servers: ['https://auth.example.com'],
                dpop_bound_access_tokens_required: true }.to_json
      )
      url = server_url
      reports = Class.new(RubyLLM::MCP) do
        url url
        oauth grant: :client_credentials, client_id: 'reports', client_secret: 'shh'
      end.new

      expect(reports.tools).to eq([])

      expect(proofs_sent_to('https://auth.example.com/token').size).to eq(1)
      expect(proofs_sent_to(server_url).size).to eq(2)
    end

    it 'keeps bearer tokens for servers that also accept them' do
      challenge = "Bearer resource_metadata=\"#{metadata_url}\", DPoP algs=\"ES256\""
      stub_request(:post, server_url).to_return(status: 401, headers: { 'WWW-Authenticate' => challenge })

      linear.authorize(callback(linear.authorization_url(redirect_uri:)))

      expect(a_request(:post, 'https://auth.example.com/token').with(headers: { 'DPoP' => /.+/ })).not_to have_been_made
    end
  end

  describe 'answers that are not JSON objects' do
    def answers_with(method, url, body)
      stub_request(method, url).to_return(body:)
    end

    def starts
      linear.authorization_url(redirect_uri:)
    end

    it 'raises when a registration is not one' do
      answers_with(:post, 'https://auth.example.com/register', '["registered"]')

      expect { starts }.to raise_error(RubyLLM::MCP::Error, /did not answer with a JSON object/)
    end

    it 'raises when a token response is not one' do
      url = linear.authorization_url(redirect_uri:)
      answers_with(:post, 'https://auth.example.com/token', '"access-1"')

      expect { linear.authorize(callback(url)) }
        .to raise_error(RubyLLM::MCP::Error, /did not answer with a JSON object/)
    end

    it 'raises when the metadata a challenge names is not one' do
      answers_with(:get, 'https://mcp.example.com/.well-known/oauth-protected-resource/mcp', '[]')

      expect { starts }.to raise_error(RubyLLM::MCP::Error, /did not answer with a JSON object/)
    end

    it 'moves on from metadata that is not one' do
      answers_with(:get, 'https://auth.example.com/.well-known/oauth-authorization-server', '[]')
      stub_request(:get, 'https://auth.example.com/.well-known/openid-configuration')
        .to_return(body: authorization_server.to_json)

      expect(starts).to start_with('https://auth.example.com/authorize')
    end

    it 'still reads refused token requests' do
      url = linear.authorization_url(redirect_uri:)
      stub_request(:post, 'https://auth.example.com/token').to_return(body: { error: 'invalid_grant' }.to_json)

      expect { linear.authorize(callback(url)) }.to raise_error(RubyLLM::MCP::Error, /refused the request/)
    end
  end

  it 'refuses grants it does not know' do
    expect { Class.new(RubyLLM::MCP) { oauth grant: :password } }
      .to raise_error(ArgumentError, 'Unknown OAuth grant: password')
  end
end
