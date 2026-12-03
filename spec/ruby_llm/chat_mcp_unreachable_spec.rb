# frozen_string_literal: true

require 'spec_helper'
require 'socket'
require_relative '../support/mcp_stream_server'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  around do |example|
    WebMock.disable!
    RubyLLM::MCP::Outages.clear
    example.run
  ensure
    WebMock.enable!
    RubyLLM::MCP::Outages.clear
  end

  let(:requests) { [] }
  let(:chat) do
    ok = RubyLLM::Message.new(role: :assistant, content: 'Done', input_tokens: 1, output_tokens: 1)
    seen = requests
    described_class.new(model: model_for(:anthropic)).tap do |built|
      allow(built.provider).to receive(:complete) do |messages, tools:, **|
        seen << { messages: messages.to_a, tools: tools.keys }
        ok
      end
    end
  end
  let(:opened) { [] }

  # A port that refuses connections for the whole example: the socket keeps
  # it bound without listening, so no server started later, in this process
  # or another, can be given it.
  def closed_port
    socket = Socket.new(:INET, :STREAM)
    opened << socket
    socket.bind(Addrinfo.tcp('127.0.0.1', 0))
    socket.local_address.ip_port
  end

  def answering(status, headers = {}, body = '{}')
    server = TCPServer.new('127.0.0.1', 0)
    opened << server
    opened << Thread.new do
      loop do
        socket = server.accept
        head = +''
        while (line = socket.gets)
          head << line
          break if head.end_with?("\r\n\r\n")
        end
        next socket.close unless head.end_with?("\r\n\r\n")

        socket.read(head[/content-length: (\d+)/i, 1].to_i)
        fields = headers.merge('Content-Type' => 'application/json', 'Content-Length' => body.bytesize,
                               'Connection' => 'close').map { |name, value| "#{name}: #{value}\r\n" }.join
        socket.write("HTTP/1.1 #{status}\r\n#{fields}\r\n#{body}")
        socket.close
      end
    end
    "http://127.0.0.1:#{server.addr[1]}/mcp"
  end

  after do
    opened.reverse_each { |resource| resource.is_a?(Thread) ? resource.kill.join : resource.close }
  end

  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  shared_examples 'a server the chat goes on without' do
    it 'answers without its tools and tells the model' do
      chat.with_mcp(RubyLLM.mcp(url:, name: 'linear'))

      expect(chat.ask('Hi').content).to eq('Done')

      expect(requests.first[:tools]).to be_empty
      note = requests.first[:messages].find { |message| message.role == :system }
      expect(note.content).to include("can't be reached").and include('linear')
    end

    it 'leaves the note out of the transcript' do
      chat.with_mcp(RubyLLM.mcp(url:, name: 'linear')).ask('Hi')

      expect(chat.messages.map(&:role)).to eq(%i[user assistant])
    end

    it 'logs a warning and emits one event' do
      events = []
      instrumenter = Class.new do
        define_method(:instrument) do |name, payload = {}, &block|
          events << [name, payload] if name == 'mcp_unreachable.ruby_llm'
          block&.call(payload)
        end
      end.new
      allow(RubyLLM.config).to receive(:instrumenter).and_return(instrumenter)
      allow(RubyLLM.logger).to receive(:warn).and_call_original

      2.times { chat.with_mcp(RubyLLM.mcp(url:, name: 'linear')).ask('Hi') }

      expect(RubyLLM.logger).to have_received(:warn).with(/linear is unreachable/).once
      expect(events.map { |_, payload| payload[:server] }).to eq(['linear'])
    end

    it 'does not try again on the next turn, even from new objects' do
      stub_const('RubyLLM::MCP::Client::DISCOVERY_TIMEOUT', 0.3)
      chat.with_mcp(RubyLLM.mcp(url:, name: 'linear')).ask('Hi')

      fresh = described_class.new(model: model_for(:anthropic))
      allow(fresh.provider).to receive(:complete)
        .and_return(RubyLLM::Message.new(role: :assistant, content: 'Done', input_tokens: 1, output_tokens: 1))
      fresh.with_mcp(RubyLLM.mcp(url:, name: 'linear'))

      expect(elapsed { fresh.ask('Again') }).to be < 0.2
    end
  end

  context 'when the connection is refused' do
    let(:url) { "http://127.0.0.1:#{closed_port}/mcp" }

    it_behaves_like 'a server the chat goes on without'
  end

  context 'when the server never answers' do
    let(:silent) { TCPServer.new('127.0.0.1', 0) }
    let(:url) { "http://127.0.0.1:#{silent.addr[1]}/mcp" }

    around do |example|
      accepted = []
      acceptor = Thread.new { loop { accepted << silent.accept } }
      example.run
    ensure
      acceptor.kill.join
      silent.close
      accepted.each(&:close)
    end

    before { stub_const('RubyLLM::MCP::Client::DISCOVERY_TIMEOUT', 0.3) }

    it_behaves_like 'a server the chat goes on without'
  end

  context 'when the server answers that it is unavailable' do
    let(:url) { answering('503 Service Unavailable') }

    it_behaves_like 'a server the chat goes on without'
  end

  context 'when the server answers with an internal error' do
    let(:url) do
      answering('500 Internal Server Error', {}, '{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"boom"}}')
    end

    it_behaves_like 'a server the chat goes on without'
  end

  context 'when the server limits the rate of requests' do
    let(:url) { answering('429 Too Many Requests') }

    it_behaves_like 'a server the chat goes on without'
  end

  context "when the server's process exits" do
    it 'answers without its tools and tells the model' do
      chat.with_mcp(RubyLLM.mcp(command: [RbConfig.ruby, '-e', 'exit 1'], name: 'files'))

      expect(chat.ask('Hi').content).to eq('Done')

      expect(requests.first[:tools]).to be_empty
      note = requests.first[:messages].find { |message| message.role == :system }
      expect(note.content).to include("can't be reached").and include('files')
    end

    it 'still raises from a direct call to the server' do
      server = RubyLLM.mcp(command: [RbConfig.ruby, '-e', 'exit 1'], name: 'files')

      expect { server.tools }.to raise_error(RubyLLM::MCP::Error, /exited/)
    end
  end

  it 'says the server is down when the tool choice names one of its tools' do
    chat.with_mcp(RubyLLM.mcp(url: answering('503 Service Unavailable'), name: 'linear'))
        .with_tool_options(choice: :search_issues)

    expect { chat.ask('Find the bug') }.to raise_error(
      RubyLLM::InvalidToolChoiceError, /search_issues.*can't be reached right now: linear\z/
    )
    expect(requests).to be_empty
  end

  it 'refuses a required tool call when the servers that are down leave no tools' do
    chat.with_mcp(RubyLLM.mcp(url: answering('503 Service Unavailable'), name: 'linear'))
        .with_tool_options(choice: :required)

    expect { chat.ask('Find the bug') }.to raise_error(
      RubyLLM::InvalidToolChoiceError, /required needs a tool.*can't be reached right now: linear\z/
    )
    expect { chat.render }.to raise_error(RubyLLM::InvalidToolChoiceError, /required/)
    expect(requests).to be_empty
  end

  it 'leaves a required tool call to the provider in a chat without MCP servers' do
    expect(chat.with_tool_options(choice: :required).ask('Hi').content).to eq('Done')
  end

  it 'renders the request with the note about servers that are down' do
    chat.with_mcp(RubyLLM.mcp(url: answering('503 Service Unavailable'), name: 'linear'))
        .add_message(role: :user, content: 'Hi')

    expect(JSON.generate(chat.render)).to include("can't be reached right now").and include('linear')
  end

  it 'refuses to render a tool choice of a server that is down' do
    chat.with_mcp(RubyLLM.mcp(url: answering('503 Service Unavailable'), name: 'linear'))
        .with_tool_options(choice: :search_issues).add_message(role: :user, content: 'Hi')

    expect { chat.render }.to raise_error(RubyLLM::InvalidToolChoiceError, /linear/)
  end

  it 'keeps a test server answering after a request it cut off' do
    uri = URI(answering('503 Service Unavailable'))
    TCPSocket.open(uri.host, uri.port) { |socket| socket.write("POST /mcp HTTP/1.1\r\n") }

    expect(Net::HTTP.post(uri, '{}').code).to eq('503')
  end

  describe 'Retry-After' do
    before { stub_const('RubyLLM::MCP::Outages::BACKOFF', 0.05) }

    def down_after_backoff?(url)
      server = RubyLLM.mcp(url:, name: 'linear')
      RubyLLM::MCP::Outages.tools(server)
      sleep 0.1
      RubyLLM::MCP::Outages.down?(server)
    end

    it 'waits as long as a server that limits the rate asks, in seconds' do
      expect(down_after_backoff?(answering('429 Too Many Requests', 'Retry-After' => '30'))).to be(true)
    end

    it 'waits until the date an unavailable server asks for' do
      retry_at = (Time.now + 30).httpdate

      expect(down_after_backoff?(answering('503 Service Unavailable', 'Retry-After' => retry_at))).to be(true)
    end

    it 'waits the usual backoff without one, or with one it cannot read' do
      expect(down_after_backoff?(answering('503 Service Unavailable'))).to be(false)
      RubyLLM::MCP::Outages.clear
      expect(down_after_backoff?(answering('503 Service Unavailable', 'Retry-After' => 'soon'))).to be(false)
      RubyLLM::MCP::Outages.clear
      passed = (Time.now - 30).httpdate
      expect(down_after_backoff?(answering('503 Service Unavailable', 'Retry-After' => passed))).to be(false)
    end
  end

  it 'answers through the model while one server refuses the connection and another is unavailable' do
    reply = { id: 'resp_1', object: 'response', status: 'completed', model: model_for(:openai),
              output: [{ type: 'message', id: 'msg_1', status: 'completed', role: 'assistant',
                         content: [{ type: 'output_text', text: 'Hello', annotations: [] }] }],
              usage: { input_tokens: 5, output_tokens: 1, total_tokens: 6 } }
    model = answering('200 OK', {}, JSON.generate(reply)).sub(%r{/mcp\z}, '/v1')
    context = RubyLLM.context { |config| config.openai_api_base = model }
    refused = RubyLLM.mcp(url: "http://127.0.0.1:#{closed_port}/mcp", name: 'refused')
    down = RubyLLM.mcp(url: answering('503 Service Unavailable'), name: 'down')

    reply = context.chat(model: model_for(:openai), provider: :openai).with_mcp(refused, down).ask('Hi')

    expect(reply.content).to eq('Hello')
    expect(RubyLLM::MCP::Outages.down?(refused) && RubyLLM::MCP::Outages.down?(down)).to be(true)
  end

  it 'tries again after the backoff and offers the tools once the server is back' do
    fixture = File.expand_path('../fixtures/mcp/server.rb', __dir__)
    server = RubyLLM.mcp(command: [RbConfig.ruby, fixture], name: 'files')
    chat.with_mcp(server)
    allow(server).to receive(:tools).and_raise(RubyLLM::ConnectionError, 'down')
    stub_const('RubyLLM::MCP::Outages::BACKOFF', 0.05)
    chat.ask('Hi')
    sleep 0.1
    allow(server).to receive(:tools).and_call_original

    chat.ask('Again')

    expect(requests.last[:tools]).to include(:echo)
    expect(requests.last[:messages].map(&:role)).not_to include(:system)
  ensure
    server.close
  end

  it 'keeps the tools a chat already listed when another chat finds the server down' do
    fixture = File.expand_path('../fixtures/mcp/server.rb', __dir__)
    server = RubyLLM.mcp(command: [RbConfig.ruby, fixture], name: 'files')
    chat.with_mcp(server).ask('Hi')
    failing = RubyLLM.mcp(command: [RbConfig.ruby, fixture], name: 'files')
    allow(failing).to receive(:tools).and_raise(RubyLLM::ConnectionError, 'down')
    expect(RubyLLM::MCP::Outages.tools(failing)).to eq([])

    chat.ask('Again')

    expect(requests.last[:tools]).to include(:echo)
  ensure
    server.close
  end

  it 'keeps servers apart when their settings depend on runtime state' do
    address = "http://127.0.0.1:#{closed_port}/mcp"
    down = RubyLLM.mcp(url: -> { address }, name: 'linear')
    other = down.class.new
    RubyLLM::MCP::Outages.tools(down)

    expect(RubyLLM::MCP::Outages.down?(down)).to be(true)
    expect(RubyLLM::MCP::Outages.down?(other)).to be(false)
  end

  context 'when one context cannot connect but others can' do
    let(:server) do
      MCPStreams::Server.new do |request, reply|
        case request.rpc_method
        when 'server/discover'
          reply.json(result: { resultType: 'complete', supportedVersions: ['2026-07-28'], capabilities: { tools: {} } })
        else
          sleep 0.3
          reply.json(result: { resultType: 'complete', tools: [{ name: 'echo', inputSchema: { type: 'object' } }] })
        end
      end
    end
    let(:linear) { RubyLLM.mcp(url: server.url, name: 'linear').class }

    def dead_proxy = "http://127.0.0.1:#{closed_port}"

    def refusing_adapter
      Class.new(Faraday::Adapter) { def call(_env) = raise(Faraday::ConnectionFailed, 'refused') }
    end

    after { server.close }

    def through(&)
      linear.new(context: RubyLLM.context(&))
    end

    def offered_after(failing)
      expect(RubyLLM::MCP::Outages.tools(failing)).to eq([])
      chat.with_mcp(linear.new).ask('Hi')
      requests.last[:tools]
    end

    it 'still offers the tools when that context goes through a proxy that is down' do
      expect(offered_after(through { |config| config.http_proxy = dead_proxy })).to eq([:echo])
    end

    it 'still offers the tools when that context uses an adapter that refuses the address' do
      expect(offered_after(through { |config| config.faraday_adapter = refusing_adapter })).to eq([:echo])
    end

    it 'still offers the tools when that context gives up sooner' do
      expect(offered_after(through { |config| config.request_timeout = 0.1 })).to eq([:echo])
    end

    it 'keeps other objects with the same connection settings waiting out the backoff' do
      proxy = dead_proxy
      RubyLLM::MCP::Outages.tools(through { |config| config.http_proxy = proxy })

      expect(RubyLLM::MCP::Outages.down?(through { |config| config.http_proxy = proxy })).to be(true)
    end
  end

  it 'keeps contexts with other TLS settings apart' do
    linear = RubyLLM.mcp(url: "https://127.0.0.1:#{closed_port}/mcp", name: 'linear').class
    RubyLLM::MCP::Outages.tools(linear.new(context: RubyLLM.context { |config| config.ssl = { verify: false } }))

    expect(RubyLLM::MCP::Outages.down?(linear.new)).to be(false)
  end

  it 'keeps the backoff for other contexts when the TLS settings change in place afterwards' do
    linear = RubyLLM.mcp(url: "https://127.0.0.1:#{closed_port}/mcp", name: 'linear').class
    ssl = { verify: true }
    RubyLLM::MCP::Outages.tools(linear.new(context: RubyLLM.context { |config| config.ssl = ssl }))
    ssl[:verify] = false

    expect(RubyLLM::MCP::Outages.down?(linear.new(context: RubyLLM.context { |config| config.ssl = { verify: true } })))
      .to be(true)
  end

  it 'reports an outage once when chats find it at the same time' do
    server = RubyLLM.mcp(url: "http://127.0.0.1:#{closed_port}/mcp", name: 'linear')
    allow(RubyLLM.logger).to receive(:warn).and_call_original
    allow(RubyLLM::MCP::Outages).to receive(:down?).and_return(false)

    2.times { RubyLLM::MCP::Outages.tools(server) }

    expect(RubyLLM.logger).to have_received(:warn).with(/unreachable/).once
  end

  it 'still raises from a direct call to the server' do
    server = RubyLLM.mcp(url: "http://127.0.0.1:#{closed_port}/mcp", name: 'linear')

    expect { server.tools }.to raise_error(RubyLLM::ConnectionError)
  end

  it 'still raises when the server answers that the credentials are missing' do
    chat.with_mcp(RubyLLM.mcp(url: answering('401 Unauthorized'), name: 'linear'))

    expect { chat.ask('Hi') }.to raise_error(RubyLLM::UnauthorizedError)
  end

  it 'still raises when the server does not know the endpoint' do
    chat.with_mcp(RubyLLM.mcp(url: answering('404 Not Found'), name: 'linear'))

    expect { chat.ask('Hi') }.to raise_error(RubyLLM::MCP::Error, /HTTP 404/)
  end

  describe 'a tool call the server fails' do
    let(:server) do
      RubyLLM.mcp(command: [RbConfig.ruby, File.expand_path('../fixtures/mcp/server.rb', __dir__)], name: 'files')
    end
    let(:chat) do
      done = RubyLLM::Message.new(role: :assistant, content: 'Done', input_tokens: 1, output_tokens: 1)
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'echo', arguments: { 'text' => 'hi' })
      replies = [RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { 'call_1' => call }), done]
      seen = requests
      described_class.new(model: model_for(:anthropic)).with_mcp(server).tap do |built|
        allow(built.provider).to receive(:complete) do |messages, tools:, **|
          seen << { messages: messages.to_a, tools: tools.keys }
          replies.shift || done
        end
      end
    end

    after { server.close }

    def failing_with(error)
      allow(server).to receive(:call_tool).and_raise(error)
      chat.ask('Echo hi')
    end

    def tool_result
      chat.messages.find { |message| message.role == :tool }.content
    end

    def unavailable(status)
      RubyLLM::MCP::Error.new("HTTP #{status}", response: Faraday::Response.new(status:))
    end

    shared_examples 'a failed call the turn goes on after' do |sits_out:|
      it 'gives the model a tool error and finishes the turn' do
        expect(failing_with(error).content).to eq('Done')

        expect(tool_result).to include('files').and include('failed')
      end

      it(sits_out ? 'sits the server out of the next request' : 'keeps offering its tools') do
        failing_with(error)

        expect(requests.last[:tools].include?(:echo)).to be(!sits_out)
        expect(RubyLLM::MCP::Outages.down?(server)).to be(sits_out)
      end
    end

    context 'when it answers that it is unavailable' do
      let(:error) { unavailable(503) }

      it_behaves_like 'a failed call the turn goes on after', sits_out: true
    end

    context 'when it limits the rate of requests' do
      let(:error) { unavailable(429) }

      it_behaves_like 'a failed call the turn goes on after', sits_out: true
    end

    context 'when the connection drops or times out' do
      let(:error) { RubyLLM::ConnectionError.new('Net::ReadTimeout') }

      it_behaves_like 'a failed call the turn goes on after', sits_out: true
    end

    context "when the server's process exits" do
      let(:error) { RubyLLM::MCP::Stdio::Unavailable.new('server.rb exited') }

      it_behaves_like 'a failed call the turn goes on after', sits_out: true
    end

    context 'when it answers with a JSON-RPC error' do
      let(:error) { RubyLLM::MCP::Error.new('Internal error', code: -32_603) }

      it_behaves_like 'a failed call the turn goes on after', sits_out: false
    end

    it 'still raises when the server refuses the credentials' do
      expect { failing_with(RubyLLM::UnauthorizedError.new('no')) }.to raise_error(RubyLLM::UnauthorizedError)
    end

    it 'still raises when the server does not know the endpoint' do
      expect { failing_with(unavailable(404)) }.to raise_error(RubyLLM::MCP::Error, 'HTTP 404')
    end

    it 'lets a handler the server declares answer instead' do
      server.class.rescue_from(RubyLLM::MCP::Error) { |failure| { error: "Handled #{failure.message}" } }

      failing_with(unavailable(503))

      expect(tool_result).to include('Handled HTTP 503')
      expect(RubyLLM::MCP::Outages.down?(server)).to be(false)
    end

    it 'gives the model a tool error when a call resumed with answers fails' do
      allow(server).to receive(:call_tool).and_raise(unavailable(503))
      tool = server.tools.find { |listed| listed.name == 'echo' }

      expect(tool.resume_call({ 'requests' => [] }, { text: 'hi' })).to include(error: /files MCP server failed/)
    end

    it 'still raises when checking on a task fails' do
      allow(server).to receive(:call_tool).and_raise(unavailable(503))
      tool = server.tools.find { |listed| listed.name == 'echo' }

      expect { tool.resume_call({ 'task' => { 'taskId' => 't1' } }, {}) }.to raise_error(RubyLLM::MCP::Error)
    end

    it 'skips the call while the server sits out, for its tools registered with with_tools' do
      tool = server.tools.find { |listed| listed.name == 'echo' }
      allow(server).to receive(:call_tool).and_raise(unavailable(503))
      tool.call(text: 'hi')

      expect(tool.call(text: 'again')).to include(error: /files/)
      expect(server).to have_received(:call_tool).once
    end

    it 'raises what its own fixed arguments raise, without sitting the server out' do
      server.class.tool :echo, fixed_arguments: { text: -> { raise RubyLLM::ConnectionError, 'database down' } }
      tool = server.tools.find { |listed| listed.name == 'echo' }

      expect { tool.call }.to raise_error(RubyLLM::ConnectionError, 'database down')
      expect(server.tools_listed?).to be(true)
    end

    it 'raises what its wrap method raises, without sitting the server out' do
      server.class.tool :echo, wrap: ->(_result, **) { raise RubyLLM::ConnectionError, 'cache down' }
      tool = server.tools.find { |listed| listed.name == 'echo' }

      expect { tool.call(text: 'hi') }.to raise_error(RubyLLM::ConnectionError, 'cache down')
      expect(server.tools_listed?).to be(true)
    end

    it 'still raises from a direct call to the server' do
      server.tools
      allow(server).to receive(:call_tool).and_raise(unavailable(503))

      expect { server.call(:echo, text: 'hi') }.to raise_error(RubyLLM::MCP::Error, 'HTTP 503')
    end
  end

  it 'still raises when the server refuses the credentials' do
    server = RubyLLM.mcp(transport: Class.new do
      def request(*, **) = raise(RubyLLM::UnauthorizedError, 'no')
      def notify(*, **) = nil
      def cancel(*, **) = nil
      def close = nil
    end.new, name: 'linear')
    chat.with_mcp(server)

    expect { chat.ask('Hi') }.to raise_error(RubyLLM::UnauthorizedError)
  end
end
