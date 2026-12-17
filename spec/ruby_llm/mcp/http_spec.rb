# frozen_string_literal: true

require 'spec_helper'
require_relative '../../support/mcp_stream_server'

RSpec.describe RubyLLM::MCP::HTTP do
  let(:url) { 'https://mcp.example.com/mcp' }
  let(:client) { RubyLLM::MCP::Client.new(described_class.new(url, headers: { 'Authorization' => 'Bearer secret' })) }

  shared_context 'with a stubbed clock' do
    let(:clock) { Struct.new(:now).new(0) }

    before do
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { clock.now }
    end
  end

  def json_rpc(result: nil, error: nil)
    ->(request) { { jsonrpc: '2.0', id: JSON.parse(request.body)['id'], result:, error: }.compact.to_json }
  end

  def stub_method(method, status: 200, headers: { 'Content-Type' => 'application/json' }, body: nil, **reply)
    stub_request(:post, url)
      .with { |request| JSON.parse(request.body)['method'] == method }
      .to_return(status:, headers:, body: body || json_rpc(**reply))
  end

  def discover_result
    { resultType: 'complete', supportedVersions: ['2026-07-28'], capabilities: { tools: {} } }
  end

  it 'refuses plain HTTP outside loopback addresses' do
    expect { described_class.new('http://mcp.example.com/mcp') }.to raise_error(ArgumentError, /HTTPS/)
    expect { described_class.new('http://localhost:3000/mcp') }.not_to raise_error
  end

  it 'connects with the TLS options of the configuration it is given' do
    tls = RubyLLM.context { |config| config.ssl = { ca_file: '/certs/internal-ca.pem' } }
    http = described_class.new(url, config: tls.config)

    expect(http.instance_variable_get(:@connection).ssl.ca_file).to eq('/certs/internal-ca.pem')
  end

  it 'names the opt-in when it refuses plain HTTP' do
    expect { described_class.new('http://tools:4011/mcp') }.to raise_error(ArgumentError, /allow_http: true/)
  end

  context 'with allow_http' do
    let(:url) { 'http://tools:4011/mcp' }
    let(:client) { RubyLLM::MCP::Client.new(described_class.new(url, allow_http: true)) }

    it 'talks to a server over plain HTTP' do
      stub_method('server/discover', result: discover_result)
      stub_method('tools/list', result: { tools: [] })

      expect(client.list('tools/list', 'tools')).to eq([])
    end

    it 'still refuses URLs that carry credentials' do
      expect { described_class.new('http://user:hunter2@tools:4011/mcp', allow_http: true) }
        .to raise_error(ArgumentError, /credentials/)
    end

    it 'still refuses other schemes' do
      expect { described_class.new('ftp://tools/mcp', allow_http: true) }.to raise_error(ArgumentError, /HTTPS/)
    end
  end

  it 'keeps the password out of the refusal' do
    expect { described_class.new('https://user:hunter2@mcp.example.com/mcp') }
      .to raise_error(ArgumentError) { |error| expect(error.message).not_to include('hunter2') }
  end

  context 'with a malformed URL' do
    let(:malformed) { 'https://user:hunter2@bad host/mcp' }

    def expect_no_url(&)
      expect(&).to raise_error(ArgumentError, 'The MCP server URL is malformed') do |error|
        expect(error.full_message).not_to include('hunter2')
      end
    end

    it 'keeps it out of the refusal' do
      expect_no_url { described_class.new(malformed) }
    end

    it 'keeps it out of the name of an inline MCP' do
      expect_no_url { RubyLLM.mcp(url: malformed).name }
    end

    it 'keeps it out of an OAuth refusal' do
      url = malformed
      mcp = Class.new(RubyLLM::MCP) do
        url url
        oauth
      end

      expect_no_url { mcp.new.authorization_url(redirect_uri: 'https://app.example.com/callback') }
    end
  end

  it 'refuses URLs that carry credentials' do
    expect { described_class.new('https://mcp.example.com@attacker.io/mcp') }
      .to raise_error(ArgumentError, /credentials/)
  end

  it 'sends the MCP headers with each request' do
    stub_method('server/discover', result: discover_result)
    stub_method('tools/call', result: { content: [] })

    client.request('tools/call', { name: 'search', arguments: {} })

    expect(
      a_request(:post, url).with(headers: {
                                   'Mcp-Protocol-Version' => '2026-07-28', 'Mcp-Method' => 'tools/call',
                                   'Mcp-Name' => 'search', 'Authorization' => 'Bearer secret'
                                 })
    ).to have_been_made
  end

  it 'names the task in the Mcp-Name header of task requests' do
    stub_method('server/discover', result: discover_result)
    stub_method('tasks/get', result: { resultType: 'complete', taskId: 'task-1', status: 'working' })

    client.request('tasks/get', { taskId: 'task-1' })

    expect(a_request(:post, url).with(headers: { 'Mcp-Method' => 'tasks/get', 'Mcp-Name' => 'task-1' }))
      .to have_been_made
  end

  it 'sends mirrored tool arguments as Mcp-Param headers' do
    stub_method('server/discover', result: discover_result)
    stub_method('tools/call', result: { content: [] })

    client.request('tools/call', { name: 'query', arguments: {} }, headers: { 'Region' => ' us-west1' })

    encoded = "=?base64?#{Base64.strict_encode64(' us-west1')}?="
    expect(a_request(:post, url).with(headers: { 'Mcp-Param-Region' => encoded })).to have_been_made
  end

  it 'encodes header values that are not plain ASCII' do
    stub_method('server/discover', result: discover_result)
    stub_method('resources/read', result: { contents: [] })

    client.request('resources/read', { uri: 'file:///Überblick.md' })

    encoded = "=?base64?#{Base64.strict_encode64('file:///Überblick.md')}?="
    expect(a_request(:post, url).with(headers: { 'Mcp-Name' => encoded })).to have_been_made
  end

  describe 'nested mirrored parameters through MCP' do
    let(:mcp) { RubyLLM.mcp(url:, name: 'query') }
    let(:definition) do
      { name: 'query', inputSchema: { type: 'object', properties: {
        routing: { type: 'object', properties: { region: { type: 'string', 'x-mcp-header' => 'Region' } } }
      } } }
    end
    let(:definitions) { [definition] }

    before do
      stub_method('server/discover', result: discover_result)
      stub_method('tools/list', result: { resultType: 'complete', tools: definitions, ttlMs: 0, cacheScope: 'public' })
      stub_method('tools/call', result: { content: [{ type: 'text', text: 'ok' }] })
    end

    after { mcp.close }

    it 'sends the nested argument header without changing the request body' do
      expect(mcp.call(:query, routing: { 'region' => 'us-west1' }).text).to eq('ok')

      headers = { 'Mcp-Method' => 'tools/call', 'Mcp-Param-Region' => 'us-west1' }
      sent = a_request(:post, url).with(headers:) do |request|
        JSON.parse(request.body).dig('params', 'arguments') == { 'routing' => { 'region' => 'us-west1' } }
      end
      expect(sent).to have_been_made.once
    end

    ['Hello, 世界', ' padded ', "line1\nline2", '=?base64?literal?='].each do |value|
      it "encodes the nested value #{value.inspect} with the existing HTTP sentinel" do
        mcp.call(:query, routing: { region: value })

        encoded = "=?base64?#{Base64.strict_encode64(value)}?="
        expect(a_request(:post, url).with(headers: { 'Mcp-Param-Region' => encoded })).to have_been_made.once
      end
    end

    it 'mirrors fixed nested arguments when a shaped tool is called' do
      mcp_class = RubyLLM::MCP.define(url:, name: 'query')
      mcp_class.tool :query, fixed_arguments: { routing: { region: 'us-west1' } }
      shaped = mcp_class.new

      expect(shaped.tools.first.call.text).to eq('ok')
      expect(a_request(:post, url).with(headers: { 'Mcp-Param-Region' => 'us-west1' })).to have_been_made.once
    ensure
      shaped&.close
    end

    context 'with an invalid nested declaration' do
      let(:definitions) do
        invalid = JSON.parse(JSON.generate(definition))
        invalid['name'] = 'invalid_query'
        invalid.dig('inputSchema', 'properties', 'routing', 'properties', 'region')['x-mcp-header'] = 'Bad Name'
        [definition, invalid]
      end

      it 'excludes the invalid tool, logs its name, and leaves a valid tool callable' do
        allow(RubyLLM.logger).to receive(:warn).and_call_original

        expect(mcp.tools.map(&:server_name)).to eq(['query'])
        expect(RubyLLM.logger).to have_received(:warn) do |&message|
          expect(message.call).to include('invalid_query', 'invalid x-mcp-header')
        end
        expect(mcp.call(:query, routing: { region: 'us-west1' }).text).to eq('ok')
      end
    end

    context 'with an annotation reached through an array' do
      let(:definitions) do
        [{ name: 'invalid_query', inputSchema: { type: 'object', properties: {
          routes: { type: 'array', items: definition[:inputSchema][:properties][:routing] }
        } } }]
      end

      it 'excludes the tool from the list offered to the model' do
        expect(mcp.tools).to be_empty
      end
    end
  end

  it 'reads responses sent as an event stream and yields their notifications' do
    stub_method('server/discover', result: discover_result)
    stub_method('tools/call', headers: { 'Content-Type' => 'text/event-stream' }, body: lambda { |request|
      id = JSON.parse(request.body)['id']
      progress = { jsonrpc: '2.0', method: 'notifications/progress', params: { progress: 1, total: 2 } }
      result = { jsonrpc: '2.0', id:, result: { content: [{ type: 'text', text: 'done' }] } }
      "event: message\ndata: #{progress.to_json}\n\nevent: message\ndata: #{result.to_json}\n\n"
    })
    notifications = []

    result = client.request('tools/call', { name: 'slow', arguments: {} }) { |message| notifications << message }

    expect(result).to eq('content' => [{ 'type' => 'text', 'text' => 'done' }])
    expect(notifications.map { |message| message['method'] }).to eq(['notifications/progress'])
  end

  it 'leaves OAuth state alone when the server reports an unrelated failure' do
    challenges = []
    http = described_class.new(url, on_challenge: ->(challenge) { challenges << challenge })
    stub_request(:post, url).to_return(status: 400, headers: { 'WWW-Authenticate' => 'Bearer realm="other"' })

    expect { http.request({ id: 1, method: 'tools/list' }, version: '2026-07-28') }
      .to raise_error(RubyLLM::MCP::Error)
    expect(challenges).to be_empty
  end

  it 'replaces invalid bytes in a JSON body' do
    stub_method('server/discover', result: discover_result)
    stub_method('tools/call', body: lambda { |request|
      %({"jsonrpc":"2.0","id":"#{JSON.parse(request.body)['id']}","result":{"text":"caf\xE9 €"}}).b
    })

    expect(client.request('tools/call', { name: 'search' })).to eq('text' => "caf\uFFFD €")
  end

  context 'when the event parser yields bytes it keeps' do
    let(:body) { %({"jsonrpc":"2.0","id":"1","result":{"text":"caf\xE9 €"}}).b }
    let(:stream) { described_class::Stream.new('1') }

    before do
      parser = instance_double(RubyLLM::Transport::EventStreamParser)
      allow(parser).to receive(:feed).and_yield('message', body)
      allow(RubyLLM::Transport::EventStreamParser).to receive(:new).and_return(parser)
    end

    it 'reads a frozen body' do
      body.freeze
      stream.feed('data')

      expect(stream.answer['result']).to eq('text' => "caf\uFFFD €")
    end

    it 'leaves the body as it was' do
      original = body.dup
      stream.feed('data')

      expect(body).to have_attributes(encoding: Encoding::BINARY, bytes: original.bytes)
    end
  end

  it 'goes on with a call when the server refuses the answer to its own request' do
    stub_method('server/discover', result: discover_result)
    stub_request(:post, url).with { |request| JSON.parse(request.body)['id'] == 'roots-1' }.to_return(status: 401)
    stub_method('tools/call', headers: { 'Content-Type' => 'text/event-stream' }, body: lambda { |request|
      ask = { jsonrpc: '2.0', id: 'roots-1', method: 'roots/list' }
      result = { jsonrpc: '2.0', id: JSON.parse(request.body)['id'], result: { content: [] } }
      "data: #{ask.to_json}\n\ndata: #{result.to_json}\n\n"
    })

    expect(client.request('tools/call', { name: 'deploy' })).to eq('content' => [])
  end

  it 'falls back to the initialize handshake when the server does not know server/discover' do
    stub_method('server/discover', status: 400, body: 'Bad Request: missing session')
    stub_method('initialize', headers: { 'Content-Type' => 'application/json', 'Mcp-Session-Id' => 'session-1' },
                              result: { protocolVersion: '2025-06-18', capabilities: {} })
    stub_method('notifications/initialized', status: 202, body: '')
    stub_method('tools/list', result: { tools: [] })

    client.request('tools/list')

    expect(client.version).to eq('2025-06-18')
    expect(
      a_request(:post, url).with(headers: { 'Mcp-Session-Id' => 'session-1', 'Mcp-Protocol-Version' => '2025-06-18' })
    ).to have_been_made.twice
  end

  it 'does not fall back when a modern server rejects the protocol version' do
    stub_method('server/discover', status: 400, error: {
                  code: -32_022, message: 'Unsupported protocol version', data: { supported: ['2027-01-01'] }
                })

    expect { client.server }.to raise_error(RubyLLM::MCP::Error, 'Unsupported protocol version')
    expect(a_request(:post, url).with { |request| request.body.include?('initialize') }).not_to have_been_made
  end

  it "raises the scopes and reason of a server's insufficient scope challenge" do
    stub_method('server/discover', result: discover_result)
    stub_method('tools/call', status: 403, body: '', headers: {
                  'WWW-Authenticate' => 'Bearer error="insufficient_scope", scope="repo read:org", ' \
                                        'error_description="Additional scopes required: repo"'
                })

    expect { client.request('tools/call', { name: 'list_issues' }) }
      .to raise_error(RubyLLM::MCP::InsufficientScopeError) { |error|
        expect([error.message, error.provider_message, error.error_code, error.scopes])
          .to eq(['mcp.example.com refused the request: Additional scopes required: repo',
                  'Additional scopes required: repo', 'insufficient_scope', %w[repo read:org]])
        expect(error).to be_a(RubyLLM::ForbiddenError)
      }
  end

  it 'finds the scope challenge among challenges for other schemes' do
    stub_method('server/discover', result: discover_result)
    stub_method('tools/call', status: 403, body: '', headers: {
                  'WWW-Authenticate' => 'DPoP error="invalid_token", Bearer error="insufficient_scope", scope="repo"'
                })

    expect { client.request('tools/call', { name: 'list_issues' }) }
      .to raise_error(RubyLLM::MCP::InsufficientScopeError) { |error| expect(error.scopes).to eq(['repo']) }
  end

  it 'raises a plain forbidden error for a 403 without a scope challenge' do
    stub_method('server/discover', result: discover_result)
    stub_method('tools/call', status: 403, body: '',
                              headers: { 'WWW-Authenticate' => 'Bearer error="invalid_token"' })

    expect { client.request('tools/call', { name: 'list_issues' }) }
      .to raise_error(RubyLLM::ForbiddenError, 'mcp.example.com refused the request: invalid_token') { |error|
        expect(error).not_to be_a(RubyLLM::MCP::InsufficientScopeError)
      }
  end

  describe 'cancellation' do
    let(:cancel) { -> { raise RubyLLM::CancelledError } }

    before do
      stub_method('tools/call', headers: { 'Content-Type' => 'text/event-stream' },
                                body: "event: message\ndata: {}\n\n")
      stub_method('notifications/cancelled', status: 202, body: '')
    end

    it 'closes the stream of a 2026-07-28 request' do
      stub_method('server/discover', result: discover_result)

      expect { RubyLLM::Support::Cancellation.watch(cancel) { client.request('tools/call', { name: 'slow' }) } }
        .to raise_error(RubyLLM::CancelledError)
      expect(a_request(:post, url).with { |request| request.body.include?('notifications/cancelled') })
        .not_to have_been_made
    end

    it 'tells an older server that the request is cancelled' do
      stub_method('server/discover', status: 404, body: '')
      stub_method('initialize', result: { protocolVersion: '2025-06-18', capabilities: {} })
      stub_method('notifications/initialized', status: 202, body: '')

      client.server
      expect { RubyLLM::Support::Cancellation.watch(cancel) { client.request('tools/call', { name: 'slow' }) } }
        .to raise_error(RubyLLM::CancelledError)
      expect(a_request(:post, url).with { |request| request.body.include?('notifications/cancelled') })
        .to have_been_made
    end

    it 'reuses the client after a stream is cancelled without retrying the cancelled call' do
      stub_method('server/discover', result: discover_result)
      client.server

      expect { RubyLLM::Support::Cancellation.watch(cancel) { client.request('tools/call', { name: 'slow' }) } }
        .to raise_error(RubyLLM::CancelledError)
      stub_method('tools/call', result: { content: [{ type: 'text', text: 'ready' }] })

      expect(client.request('tools/call', { name: 'echo' }).dig('content', 0, 'text')).to eq('ready')
      expect(a_request(:post, url).with { |request| JSON.parse(request.body)['method'] == 'tools/call' })
        .to have_been_made.twice
    ensure
      client.close
    end
  end

  describe 'sessions of older servers' do
    let(:ended) { [] }

    before do
      sessions = 0
      stub_request(:post, url).to_return do |request|
        body = JSON.parse(request.body)
        case body['method']
        when 'server/discover' then { status: 404, body: '' }
        when 'initialize'
          sessions += 1
          { headers: { 'Content-Type' => 'application/json', 'Mcp-Session-Id' => "session-#{sessions}" },
            body: json_rpc(result: { protocolVersion: '2025-06-18', capabilities: {} }).call(request) }
        else
          next { status: 202, body: '' } unless body['id']
          next { status: 404, body: '' } if ended.include?(request.headers['Mcp-Session-Id'])

          { headers: { 'Content-Type' => 'application/json' }, body: json_rpc(result: { tools: [] }).call(request) }
        end
      end
    end

    def initializations
      a_request(:post, url).with do |request|
        JSON.parse(request.body)['method'] == 'initialize' && !request.headers.key?('Mcp-Session-Id')
      end
    end

    it 'binds notifications to a session only after a complete handshake' do
      transport = described_class.new(url)
      notification = { method: 'notifications/initialized' }
      transport.notify(notification, version: '2025-06-18')
      empty = stub_method('initialize', status: 202, body: '')
      expect { transport.request({ id: 1, method: 'initialize' }, version: nil) }
        .to raise_error(RubyLLM::MCP::Error, /did not answer/)
      expect(transport.session).to be_nil
      expect(transport.session_key).to be_nil
      expect(transport.session_server).to be_nil
      remove_request_stub(empty)
      transport.request({ id: 2, method: 'initialize' }, version: nil)
      transport.notify(notification, version: '2025-06-18')
      expect(a_request(:post, url).with(headers: { 'Mcp-Session-Id' => 'session-1' })).to have_been_made.once
    end

    it 'ends a session on close while an RPC still has a reference to it' do
      deleted = stub_request(:delete, url).with(headers: { 'Mcp-Session-Id' => 'session-1' }).to_return(status: 204)
      stub_request(:post, url).with { |r| r.body.include?('tools/call') }.to_return do |r|
        client.close
        expect(deleted).to have_been_made.once
        { headers: { 'Content-Type' => 'application/json' }, body: json_rpc(result: {}).call(r) }
      end
      client.request('tools/call')
      expect(deleted).to have_been_made.once
    end

    it 'releases an allocation after a handshake returns an unsupported revision' do
      headers = { 'Content-Type' => 'application/json', 'Mcp-Session-Id' => 'allocated' }
      stub_method('initialize', headers:, result: { protocolVersion: '2021-01-01' })
      deleted = stub_request(:delete, url).with(headers: { 'Mcp-Session-Id' => 'allocated' }).to_return(status: 204)
      expect { client.server }.to raise_error(RubyLLM::MCP::Error, /does not speak/)
      expect(deleted).to have_been_made.once
      expect(a_request(:post, url).with(headers: { 'Mcp-Session-Id' => 'allocated' })).not_to have_been_made
    end

    it 'releases the new session if the server refuses the initialized notification' do
      rejected = stub_method('notifications/initialized', status: 503, body: '')
      headers = { 'Mcp-Session-Id' => 'session-1', 'MCP-Protocol-Version' => '2025-06-18' }
      deleted = stub_request(:delete, url).with(headers:).to_return do
        RubyLLM::Support::Cancellation.check
        { status: 204 }
      end
      expect { client.server }.to raise_error(RubyLLM::MCP::Error, /503/)
      expect(deleted).to have_been_made.once
      expect(client.version).to be_nil

      remove_request_stub(rejected)
      expect(client.request('tools/list')).to eq('tools' => [])
      expect(initializations).to have_been_made.twice
      expect(deleted).to have_been_made.once
    end

    it 'closes a legacy client between discovery and the first subscription request' do
      transport = described_class.new(url)
      listening = RubyLLM::MCP::Client.new(transport)
      stub_request(:delete, url).to_return(status: 204)
      allow(listening).to receive(:server).and_wrap_original do |original, *args|
        original.call(*args).tap { listening.close }
      end
      expect { listening.listen({}) { nil } }.to raise_error(RubyLLM::MCP::SessionExpired)
      expect(a_request(:post, url).with { |r| r.body.include?('ping') }).not_to have_been_made
      expect(a_request(:get, url)).not_to have_been_made
      expect(initializations).to have_been_made.once
    end

    context 'without a server-issued session ID' do
      before { stub_method('initialize', result: { protocolVersion: '2025-11-25' }) }

      it 'leaves no handshake behind when initialized fails without a session ID' do
        transport = described_class.new(url)
        pending = RubyLLM::MCP::Client.new(transport)
        stub_method('notifications/initialized', status: 503, body: '')

        expect { pending.server }.to raise_error(RubyLLM::MCP::Error, /503/)
        expect(transport.session_key).to be_nil
        expect(a_request(:delete, url)).not_to have_been_made
      end

      it 'rejects an unsupported revision without attempting to delete a session' do
        stub_method('initialize', result: { protocolVersion: '2021-01-01' })
        expect { client.server }.to raise_error(RubyLLM::MCP::Error, /does not speak/)
        expect(a_request(:delete, url)).not_to have_been_made
      end

      it 'uses the current handshake when opening a legacy stream directly' do
        transport = described_class.new(url)
        transport.request({ id: 1, method: 'initialize' }, version: nil)
        get = stub_request(:get, url).with { |request| !request.headers.key?('Mcp-Session-Id') }
                                     .to_return(headers: { 'Content-Type' => 'text/event-stream' })
        expect(transport.listen(nil, version: '2025-11-25')).to be_nil
        expect(get).to have_been_made.once
      end

      it 'does not open a stream after the caller closed the client during acknowledgment' do
        stub_request(:get, url).to_return(headers: { 'Content-Type' => 'text/event-stream' })
        expect do
          client.listen(resourceSubscriptions: ['file:///a']) { client.close }
        end.to raise_error(RubyLLM::MCP::SessionExpired)
        expect(a_request(:get, url)).not_to have_been_made
        expect(a_request(:delete, url)).not_to have_been_made
        expect(initializations).to have_been_made.once
      end

      it 'retries setup on the replacement session even though both IDs are nil' do
        attempts = 0
        stub_request(:post, url).with { |r| r.body.include?('resources/subscribe') }.to_return do |r|
          attempts += 1
          if attempts == 1
            client.close
            client.server
          end
          { headers: { 'Content-Type' => 'application/json' }, body: json_rpc(result: {}).call(r) }
        end
        stub_request(:get, url).to_return(headers: { 'Content-Type' => 'text/event-stream' })
        heard = []
        client.listen(resourceSubscriptions: ['file:///a']) { |event| heard << event['method'] }

        expect(heard).to eq([RubyLLM::MCP::Client::ACKNOWLEDGED])
        expect(attempts).to eq(2)
        expect(initializations).to have_been_made.twice
      end

      it 'discards late events even if the client already reconnected without an ID' do
        stub_request(:get, url).to_return do |r|
          expect(r.headers).not_to have_key('Mcp-Session-Id')
          client.close
          client.server
          event = { jsonrpc: '2.0', method: 'notifications/resources/updated', params: { uri: 'file:///a' } }
          { headers: { 'Content-Type' => 'text/event-stream' }, body: "data: #{event.to_json}\n\n" }
        end
        heard = []
        client.listen(resourceSubscriptions: ['file:///a']) { |event| heard << event['method'] }
        expect(heard).to eq([RubyLLM::MCP::Client::ACKNOWLEDGED])
        expect(a_request(:delete, url)).not_to have_been_made
        expect(initializations).to have_been_made.twice
      end
    end

    it 'subscribes again if a parallel handshake completes during setup' do
      sessions = []
      stub_request(:post, url).with { |r| r.body.include?('resources/subscribe') }.to_return do |r|
        sessions << r.headers['Mcp-Session-Id']
        if sessions.one?
          ended << 'session-1'
          client.request('tools/list')
        end
        { headers: { 'Content-Type' => 'application/json' }, body: json_rpc(result: {}).call(r) }
      end
      stub_request(:get, url).with(headers: { 'Mcp-Session-Id' => 'session-2' })
                             .to_return(headers: { 'Content-Type' => 'text/event-stream' })
      2.times { client.listen(resourceSubscriptions: ['file:///a']) { nil } }

      expect(sessions).to eq(%w[session-1 session-2 session-2])
      expect(initializations).to have_been_made.twice
    end

    it 'starts a new session when the server ends the old one' do
      client.request('tools/list')
      ended << 'session-1'

      expect(client.request('tools/list')).to eq('tools' => [])
      expect(initializations).to have_been_made.twice
      expect(a_request(:post, url).with(headers: { 'Mcp-Session-Id' => 'session-2' })).to have_been_made.twice
    end

    it 'repeats every resource subscription when the session expires partway through setup' do
      sessions = []
      stub_request(:post, url).with { |r| r.body.include?('resources/subscribe') }.to_return do |r|
        sessions << [r.headers['Mcp-Session-Id'], JSON.parse(r.body).dig('params', 'uri')]
        next { status: 404 } if sessions.size == 2

        { headers: { 'Content-Type' => 'application/json' }, body: json_rpc(result: {}).call(r) }
      end
      stub_request(:get, url).with(headers: { 'Mcp-Session-Id' => 'session-2' })
                             .to_return(headers: { 'Content-Type' => 'text/event-stream' })
      acknowledgments = []
      client.listen(resourceSubscriptions: %w[file:///a file:///b]) { |event| acknowledgments << event['method'] }

      expect(acknowledgments).to eq([RubyLLM::MCP::Client::ACKNOWLEDGED])
      expect(sessions).to eq(%w[session-1 session-2].product(%w[file:///a file:///b]))
    end

    it 'retries a broken subscription setup only once' do
      ended.push('session-1', 'session-2')
      stub_request(:get, url).to_return(headers: { 'Content-Type' => 'text/event-stream' })

      expect { client.listen({}) { nil } }.to raise_error(RubyLLM::MCP::SessionExpired)
      expect(a_request(:get, url)).not_to have_been_made
    end

    it 'gives up when the new session ends too' do
      client.request('tools/list')
      ended.push('session-1', 'session-2')

      expect { client.request('tools/list') }.to raise_error(RubyLLM::MCP::Error, 'mcp.example.com ended the session')
      expect(initializations).to have_been_made.twice
    end

    it 'keeps the session a request started while another request waited on the old one' do
      client.request('tools/list')
      recovered_meanwhile = lambda do |_request|
        ended << 'session-1'
        client.request('tools/list')
        { status: 404, body: '' }
      end
      stub_request(:post, url)
        .with { |request| JSON.parse(request.body)['method'] == 'tools/call' }
        .to_return(recovered_meanwhile, { headers: { 'Content-Type' => 'application/json' },
                                          body: json_rpc(result: { content: [] }) })

      expect(client.request('tools/call')).to eq('content' => [])
      expect(initializations).to have_been_made.twice
    end

    it 'keeps the session a request started while the session stream waited on the old one' do
      client.request('tools/list')
      stub_request(:get, url).to_return do
        ended << 'session-1'
        client.request('tools/list')
        { status: 404, body: '' }
      end

      expect { client.listen({}) { nil } }.to raise_error(RubyLLM::MCP::SessionExpired)
      expect(initializations).to have_been_made.twice
      expect(a_request(:get, url).with(headers: { 'Mcp-Session-Id' => 'session-1' })).to have_been_made.once
    end

    it 'gives callable headers the HTTP method of each request' do
      verbs = []
      headers = lambda do |verb|
        verbs << verb
        {}
      end
      client = RubyLLM::MCP::Client.new(described_class.new(url, headers:))
      stub_request(:get, url).to_return(status: 405)
      stub_request(:delete, url).to_return(status: 204)

      client.request('tools/list')
      expect { client.listen({}) { nil } }.to raise_error(RubyLLM::MCP::Error, 'mcp.example.com sends no events')
      client.close

      expect(verbs.uniq).to eq(%w[POST GET DELETE])
    end

    it 'ends the session once even if the server refuses deletion and the client closes again' do
      stub_request(:delete, url).to_return(status: 405)
      transport = described_class.new(url, headers: { 'Authorization' => 'Bearer secret' })
      session_client = RubyLLM::MCP::Client.new(transport)
      session_client.request('tools/list')

      expect { session_client.close }.to change(transport, :session).from('session-1').to(nil)
      session_client.close

      expect(a_request(:delete, url).with(headers: {
                                            'Mcp-Session-Id' => 'session-1', 'MCP-Protocol-Version' => '2025-06-18',
                                            'Authorization' => 'Bearer secret'
                                          })).to have_been_made.once
      session_client.request('tools/list')
      expect(initializations).to have_been_made.twice
    end

    def client_without_streaming_headers
      adapter = Class.new(Faraday::Adapter::NetHttp) do
        def call(env)
          on_data = env.request.on_data
          env.request.on_data = ->(chunk, size, _env = nil) { on_data.call(chunk, size) }
          super
        end
      end
      config = RubyLLM.config.dup.tap { |copy| copy.faraday_adapter = adapter }

      RubyLLM::MCP::Client.new(described_class.new(url, config:))
    end

    it 'keeps the session when the adapter passes no response to on_data, as Faraday 1 does' do
      client_without_streaming_headers.request('tools/list')

      expect(a_request(:post, url).with(headers: { 'Mcp-Session-Id' => 'session-1' })).to have_been_made.twice
    end

    it 'keeps a successful handshake when its session header arrives only on an HTTP error' do
      stub_method('initialize', status: 400, result: { protocolVersion: '2025-11-25' },
                                headers: { 'Content-Type' => 'application/json', 'Mcp-Session-Id' => 'late' })

      client_without_streaming_headers.request('tools/list')

      expect(a_request(:post, url).with(headers: { 'Mcp-Session-Id' => 'late' })).to have_been_made.twice
    end
  end

  it 'hands a request in a JSON body to the receiver once' do
    received = []
    stream = described_class::Stream.new('call') { |message| received << message }
    stream.feed({ jsonrpc: '2.0', id: 'ping-1', method: 'ping' }.to_json)

    3.times { stream.answer }

    expect(received.map { |message| message['id'] }).to eq(['ping-1'])
  end

  describe 'streams that end before the answer' do
    let(:events) { { 'Content-Type' => 'text/event-stream' } }
    let(:progress) { { jsonrpc: '2.0', method: 'notifications/progress', params: { progress: 1 } }.to_json }

    def event(data = '', id: nil, retry_after: nil)
      fields = { id:, retry: retry_after, data: }.compact
      "#{fields.map { |field, value| "#{field}: #{value}" }.join("\n")}\n\n"
    end

    def answer(request)
      { jsonrpc: '2.0', id: JSON.parse(request.body)['id'], result: { content: [] } }.to_json
    end

    def calls
      a_request(:post, url).with { |request| JSON.parse(request.body)['method'] == 'tools/call' }
    end

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    context 'with a 2026-07-28 server' do
      before { stub_method('server/discover', result: discover_result) }

      def idempotent_client(*names)
        RubyLLM::MCP::Client.new(described_class.new(url, idempotent: names.method(:include?)))
      end

      it 'sends an idempotent tool call again with a new ID' do
        ids = []
        stub_method('tools/call', headers: events, body: lambda { |request|
          ids << JSON.parse(request.body)['id']
          ids.one? ? event(progress) : event(answer(request))
        })

        expect(idempotent_client('slow').request('tools/call', { name: 'slow' })).to eq('content' => [])
        expect(ids.uniq.size).to eq(2)
        expect(a_request(:get, url)).not_to have_been_made
      end

      it 'gives up on an idempotent tool call after a few attempts' do
        stub_method('tools/call', headers: events, body: event(progress))

        expect { idempotent_client('slow').request('tools/call', { name: 'slow' }) }
          .to raise_error(RubyLLM::MCP::Error, 'mcp.example.com did not answer tools/call')
        expect(calls).to have_been_made.times(4)
      end

      it 'does not send a tool call again unless it is idempotent' do
        stub_method('tools/call', headers: events, body: event(progress))

        expect { idempotent_client('other').request('tools/call', { name: 'deploy' }) }
          .to raise_error(RubyLLM::MCP::Error, 'mcp.example.com did not answer tools/call')
        expect(calls).to have_been_made.once
      end

      it 'does not send a tool call again without a way to tell it is idempotent' do
        stub_method('tools/call', headers: events, body: event(progress))

        expect { client.request('tools/call', { name: 'deploy' }) }
          .to raise_error(RubyLLM::MCP::Error, /did not answer/)
        expect(calls).to have_been_made.once
      end

      it 'does not send a call again for a tool whose annotations are not an object' do
        stub_method('tools/list', result: { tools: [{ name: 'lookup', annotations: [] }] })
        stub_method('tools/call', headers: events, body: event(progress))

        expect { RubyLLM.mcp(url:).call(:lookup) }.to raise_error(RubyLLM::MCP::Error, /did not answer/)
        expect(calls).to have_been_made.once
      end

      it 'does not fetch the tools again to decide on a call' do
        stub_method('tools/list', result: { tools: [{ name: 'lookup', annotations: { idempotentHint: true } }] })
        mcp = RubyLLM.mcp(url:)
        stub_method('tools/call', headers: events, body: lambda { |_request|
          mcp.send(:forget_tools)
          event(progress)
        })

        expect { mcp.call(:lookup) }.to raise_error(RubyLLM::MCP::Error, /did not answer/)
        expect(calls).to have_been_made.once
      end

      it 'sends other requests again' do
        ids = []
        stub_method('tools/list', headers: events, body: lambda { |request|
          ids << JSON.parse(request.body)['id']
          ids.one? ? event(progress) : event(answer(request))
        })

        expect(client.request('tools/list')).to eq('content' => [])
        expect(ids.uniq.size).to eq(2)
      end

      it 'sends a call again only for tools the server marks idempotent' do
        tools = [{ name: 'lookup', annotations: { idempotentHint: true } }, { name: 'deploy' }]
        stub_method('tools/list', result: { tools: })
        stub_method('tools/call', headers: events, body: event(progress))
        mcp = RubyLLM.mcp(url:)

        expect { mcp.call(:lookup) }.to raise_error(RubyLLM::MCP::Error, /did not answer/)
        expect(calls).to have_been_made.times(4)

        WebMock.reset_executed_requests!
        expect { mcp.call(:deploy) }.to raise_error(RubyLLM::MCP::Error, /did not answer/)
        expect(calls).to have_been_made.once

        WebMock.reset_executed_requests!
        expect { mcp.call(:unlisted) }.to raise_error(RubyLLM::MCP::Error, /did not answer/)
        expect(calls).to have_been_made.once
      end

      it 'skips event data that is not a JSON-RPC message' do
        stub_method('tools/call', headers: events, body: ->(request) { event('"keep-alive"') + event(answer(request)) })

        expect(client.request('tools/call', { name: 'slow' })).to eq('content' => [])
      end

      it 'does not send the request again after a JSON body without the answer' do
        stub_method('tools/call', body: { jsonrpc: '2.0', id: 'another', result: {} }.to_json)

        expect { client.request('tools/call', { name: 'slow' }) }.to raise_error(RubyLLM::MCP::Error, /did not answer/)
        expect(calls).to have_been_made.once
      end
    end

    context 'with an older server' do
      before do
        stub_method('server/discover', status: 404, body: '')
        stub_method('initialize', headers: { 'Content-Type' => 'application/json', 'Mcp-Session-Id' => 'session-1' },
                                  result: { protocolVersion: '2025-11-25', capabilities: {} })
        stub_method('notifications/initialized', status: 202, body: '')
      end

      it 'resumes the stream from its last event after the wait the server asks for' do
        call = nil
        stub_method('tools/call', headers: events, body: lambda { |request|
          call = request
          event(id: 'event-1', retry_after: 200) + event(progress, id: 'event-2')
        })
        stub_request(:get, url).to_return(headers: events, body: ->(_) { event(answer(call), id: 'event-3') })
        notifications = []
        started = monotonic_now

        result = client.request('tools/call', { name: 'slow' }) { |message| notifications << message }

        expect(result).to eq('content' => [])
        expect(monotonic_now - started).to be >= 0.2
        expect(notifications.map { |message| message['method'] }).to eq(['notifications/progress'])
        expect(a_request(:get, url).with(headers: {
                                           'Accept' => 'text/event-stream', 'Last-Event-ID' => 'event-2',
                                           'Mcp-Session-Id' => 'session-1', 'MCP-Protocol-Version' => '2025-11-25',
                                           'Authorization' => 'Bearer secret'
                                         })).to have_been_made.once
        expect(calls).to have_been_made.once
      end

      it 'resumes from an event ID and wait the server sends without data' do
        call = nil
        stub_method('tools/call', headers: events, body: lambda { |request|
          call = request
          "#{event(progress)}id: event-2\nretry: 200\n\n"
        })
        stub_request(:get, url).to_return(headers: events, body: ->(_) { event(answer(call), id: 'event-3') })
        started = monotonic_now

        expect(client.request('tools/call', { name: 'slow' })).to eq('content' => [])
        expect(monotonic_now - started).to be >= 0.2
        expect(a_request(:get, url).with(headers: { 'Last-Event-ID' => 'event-2' })).to have_been_made.once
      end

      it 'resumes again from the last event when a resumed stream carries no event ID' do
        call = nil
        stub_method('tools/call', headers: events, body: lambda { |request|
          call = request
          event(progress, id: 'event-1', retry_after: 0)
        })
        stub_request(:get, url).to_return({ headers: events, body: ": keepalive\n\n#{event(progress)}" },
                                          { headers: events, body: ->(_) { event(answer(call), id: 'event-2') } })

        expect(client.request('tools/call', { name: 'slow' })).to eq('content' => [])
        expect(a_request(:get, url).with(headers: { 'Last-Event-ID' => 'event-1' })).to have_been_made.twice
      end

      it 'gives up on a stream without event IDs' do
        stub_method('tools/call', headers: events, body: event(progress))

        expect { client.request('tools/call', { name: 'slow' }) }.to raise_error(RubyLLM::MCP::Error, /did not answer/)
        expect(a_request(:get, url)).not_to have_been_made
      end

      it 'gives up after a few resumptions' do
        stub_method('tools/call', headers: events, body: event(id: 'event-1', retry_after: 0))
        stub_request(:get, url).to_return(headers: events, body: event(id: 'event-2', retry_after: 0))

        expect { client.request('tools/call', { name: 'slow' }) }.to raise_error(RubyLLM::MCP::Error, /did not answer/)
        expect(a_request(:get, url)).to have_been_made.times(3)
      end

      it 'gives up rather than wait longer than the timeout' do
        stub_method('tools/call', headers: events, body: event(id: 'event-1', retry_after: 3_600_000))

        expect { client.request('tools/call', { name: 'slow' }) }.to raise_error(RubyLLM::MCP::Error, /did not answer/)
        expect(a_request(:get, url)).not_to have_been_made
      end

      it 'stops waiting when the chat is cancelled' do
        stub_method('tools/call', headers: events, body: event(id: 'event-1', retry_after: 60_000))
        stub_method('notifications/cancelled', status: 202, body: '')
        client.server
        started = monotonic_now
        cancel = -> { raise RubyLLM::CancelledError if monotonic_now - started > 0.2 }

        expect { RubyLLM::Support::Cancellation.watch(cancel) { client.request('tools/call', { name: 'slow' }) } }
          .to raise_error(RubyLLM::CancelledError)
        expect(monotonic_now - started).to be < 5
        expect(a_request(:get, url)).not_to have_been_made
      end
    end
  end

  describe 'over a real connection' do
    around do |example|
      WebMock.disable!
      example.run
    ensure
      WebMock.enable!
    end

    def serve(responses, timeout: 3)
      server = TCPServer.new('127.0.0.1', 0)
      sockets = []
      worker = Thread.new do
        responses.each do |respond|
          socket = server.accept
          sockets << socket
          head = socket.gets("\r\n\r\n")
          respond.call(socket, JSON.parse(socket.read(head[/^content-length: (\d+)/i, 1].to_i)))
        end
      end
      address = "http://127.0.0.1:#{server.addr[1]}/mcp"
      transport = described_class.new(address, timeout:, idempotent: ->(_name) { true })
      yield RubyLLM::MCP::Client.new(transport)
    ensure
      worker&.kill
      sockets&.each(&:close)
      server&.close
    end

    def discovered(socket, request)
      body = { jsonrpc: '2.0', id: request['id'], result: discover_result }.to_json
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" \
                   "Connection: close\r\n\r\n#{body}")
      socket.close
    end

    def open_stream(socket, *events, close: false)
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n" \
                   "#{"Connection: close\r\n" if close}\r\n")
      events.each { |data| socket.write("#{data.bytesize.to_s(16)}\r\n#{data}\r\n") }
    end

    def answer(request)
      "data: #{{ jsonrpc: '2.0', id: request['id'], result: { content: [] } }.to_json}\n\n"
    end

    it 'returns the answer while the server keeps the stream open' do
      serve([method(:discovered), ->(socket, request) { open_stream(socket, answer(request)) }]) do |client|
        expect(client.request('tools/call', { name: 'slow' })).to eq('content' => [])
      end
    end

    it 'sends an idempotent call again when the connection breaks midway' do
      broken = lambda do |socket, _request|
        open_stream(socket, "data: #{{ jsonrpc: '2.0', method: 'notifications/progress', params: {} }.to_json}\n\n")
        socket.close
      end

      serve([method(:discovered), broken, ->(socket, request) { open_stream(socket, answer(request)) }]) do |client|
        expect(client.request('tools/call', { name: 'slow' })).to eq('content' => [])
      end
    end

    describe 'the deadline of a request' do
      include_context 'with a stubbed clock'

      def write_slowly(socket, events)
        open_stream(socket)
        events.each do |data|
          clock.now += 6
          socket.write("#{data.bytesize.to_s(16)}\r\n#{data}\r\n")
          yield if block_given?
        end
      rescue SystemCallError
        nil
      end

      it 'times out while the server only keeps the stream alive' do
        keep_alive = ->(socket, _request) { write_slowly(socket, [": ping\n\n"] * 3) }

        serve([method(:discovered), keep_alive], timeout: 10) do |client|
          expect { client.request('tools/call', { name: 'stuck' }) }
            .to raise_error(RubyLLM::ConnectionError, /in time/)
        end
      end

      it 'times out while the server only sends blank lines' do
        skip 'Faraday 1 has no response headers while streaming' if Faraday::VERSION.start_with?('1.')

        blank_lines = ->(socket, _request) { write_slowly(socket, ["\n\n"] * 3) }

        serve([method(:discovered), blank_lines], timeout: 10) do |client|
          expect { client.request('tools/call', { name: 'stuck' }) }
            .to raise_error(RubyLLM::ConnectionError, /in time/)
        end
      end

      it 'waits longer than the timeout while the server reports progress' do
        progress = "data: #{{ jsonrpc: '2.0', method: 'notifications/progress', params: {} }.to_json}\n\n"
        received = Queue.new
        report = lambda do |socket, request|
          write_slowly(socket, [*Array.new(10, progress), answer(request)]) { received.pop }
        end

        serve([method(:discovered), report], timeout: 10) do |client|
          result = client.request('tools/call', { name: 'slow' }) { |message| received << message }

          expect(result).to eq('content' => [])
        end
      end
    end

    it 'reuses a pooled adapter after abandoning an open event stream' do
      require 'faraday/net_http_persistent'

      keep_open = lambda do |socket, request|
        open_stream(socket, answer(request), close: true)
        sleep 2
        socket.write("0\r\n\r\n")
        socket.close
      rescue StandardError
        nil
      end

      RubyLLM.configure { |config| config.faraday_adapter = :net_http_persistent }
      serve([method(:discovered), keep_open, keep_open]) do |client|
        expect(client.request('tools/call', { name: 'slow' })).to eq('content' => [])
        expect(client.request('tools/call', { name: 'slow' })).to eq('content' => [])
      end
    ensure
      RubyLLM.configure { |config| config.faraday_adapter = :net_http }
    end
  end

  describe 'the connection of a subscription' do
    let(:adapter) do
      Class.new(Faraday::Adapter) do
        attr_reader :connection_options
      end
    end

    before { Faraday::Adapter.register_middleware(spec_listener: adapter, async_http: adapter) }

    after do
      Faraday::Adapter.unregister_middleware(:spec_listener)
      Faraday::Adapter.unregister_middleware(:async_http)
    end

    def streams(faraday_adapter)
      config = RubyLLM.config.dup.tap { |settings| settings.faraday_adapter = faraday_adapter }
      described_class.new(url, timeout: 5, config:).send(:streams)
    end

    it 'waits a day for the next byte, whatever the timeout' do
      connection = streams(:spec_listener)

      expect(connection.options).to have_attributes(timeout: 5, read_timeout: 86_400)
      expect(connection.builder.adapter.build.connection_options).to eq({})
    end

    it 'tells async-http-faraday so in its own options' do
      expect(streams(:async_http).builder.adapter.build.connection_options).to eq(read_timeout: 86_400)
    end

    it 'gives async-http-faraday no limit on the whole stream, but keeps it on requests' do
      config = RubyLLM.config.dup.tap { |settings| settings.faraday_adapter = :async_http }
      http = described_class.new(url, timeout: 5, config:)

      expect(http.send(:streams).options).to have_attributes(timeout: nil, read_timeout: 86_400)
      expect(http.instance_variable_get(:@connection).options.timeout).to eq(5)
    end
  end

  describe 'listening over a real connection' do
    let(:changes) { Queue.new }
    let(:mcp) do
      url = server.url
      changes = self.changes
      Class.new(RubyLLM::MCP) do
        url url
        after_change { |change| changes << change }
      end.new
    end

    around do |example|
      WebMock.disable!
      example.run
    ensure
      WebMock.enable!
    end

    before do
      stub_const('RubyLLM::MCP::Listener::RETRY_DELAY', 0.01)
      allow(RubyLLM.logger).to receive(:warn)
    end

    after do
      mcp.close
      server.close
    end

    def next_change
      Timeout.timeout(5) { changes.pop }
    end

    def eventually
      Timeout.timeout(5) do
        loop do
          result = yield
          return result if result

          sleep 0.01
        end
      end
    end

    def modern_server
      MCPStreams::Server.new do |request, reply|
        case request.rpc_method
        when 'server/discover'
          reply.json(result: { supportedVersions: ['2026-07-28'],
                               capabilities: { tools: { listChanged: true }, resources: { subscribe: true } } })
        when 'subscriptions/listen' then yield(request, reply)
        when 'tools/list' then reply.json(result: { tools: [] })
        end
      end
    end

    def legacy_server(events:)
      MCPStreams::Server.new do |request, reply|
        case request.verb == 'GET' ? 'GET' : request.rpc_method
        when 'server/discover' then reply.status(404)
        when 'initialize'
          reply.json(headers: { 'Mcp-Session-Id' => 'session-1' },
                     result: { protocolVersion: '2025-06-18',
                               capabilities: { tools: { listChanged: true }, resources: { subscribe: true } } })
        when 'GET' then events ? reply.stream : reply.status(405)
        when 'resources/subscribe', 'ping' then reply.json(result: {})
        else reply.status(202)
        end
      end
    end

    def subscription_id
      server.requests_for('subscriptions/listen').last.body['id']
    end

    def changed(method, **params)
      meta = { 'io.modelcontextprotocol/subscriptionId' => subscription_id }
      server.push(jsonrpc: '2.0', method:, params: params.merge(_meta: meta))
    end

    context 'with a 2026-07-28 server' do
      let(:server) do
        modern_server do |request, reply|
          reply.stream(jsonrpc: '2.0', method: 'notifications/subscriptions/acknowledged',
                       params: { _meta: { 'io.modelcontextprotocol/subscriptionId' => request.body['id'] },
                                 notifications: request.body.dig('params', 'notifications') })
        end
      end

      it 'subscribes on a stream that stays open, with the standard headers' do
        mcp.listen(resources: ['file:///notes.md'])

        listen = server.requests_for('subscriptions/listen').first
        expect(listen.headers)
          .to include('mcp-method' => 'subscriptions/listen', 'mcp-protocol-version' => '2026-07-28')
        expect(listen.body.dig('params', 'notifications'))
          .to eq('toolsListChanged' => true, 'resourceSubscriptions' => ['file:///notes.md'])

        changed('notifications/resources/updated', uri: 'file:///notes.md')
        expect(next_change).to have_attributes(uri: 'file:///notes.md')
      end

      it 'runs after_change when the resource list changes, and not for notifications it does not know' do
        mcp.listen

        changed('notifications/message', level: 'info')
        changed('notifications/resources/list_changed')

        expect(next_change).to eq(:resources)
        expect(changes).to be_empty
      end

      it 'keeps a subscription the server leaves quiet for longer than the timeout' do
        url = server.url
        changes = self.changes
        quiet = Class.new(RubyLLM::MCP) do
          url url
          timeout 0.3
          after_change { |change| changes << change }
        end.new.listen

        sleep 1
        changed('notifications/tools/list_changed')

        expect(next_change).to eq(:tools)
        expect(server.requests_for('subscriptions/listen').size).to eq(1)
      ensure
        quiet&.close
      end

      it 'holds 120 listeners in fibers on one thread, starting no threads, until they close' do
        url = server.url
        heard = []
        served = server.instance_variable_get(:@threads)
        before = Thread.list
        during = nil

        in_reactor do
          needs_deferrable_async
          servers = Array.new(120) { RubyLLM.mcp(url:).listen(concurrency: :fibers) { |change| heard << change } }
          during = (Thread.list - before - served).select(&:alive?)
          changed('notifications/tools/list_changed')
          eventually { heard.size == 120 }
          servers.each(&:close)
        end

        expect(during).to be_empty
        expect(heard).to eq([:tools] * 120)
        expect(eventually { server.open_streams.zero? }).to be(true)
      end

      it 'listens with concurrency: false in fibers on one thread, starting no threads' do
        url = server.url
        heard = []
        threads = nil

        in_reactor do |reactor|
          listeners = Array.new(20) do
            reactor.async do
              RubyLLM.mcp(url:).listen(concurrency: false) { |change| break heard << change }
            end
          end
          eventually { server.open_streams == 20 }
          threads = Thread.list.count { |thread| thread.name == 'ruby_llm-mcp-listener' }
          changed('notifications/tools/list_changed')
          listeners.each(&:wait)
        end

        expect(threads).to eq(0)
        expect(heard).to eq([:tools] * 20)
      end

      it 'runs callbacks that call the server while the stream stays open' do
        sizes = changes
        mcp.class.after_change { |change| sizes << tools.size if change == :tools }
        mcp.listen

        changed('notifications/tools/list_changed')

        expect([next_change, next_change]).to eq([:tools, 0])
        expect(server.open_streams).to eq(1)
      end

      it 'ignores the comments a server sends to keep the stream alive' do
        mcp.listen

        server.write_event(': keepalive')
        changed('notifications/tools/list_changed')

        expect(next_change).to eq(:tools)
      end

      it 'closes the stream when the MCP closes' do
        mcp.listen

        mcp.close

        expect(eventually { server.open_streams.zero? }).to be(true)
      end

      it 'subscribes again for the same changes when the connection drops' do
        mcp.listen

        server.drop

        renewed = eventually { server.requests_for('subscriptions/listen')[1] }
        expect(renewed.body.dig('params', 'notifications')).to eq('toolsListChanged' => true)
        expect(RubyLLM.logger).to have_received(:warn).once
        changed('notifications/tools/list_changed')
        expect(next_change).to eq(:tools)
      end

      it 'subscribes again for the same changes when the server ends the subscription' do
        mcp.listen

        server.finish

        renewed = eventually { server.requests_for('subscriptions/listen')[1] }
        expect(renewed.body.dig('params', 'notifications')).to eq('toolsListChanged' => true)
      end
    end

    context 'with a 2026-07-28 server that does not know subscriptions/listen' do
      let(:server) do
        modern_server do |_request, reply|
          reply.json(status: 404, error: { code: -32_601, message: 'Method not found' })
        end
      end

      it 'raises' do
        expect { mcp.listen }.to raise_error(RubyLLM::MCP::Error, 'Method not found')
      end
    end

    context 'with a server that predates 2026-07-28' do
      let(:server) { legacy_server(events: true) }

      it 'subscribes to resources, listens on the session stream, and answers pings' do
        mcp.listen(resources: ['file:///notes.md'])

        expect(server.requests_for('resources/subscribe').map { |request| request.body.dig('params', 'uri') })
          .to eq(['file:///notes.md'])
        eventually { server.open_streams == 1 }
        expect(server.requests.find { |request| request.verb == 'GET' }.headers)
          .to include('mcp-session-id' => 'session-1', 'accept' => 'text/event-stream')

        server.push(jsonrpc: '2.0', id: 'ping-1', method: 'ping')
        server.push(jsonrpc: '2.0', method: 'notifications/resources/updated', params: { uri: 'file:///notes.md' })

        expect(next_change).to have_attributes(uri: 'file:///notes.md')
        pong = eventually { server.requests.find { |request| request.body&.fetch('id', nil) == 'ping-1' } }
        expect(pong.body).to include('result' => {})
        expect(pong.headers).to include('mcp-session-id' => 'session-1')
      end
    end

    context 'with a server that predates 2026-07-28 and ends the session' do
      let(:server) do
        sessions = 0
        MCPStreams::Server.new do |request, reply|
          case request.verb == 'GET' ? 'GET' : request.rpc_method
          when 'server/discover' then reply.status(404)
          when 'initialize'
            sessions += 1
            reply.json(headers: { 'Mcp-Session-Id' => "session-#{sessions}" },
                       result: { protocolVersion: '2025-06-18', capabilities: { resources: { subscribe: true } } })
          when 'GET' then request.headers['mcp-session-id'] == 'session-1' ? reply.status(404) : reply.stream
          when 'resources/subscribe', 'ping' then reply.json(result: {})
          else reply.status(202)
          end
        end
      end

      it 'starts a new session and subscribes again' do
        mcp.listen(resources: ['file:///notes.md'])

        eventually { server.open_streams == 1 }

        expect(server.requests_for('resources/subscribe').map { |request| request.headers['mcp-session-id'] })
          .to eq(%w[session-1 session-2])
      end
    end

    context 'with a server that predates 2026-07-28 and asks the client something mid-call' do
      let(:mcp) { RubyLLM.mcp(url: server.url, timeout: 5) }
      let(:server) do
        asks = self.asks
        MCPStreams::Server.new do |request, reply|
          case request.rpc_method
          when 'server/discover' then reply.status(404)
          when 'initialize'
            reply.json(headers: { 'Mcp-Session-Id' => 'session-1' },
                       result: { protocolVersion: '2025-06-18', capabilities: { tools: {} } })
          when 'tools/list' then reply.json(result: { tools: [{ name: 'deploy', inputSchema: { type: 'object' } }] })
          when 'tools/call'
            reply.stream(*asks.map { |id, method| { jsonrpc: '2.0', id:, method:, params: {} } })
          else reply.status(202)
          end
        end
      end

      def asks
        { 'ping-1' => 'ping', 'roots-1' => 'roots/list', 'sample-1' => 'sampling/createMessage',
          'elicit-1' => 'elicitation/create' }
      end

      def answers
        server.requests.select { |request| request.verb == 'POST' && asks.key?(request.body['id']) }
      end

      it 'answers right away, pings with a result and everything else with method not found' do
        call = Thread.new { mcp.call(:deploy) }

        replies = eventually { answers.size == asks.size && answers }
        call_id = server.requests_for('tools/call').first.body['id']
        server.push(jsonrpc: '2.0', id: call_id, result: { content: [{ type: 'text', text: 'Deployed' }] })

        expect(call.value.text).to eq('Deployed')
        expect(replies.to_h { |request| [request.body['id'], request.body['result'] || request.body['error']] })
          .to eq('ping-1' => {}, 'roots-1' => { 'code' => -32_601, 'message' => 'Method not found' },
                 'sample-1' => { 'code' => -32_601, 'message' => 'Method not found' },
                 'elicit-1' => { 'code' => -32_601, 'message' => 'Method not found' })
        expect(replies.map { |request| request.headers['mcp-session-id'] }.uniq).to eq(['session-1'])
      ensure
        call&.kill
      end
    end

    context 'with a server that predates 2026-07-28 and offers no event stream' do
      let(:server) { legacy_server(events: false) }

      it 'stops listening instead of asking again' do
        mcp.listen

        sleep 0.2

        expect(server.requests.count { |request| request.verb == 'GET' }).to eq(1)
      end
    end
  end

  context 'when an event stream answers before its headers are known' do
    let(:stream) { described_class::Stream.new('1') { |_message| nil } }
    let(:answer) { "data: #{{ jsonrpc: '2.0', id: '1', result: {} }.to_json}\n\n" }

    it 'reads on until the response ends, so its session is not lost' do
      expect { stream.feed(answer) }.not_to raise_error

      response = Struct.new(:headers).new({ 'mcp-session-id' => 'abc' })
      expect(stream.read { response }.headers).to eq('mcp-session-id' => 'abc')
    end

    it 'keeps streamed headers when the adapter returns no response object' do
      headers = { 'mcp-session-id' => 'early' }
      env = Struct.new(:response_headers).new(headers)
      stream.feed(': keepalive', 0, env)

      expect(stream.read { nil }.headers).to eq(headers)
    end

    it 'counts a timeout after the answer as the end of the stream' do
      stream.feed(answer)

      expect(stream.read { raise Faraday::TimeoutError }).to be(stream)
    end

    it 'raises a timeout before the answer' do
      expect { stream.read { raise Faraday::TimeoutError } }.to raise_error(Faraday::TimeoutError)
    end

    it 'stops at the answer when the headers came with the chunk' do
      env = Struct.new(:response_headers).new({ 'mcp-session-id' => 'abc' })

      expect { stream.feed(answer, 0, env) }.to raise_error(described_class::Stream::Abandoned)
    end
  end

  describe 'the deadline of a stream' do
    include_context 'with a stubbed clock'

    let(:stream) { described_class::Stream.new('1') { |_message| nil } }
    let(:progress) { { jsonrpc: '2.0', method: 'notifications/progress', params: {} } }
    let(:reply) { { jsonrpc: '2.0', id: '1', result: {} } }

    def attach(timeout)
      stream.attach(Faraday.new.build_request(:post), timeout)
    end

    def feed_at(second, chunk, env = nil)
      clock.now = second
      stream.feed(chunk, nil, env)
    end

    def event(payload) = "data: #{payload.to_json}\n\n"

    def served_as(type)
      Struct.new(:response_headers).new(Faraday::Utils::Headers.new('Content-Type' => type))
    end

    it 'passes while only blank chunks of an event stream arrive' do
      attach(10)
      events = served_as('text/event-stream')

      expect { feed_at(10, "\n", events) }.not_to raise_error
      expect { feed_at(11, " \r\n", events) }.to raise_error(Faraday::TimeoutError, /in time/)
    end

    it 'passes while only a byte order mark and white space of an event stream arrive' do
      attach(10)
      events = served_as('text/event-stream')

      expect { feed_at(10, "\xEF\xBB\xBF".b, events) }.not_to raise_error
      expect { feed_at(11, "\r\n".b, events) }.to raise_error(Faraday::TimeoutError, /in time/)
    end

    it 'waits for blank chunks to show what they are when the headers are unknown' do
      attach(10)

      feed_at(6, "\n")
      expect { feed_at(12, "\n") }.not_to raise_error
      feed_at(15, reply.to_json)

      expect(stream.answer).to include('result' => {})
    end

    it 'never passes on a stream without a timeout' do
      attach(nil)

      expect { feed_at(1_000_000, "\n") }.not_to raise_error
      expect { feed_at(2_000_000, ": ping\n\n") }.not_to raise_error
      expect { feed_at(3_000_000, event(progress)) }.not_to raise_error
    end

    it 'does not apply to a JSON body that is arriving' do
      attach(10)

      feed_at(5, "\n")
      feed_at(15, reply.to_json[0, 10])
      feed_at(30, "\n")
      feed_at(45, reply.to_json[10..])

      expect(stream.answer).to include('result' => {})
    end

    it 'does not apply to a JSON body that starts with white space' do
      attach(10)
      json = served_as('application/json')

      clock.now = 6
      stream.feed("\n", nil, json)
      clock.now = 12
      expect { stream.feed("\n", nil, json) }.not_to raise_error
      feed_at(15, reply.to_json)

      expect(stream.answer).to include('result' => {})
    end

    it 'counts from when a message arrives, not from when it is handled' do
      stream = described_class::Stream.new('1') { |_message| clock.now += 6 }
      stream.attach(Faraday.new.build_request(:post), 10)
      clock.now = 6
      stream.feed(event(progress))

      clock.now = 17
      expect { stream.feed(": ping\n\n") }.to raise_error(Faraday::TimeoutError, /in time/)
    end

    it 'counts messages that arrive together from when they arrive' do
      stream = described_class::Stream.new('1') { |_message| clock.now += 6 }
      stream.attach(Faraday.new.build_request(:post), 10)
      clock.now = 6
      stream.feed(event(progress) * 2)

      clock.now = 17
      expect { stream.feed(": ping\n\n") }.to raise_error(Faraday::TimeoutError, /in time/)
    end

    {
      'a string' => 'keep-alive', 'a number' => 1, 'null' => nil, 'an empty batch' => [],
      'a batch without a message' => ['keep-alive', 1, nil, [{}]]
    }.each do |name, payload|
      it "does not move for #{name}" do
        attach(10)
        feed_at(6, event(payload))

        expect { feed_at(11, ": ping\n\n") }.to raise_error(Faraday::TimeoutError, /in time/)
      end
    end

    it 'moves for a message' do
      attach(10)
      feed_at(6, event(progress))

      expect { feed_at(16, ": ping\n\n") }.not_to raise_error
      expect { feed_at(17, ": ping\n\n") }.to raise_error(Faraday::TimeoutError, /in time/)
    end

    it 'passes before a message that arrives after it' do
      attach(10)
      feed_at(6, ": ping\n\n")

      expect { feed_at(12, event(progress)) }.to raise_error(Faraday::TimeoutError, /in time/)
    end

    it 'moves for a batch that holds a message among other data' do
      attach(10)
      feed_at(6, event(['keep-alive', progress]))

      expect { feed_at(16, ": ping\n\n") }.not_to raise_error
      expect { feed_at(17, ": ping\n\n") }.to raise_error(Faraday::TimeoutError, /in time/)
    end
  end

  context 'when a body starts with a byte order mark' do
    let(:bom) { "\xEF\xBB\xBF".b }
    let(:reply) { { jsonrpc: '2.0', id: '1', result: { ok: true } }.to_json.b }
    let(:stream) { described_class::Stream.new('1') { |_message| nil } }

    it 'reads a JSON answer after it' do
      stream.feed(bom + reply)

      expect(stream.answer).to eq('jsonrpc' => '2.0', 'id' => '1', 'result' => { 'ok' => true })
    end

    it 'waits until it can tell a mark split across chunks from the body' do
      stream.feed(bom.byteslice(0, 2))
      stream.feed(bom.byteslice(2, 1))
      stream.feed(reply)

      expect(stream.answer).to include('result' => { 'ok' => true })
    end

    it 'waits for the body after a mark and white space' do
      stream.feed(bom)
      stream.feed("\r\n".b)
      stream.feed(reply)

      expect(stream.answer).to include('result' => { 'ok' => true })
    end

    it 'reads the answer of a request' do
      stub_request(:post, url).to_return(body: bom + reply, headers: { 'Content-Type' => 'application/json' })
      message = { jsonrpc: '2.0', id: '1', method: 'tools/list' }

      answer = described_class.new(url).request(message, version: RubyLLM::MCP::Client::VERSION)

      expect(answer['result']).to eq('ok' => true)
    end

    it 'drops only one mark from an event stream' do
      stream.feed(bom + bom + "data: #{reply}\n\n".b)

      expect(stream.answer).to be_nil
    end

    it 'counts a body that ends before it can be told apart as interrupted' do
      stream.feed(bom)

      expect(stream).to be_interrupted
    end

    it 'does not count a blank body as interrupted' do
      stream.feed(" \n".b)

      expect(stream).not_to be_interrupted
    end

    it 'reads an event stream after it' do
      stream.feed(bom + "data: #{reply}\n\n".b)

      expect(stream.answer).to include('result' => { 'ok' => true })
    end
  end

  it 'keeps only the answers of a stream, so one that stays open does not grow' do
    stream = described_class::Stream.new('listen-1') { |_message| nil }
    event = "data: #{{ jsonrpc: '2.0', method: 'notifications/tools/list_changed' }.to_json}\n\n"

    100.times { stream.feed(event) }

    expect(stream.replies).to be_empty
  end

  it 'has no session to end with a 2026-07-28 server' do
    stub_method('server/discover', result: discover_result)
    client.server

    client.close

    expect(a_request(:delete, url)).not_to have_been_made
  end

  it 'uses a result the server sends with an error status' do
    stub_method('server/discover', result: discover_result)
    stub_method('tools/list', status: 403, result: { tools: [{ name: 'search' }] })

    expect(client.request('tools/list')).to eq('tools' => [{ 'name' => 'search' }])
  end

  it 'raises UnauthorizedError when the server wants credentials' do
    stub_method('server/discover', status: 401, body: '')

    expect { client.server }.to raise_error(RubyLLM::UnauthorizedError, 'mcp.example.com requires authorization')
  end

  describe 'network failures' do
    it 'raises ConnectionError with the Faraday error as its cause' do
      stub_request(:post, url).to_raise(Errno::ECONNREFUSED)

      expect { client.server }.to raise_error(RubyLLM::ConnectionError) { |error|
        expect([error.cause.class, error.timeout?]).to eq([Faraday::ConnectionFailed, false])
      }
    end

    it 'tells a timeout apart' do
      stub_request(:post, url).to_timeout

      expect { client.server }.to raise_error(RubyLLM::ConnectionError) { |error|
        expect(error.timeout?).to be(true)
      }
    end

    it 'raises ConnectionError when the session stream of an older server cannot connect' do
      http = described_class.new(url)
      stub_request(:get, url).to_raise(Errno::ECONNREFUSED)

      expect { http.listen(nil, version: '2025-06-18') }.to raise_error(RubyLLM::ConnectionError) { |error|
        expect(error.cause).to be_a(Faraday::ConnectionFailed)
      }
    end

    it 'keeps a Faraday error that a notification callback raised' do
      stub_method('server/discover', result: discover_result)
      stub_method('tools/call', headers: { 'Content-Type' => 'text/event-stream' }, body: lambda { |_request|
        progress = { jsonrpc: '2.0', method: 'notifications/progress', params: { progress: 1 } }
        "data: #{progress.to_json}\n\n"
      })
      timeout = Faraday::TimeoutError.new('another service timed out')

      expect { client.request('tools/call', { name: 'slow' }) { raise timeout } }
        .to raise_error(Faraday::TimeoutError) { |error| expect(error).to be(timeout) }
    end

    it 'raises ConnectionError when a subscription cannot connect' do
      http = described_class.new(url)
      stub_request(:post, url).to_raise(Errno::ECONNREFUSED)
      message = { jsonrpc: '2.0', id: 'listen-1', method: 'subscriptions/listen', params: {} }

      expect { http.listen(message, version: RubyLLM::MCP::Client::VERSION) }
        .to raise_error(RubyLLM::ConnectionError)
    end
  end

  it 'resolves callable headers on every request' do
    tokens = %w[first second].each
    headers = ->(_verb) { { 'Authorization' => tokens.next } }
    client = RubyLLM::MCP::Client.new(described_class.new(url, headers:))
    stub_method('server/discover', result: discover_result)
    stub_method('tools/list', result: { tools: [] })

    client.request('tools/list')

    expect(a_request(:post, url).with(headers: { 'Authorization' => 'second' })).to have_been_made
  end
end
