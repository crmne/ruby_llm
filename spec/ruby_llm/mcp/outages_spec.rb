# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::MCP::Outages do
  include_context 'with configured RubyLLM'

  let(:transport) do
    Class.new do
      attr_accessor :failure, :annotations

      def request(message, **)
        case message[:method]
        when 'server/discover' then result(message, { 'supportedVersions' => ['2026-07-28'] })
        when 'tools/list'
          result(message, { 'tools' => [{ 'name' => 'create_issue', 'inputSchema' => {},
                                          'annotations' => annotations }.compact] })
        else failure.is_a?(Exception) ? raise(failure) : reply_error(message, failure)
        end
      end

      def notify(*, **) = nil
      def cancel(*, **) = nil
      def close = nil

      private

      def result(message, value) = { 'jsonrpc' => '2.0', 'id' => message[:id], 'result' => value }
      def reply_error(message, error) = { 'jsonrpc' => '2.0', 'id' => message[:id], 'error' => error }
    end.new
  end

  let(:server_class) do
    server = transport
    Class.new(RubyLLM::MCP) do
      transport server
      self.default_name = 'linear'
    end
  end

  let(:server) { server_class.new }
  let(:chat) do
    done = RubyLLM::Message.new(role: :assistant, content: 'Done', input_tokens: 1, output_tokens: 1)
    call = RubyLLM::ToolCall.new(id: 'call_1', name: 'create_issue', arguments: {})
    replies = [RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { 'call_1' => call }), done]
    RubyLLM.chat(model: model_for(:openai), provider: :openai).with_mcp(server).tap do |built|
      allow(built.provider).to receive(:complete) { replies.shift || done }
    end
  end

  before { allow(RubyLLM.logger).to receive(:warn) }

  def unavailable(status, provider_message: nil)
    RubyLLM::MCP::Error.new(provider_message ? nil : "linear.internal.example answered HTTP #{status}",
                            provider_message:, provider: 'linear.internal.example',
                            response: Faraday::Response.new(status:))
  end

  def dropped
    RubyLLM::ConnectionError.new('Failed to open TCP connection to linear.internal.example:443',
                                 provider: 'linear.internal.example')
  end

  def tool_result(failure)
    transport.failure = failure
    chat.ask('File it')
    chat.messages.find(&:tool_result?).content
  end

  around do |example|
    described_class.clear
    saved = [RubyLLM::Tool, RubyLLM::MCP::Tool].to_h { |klass| [klass, klass.rescue_handlers.dup] }
    redact = RubyLLM.config.redact_error_messages
    example.run
  ensure
    described_class.clear
    saved.each { |klass, handlers| klass.instance_variable_set(:@rescue_handlers, handlers) }
    RubyLLM.config.redact_error_messages = redact
  end

  describe 'with a catch-all handler on every tool' do
    before { RubyLLM::Tool.rescue_from(StandardError) { 'swallowed by the catch-all' } }

    it 'still gives the model the outage tool error and sits the server out' do
      result = tool_result(unavailable(503))

      expect(result).to include('The linear MCP server failed')
      expect(described_class.down?(server)).to be(true)
    end

    it 'lets a handler on the MCP class win' do
      server_class.rescue_from(RubyLLM::MCP::Error) { 'from the server' }

      expect(tool_result(unavailable(503))).to eq('from the server')
      expect(described_class.down?(server)).to be(false)
    end

    it 'lets a handler on MCP::Tool win' do
      RubyLLM::MCP::Tool.rescue_from(RubyLLM::MCP::Error) { 'from the MCP tools' }

      expect(tool_result(unavailable(503))).to eq('from the MCP tools')
    end
  end

  describe 'with redacted error messages' do
    before { RubyLLM.config.redact_error_messages = true }

    it 'gives the model what the server wrote' do
      result = tool_result({ 'code' => -32_000, 'message' => 'Team ENG is archived' })

      expect(result).to include('The linear MCP server failed: Team ENG is archived')
    end

    it 'gives the model the redacted message when the server wrote nothing' do
      result = tool_result({ 'code' => -32_000, 'message' => ' ' })

      expect(result).to include('The linear MCP server failed: The MCP server returned an error (-32000)')
    end

    it 'keeps it out of the exception a direct call raises' do
      transport.failure = { 'code' => -32_000, 'message' => 'Team ENG is archived' }

      expect { server.call(:create_issue) }
        .to raise_error(RubyLLM::MCP::Error) { |error| expect(error.message).not_to include('archived') }
    end

    it 'keeps it out of the warning' do
      tool_result(unavailable(503, provider_message: 'Team ENG is archived'))

      expect(RubyLLM.logger).to have_received(:warn).with(satisfy { |line| !line.include?('archived') })
    end
  end

  describe 'the warning' do
    it "names the server and the error's class, not the host" do
      tool_result(dropped)

      expect(RubyLLM.logger).to have_received(:warn)
        .with('MCP server linear is unreachable, so its tools sit out: RubyLLM::ConnectionError')
    end

    it 'names the status the server answered' do
      tool_result(unavailable(503))

      expect(RubyLLM.logger).to have_received(:warn)
        .with('MCP server linear is unreachable, so its tools sit out: RubyLLM::MCP::Error, HTTP 503')
    end
  end

  describe 'a command that runs in different directories' do
    let(:command) { [RbConfig.ruby, File.expand_path('../../fixtures/mcp/server.rb', __dir__)] }

    def server_in(directory)
      Class.new(RubyLLM::MCP) { directory(directory) }.tap { |klass| klass.command(*command) }.new
    end

    it 'sits out only the directory that is missing' do
      missing = server_in('/no/such/directory')

      expect(described_class.tools(missing)).to eq([])
      expect(described_class.down?(server_in(Pathname('/no/such/directory')))).to be(true)
      expect(described_class.down?(server_in(Dir.pwd))).to be(false)
    end

    it 'sits out a relative directory where it was resolved' do
      resolved = Dir.chdir(Dir.tmpdir) do
        described_class.tools(server_in('no-such-directory'))
        Dir.pwd
      end

      expect(described_class.down?(server_in(File.join(resolved, 'no-such-directory')))).to be(true)
      expect(described_class.down?(server_in('no-such-directory'))).to be(false)
    end

    it 'keeps a path through a missing directory apart from the one it leads back to' do
      described_class.tools(server_in(File.join(Dir.tmpdir, 'no-such-directory', '..')))

      expect(described_class.down?(server_in(Dir.tmpdir))).to be(false)
    end

    it 'sits out only the object whose directory depends on runtime state' do
      missing = server_in(-> { '/no/such/directory' })

      expect(described_class.tools(missing)).to eq([])
      expect(described_class.down?(missing)).to be(true)
      expect(described_class.down?(server_in(-> { '/no/such/directory' }))).to be(false)
    end

    it 'sits out an unset directory only where the command was missing' do
      server = -> { Class.new(RubyLLM::MCP) { command './ruby-llm-no-such-command' }.new }
      Dir.chdir(Dir.tmpdir) { described_class.tools(server.call) }

      expect(Dir.chdir(Dir.tmpdir) { described_class.down?(server.call) }).to be(true)
      expect(described_class.down?(server.call)).to be(false)
    end
  end

  describe 'a command that is looked up in different paths' do
    def server_with(**variables)
      Class.new(RubyLLM::MCP) do
        command 'ruby-llm-no-such-command'
        env(**variables)
      end.new
    end

    it 'sits out only the path the command is missing from' do
      missing = server_with(PATH: '/no/such/path')

      expect(described_class.tools(missing)).to eq([])
      expect(described_class.down?(server_with('PATH' => '/no/such/path', TOKEN: 'x'))).to be(true)
      expect(described_class.down?(server_with(PATH: Dir.pwd))).to be(false)
    end

    it 'tells an empty path from an inherited one' do
      expect(described_class.tools(server_with(PATH: nil))).to eq([])
      expect(described_class.down?(server_with(PATH: ''))).to be(true)
      expect(described_class.down?(server_with(TOKEN: 'x'))).to be(false)
    end

    it 'sits out an inherited path only while it stays the same' do
      stub_const('ENV', ENV.to_h.merge('PATH' => '/no/such/path'))
      described_class.tools(server_with(TOKEN: 'x'))

      expect(described_class.down?(server_with(PATH: '/no/such/path'))).to be(true)
      ENV['PATH'] = Dir.pwd
      expect(described_class.down?(server_with(TOKEN: 'x'))).to be(false)
    end

    it 'sits out only the object whose path depends on runtime state' do
      missing = server_with(PATH: -> { '/no/such/path' })

      expect(described_class.tools(missing)).to eq([])
      expect(described_class.down?(missing)).to be(true)
      expect(described_class.down?(server_with(PATH: -> { '/no/such/path' }))).to be(false)
    end
  end

  describe 'a command with a per-instance environment' do
    { block: -> { mode }, method: :mode }.each do |source, value|
      it "keeps an outage local when a #{source} sets a variable other than PATH" do
        fixture = File.expand_path('../../fixtures/mcp/server.rb', __dir__)
        service = Class.new(RubyLLM::MCP) do
          inputs :mode
          command RbConfig.ruby, '-e', 'exit 1 unless ENV["MODE"] == "ready"; load ARGV.first', fixture
          env MODE: value
        end
        down = service.new(mode: 'offline')
        ready = service.new(mode: 'ready')

        expect(described_class.tools(down)).to eq([])
        expect(described_class.down?(down)).to be(true)
        expect(described_class.tools(ready).map(&:name)).to include('echo')
      ensure
        down&.close
        ready&.close
      end
    end
  end

  describe 'the event' do
    def event_for(failure)
      events = []
      instrumenter = Class.new do
        define_method(:instrument) do |name, payload = {}, &block|
          events << payload if name == 'mcp_unreachable.ruby_llm'
          block&.call(payload)
        end
      end.new
      allow(RubyLLM.config).to receive(:instrumenter).and_return(instrumenter)
      tool_result(failure)
      events.sole
    end

    it "names the server and the error's class, not the host" do
      payload = event_for(dropped)

      expect(payload).to eq(server: 'linear', error: 'RubyLLM::ConnectionError')
      expect(payload.values.join(' ')).not_to include('internal.example')
    end

    it 'carries the status the server answered, without its message' do
      payload = event_for(unavailable(503))

      expect(payload).to eq(server: 'linear', error: 'RubyLLM::MCP::Error', status: 503)
      expect(payload.values.join(' ')).not_to include('internal.example')
    end
  end

  describe 'a call that may have partly run' do
    partly_run = 'The call may have partly run, so check before trying it again.'

    it 'says so for a tool that is not idempotent' do
      expect(tool_result(dropped)).to eq('{"error":"The linear MCP server failed: Failed to open TCP connection ' \
                                         "to linear.internal.example:443. #{partly_run}\"}")
    end

    it 'says so when the server failed it with a 5xx status' do
      expect(tool_result(unavailable(502, provider_message: 'Bad gateway.')))
        .to eq("{\"error\":\"The linear MCP server failed: Bad gateway. #{partly_run}\"}")
    end

    it 'says so for an idempotent tool that is destructive' do
      transport.annotations = { 'idempotentHint' => true, 'destructiveHint' => true }

      expect(tool_result(dropped)).to include(partly_run)
    end

    it 'says so for an idempotent tool that does not say whether it is destructive' do
      transport.annotations = { 'idempotentHint' => true }

      expect(tool_result(dropped)).to include(partly_run)
    end

    it 'says nothing for an idempotent tool that is not destructive' do
      transport.annotations = { 'idempotentHint' => true, 'destructiveHint' => false }

      expect(tool_result(dropped)).not_to include('partly run')
    end

    it 'says nothing for a tool that only reads' do
      transport.annotations = { 'readOnlyHint' => true }

      expect(tool_result(dropped)).not_to include('partly run')
    end

    it 'says nothing when the server limited the rate, since it never ran the call' do
      expect(tool_result(unavailable(429))).not_to include('partly run')
    end

    it 'says nothing when the server answered with a JSON-RPC error' do
      expect(tool_result({ 'code' => -32_603, 'message' => 'Internal error' })).not_to include('partly run')
    end
  end

  describe 'a rate limit' do
    let(:url) { 'https://saas.example.com/mcp' }

    before do
      stub_request(:any, %r{\Ahttps://saas\.example\.com/}).to_return(status: 429, headers: { 'Retry-After' => '3600' })
    end

    def expect_only_first_down(limited, other)
      expect(described_class.tools(limited.call)).to be_empty
      expect(described_class.down?(limited.call)).to be(true)
      expect(described_class.down?(other.call)).to be(false)
    end

    it 'sits the server out only for the bearer token it limited' do
      url = self.url
      tenants = Class.new(RubyLLM::MCP) do
        url url
        inputs :user
        bearer_token { user }
      end

      expect_only_first_down(-> { tenants.new(user: 'one') }, -> { tenants.new(user: 'two') })
    end

    it 'sits the server out only for the headers it limited' do
      expect_only_first_down(*%w[one two].map { |key| -> { RubyLLM.mcp(url:, headers: { 'X-Api-Key' => key }) } })
    end

    it 'sits the server out only for the OAuth owner it limited' do
      expect_only_first_down(*%w[one two].map { |owner| -> { RubyLLM.mcp(url:, oauth: { owner: }) } })
    end

    it 'sits the server out only for a credential header it limited' do
      expect_only_first_down(*%w[one two].map { |key| -> { RubyLLM.mcp(url:, headers: { 'X-Credential' => key }) } })
    end

    it 'keeps one limit for the same credential headers in another order' do
      headers = { 'X-Api-Key' => 'one', 'X-Auth-Token' => 'two' }
      described_class.tools(RubyLLM.mcp(url:, headers:))

      expect(described_class.down?(RubyLLM.mcp(url:, headers: headers.to_a.reverse.to_h))).to be(true)
    end

    it 'keeps one limit while a request header changes' do
      limited = -> { RubyLLM.mcp(url:, headers: { 'X-Api-Key' => 'one', 'X-Request-Id' => SecureRandom.uuid }) }

      expect(described_class.tools(limited.call)).to be_empty
      expect(described_class.down?(limited.call)).to be(true)
    end

    it 'sits the server out only for the credential store it limited' do
      stores = Array.new(2) { RubyLLM::MCP::OAuth::MemoryStore.new }

      expect_only_first_down(*stores.map do |store|
        -> { RubyLLM.context { |config| config.mcp_credential_store = store }.mcp(url:, oauth: { owner: 'ada' }) }
      end)
    end

    it 'stops resolving credentials once the backoff ends' do
      resolved = 0
      url = self.url
      tenants = Class.new(RubyLLM::MCP) do
        url url
        bearer_token { (resolved += 1).to_s }
      end
      described_class.tools(tenants.new)
      later = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3601
      allow(described_class).to receive(:monotonic_now).and_return(later)

      expect { described_class.down?(tenants.new) }.not_to(change { resolved })
    end

    it 'goes on without the tools when the credentials of a rate limit cannot be resolved' do
      allow(described_class).to receive(:limited_key).and_raise('no token')

      expect(described_class.tools(RubyLLM.mcp(url:))).to be_empty
    end

    it 'warns once while a rate limit lasts on tool calls' do
      tool = server.tools.first
      results = Array.new(2) { described_class.failed_call(server, tool, unavailable(429)) }

      expect(results).to all(be_a(described_class::Failure))
      expect(RubyLLM.logger).to have_received(:warn).once
    end

    it 'still sits an unavailable server out for every bearer token' do
      stub_request(:any, %r{\Ahttps://saas\.example\.com/}).to_return(status: 503)

      described_class.tools(RubyLLM.mcp(url:, bearer_token: 'one'))

      expect(described_class.down?(RubyLLM.mcp(url:, bearer_token: 'two'))).to be(true)
    end

    it 'sits an unavailable server out before resolving the credentials' do
      stub_request(:any, %r{\Ahttps://saas\.example\.com/}).to_return(status: 503)
      url = self.url
      failing = Class.new(RubyLLM::MCP) do
        url url
        bearer_token { raise 'no token' }
      end
      described_class.tools(RubyLLM.mcp(url:))

      expect(described_class.down?(failing.new)).to be(true)
    end
  end

  describe 'Retry-After' do
    def unavailable(retry_after, status: 503)
      headers = { 'Retry-After' => retry_after }
      RubyLLM::MCP::Error.new('down', provider: 'example',
                                      response: Faraday::Response.new(status:, response_headers: headers))
    end

    it 'falls back to the usual backoff for a non-finite delay' do
      expect(described_class.send(:backoff, unavailable('1e309'))).to eq(described_class::BACKOFF)
      expect(described_class.send(:backoff, unavailable(Float::INFINITY.to_s))).to eq(described_class::BACKOFF)
    end

    it 'clamps a very large numeric delay' do
      expect(described_class.send(:backoff, unavailable((described_class::MAX_RETRY_AFTER + 60).to_s)))
        .to eq(described_class::MAX_RETRY_AFTER)
    end

    it 'clamps a far-future HTTP date' do
      retry_at = (Time.now + described_class::MAX_RETRY_AFTER + 3600).httpdate

      expect(described_class.send(:backoff, unavailable(retry_at))).to eq(described_class::MAX_RETRY_AFTER)
    end

    it 'keeps a normal delay in seconds' do
      expect(described_class.send(:backoff, unavailable('30'))).to eq(30)
    end

    it 'keeps a normal delay as an HTTP date' do
      retry_at = (Time.now + 30).httpdate

      expect(described_class.send(:backoff, unavailable(retry_at))).to be_within(1).of(30)
    end

    it 'falls back when the header cannot be read' do
      expect(described_class.send(:backoff, unavailable('soon'))).to eq(described_class::BACKOFF)
    end

    it 'tries the server again after a bounded delay' do
      described_class.send(:record, server, unavailable('1e309'))
      later = Process.clock_gettime(Process::CLOCK_MONOTONIC) + described_class::BACKOFF + 1
      allow(described_class).to receive(:monotonic_now).and_return(later)

      expect(described_class.down?(server)).to be(false)
    end

    it 'does not leave a shared HTTP outage stuck after pruning' do
      url = 'https://bounded.example.com/mcp'
      stub_const('RubyLLM::MCP::Outages::BACKOFF', 0.05)
      stub_request(:any, %r{\Ahttps://bounded\.example\.com/}).to_return(status: 503,
                                                                         headers: { 'Retry-After' => '1e309' })
      first = RubyLLM.mcp(url:)
      second = RubyLLM.mcp(url:, bearer_token: 'other')

      expect(described_class.tools(first)).to be_empty
      sleep 0.1
      described_class.send(:prune)

      expect(described_class.down?(second)).to be(false)
    end
  end
end
