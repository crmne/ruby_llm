# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::Copilot::Runtime do
  let(:config) { RubyLLM.context { |c| c.copilot_token = 'private-test-token' }.config }
  let(:runtime) { described_class.new(config) }
  let(:input) { StringIO.new }
  let(:child) { instance_double(Process::Waiter, pid: 123) }
  let(:payload) { { model: 'test', stream: true, instructions: 'Brief', transcript: 'Question é', tools: [tool] } }

  def tool = { name: 'weather', description: 'Forecast', input_schema: { type: 'object' } }

  before do
    allow(SecureRandom).to receive(:uuid).and_return('session')
    allow(Process).to receive(:kill)
  end

  def frame(**fields)
    body = JSON.generate({ jsonrpc: '2.0' }.merge(fields))
    "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
  end

  def event(type, session: 'session', **data)
    frame(method: 'session.event', params: { sessionId: session, event: { type: type, data: data } })
  end

  def respond(*events)
    output = StringIO.new(events.join)
    allow(Open3).to receive(:popen2).and_yield(input, output, child)
    output.size
  end

  def session_frames(*events)
    [frame(method: 'account.authChanged'), frame(id: 1, result: { protocolVersion: 4 }),
     frame(id: 2, result: { sessionId: 'session' }), frame(id: 3, result: {}),
     frame(id: 4, result: { messageId: 'msg' }), *events]
  end

  def session(*events)
    respond(*session_frames(*events))
  end

  def requests
    io = StringIO.new(input.string)
    Array.new(4) { JSON.parse(io.read(io.readline("\r\n\r\n")[/\d+/].to_i)) }
  end

  it 'streams a complete reply through the CLI with the token only in session.create' do
    session(event('assistant.message_delta', deltaContent: 'Hi'), event('assistant.message', content: 'Hi!'),
            event('assistant.message', session: 'other', content: 'private'), event('session.idle'))
    chunks = []
    expect(runtime.call(payload) { |chunk| chunks << chunk }).to eq('text' => 'Hi!')
    expect(chunks).to eq(['Hi'])
    expect(requests.map { |r| r['method'] }).to eq(%w[connect session.create session.options.update session.send])
    expect(requests.map { |r| r['id'] }).to eq([1, 2, 3, 4])
    expect(requests.last['params']).to eq('sessionId' => 'session', 'prompt' => payload[:transcript])
    expect(requests[2]['params']).to include('plugins' => { 'installed' => [] })
    settings = requests[1]['params']
    expect(settings.dig('github', 'token')).to eq(config.copilot_token)
    expect(input.string.scan(config.copilot_token).size).to eq(1)
    expect(settings.dig('tools', 'availableTools')).to eq(['custom:ruby_llm_0'])
    expect(settings.dig('tools', 'excludedTools')).to eq(%w[builtin:* mcp:*])
    expect(settings.dig('tools', 'definitions').first).to include('description' => 'weather Forecast')
    expect(settings.dig('systemMessage', 'content')).to start_with("Brief\n")
    expect(settings).to include(
      'enableConfigDiscovery' => false, 'permissions' => { 'request' => true },
      'events' => { 'streaming' => true, 'includeSubAgentStreamingEvents' => false },
      'skills' => { 'enabled' => false }, 'hooks' => { 'enableRepositoryHooks' => false },
      'git' => { 'enableHostGitOperations' => false }, 'instructions' => { 'onDemandDiscovery' => false },
      'agents' => { 'localDiscoveryOnly' => true }, 'inference' => { 'allowMultipleToolCalls' => false },
      'state' => { 'enableCrossSessionStore' => false, 'infiniteSessions' => { 'enabled' => false },
                   'memory' => { 'enabled' => false }, 'skipEmbeddingRetrieval' => true }
    )
    expect(settings.dig('github', 'telemetryEnabled')).to be(false)
    expect(settings.dig('tools', 'definitions').first).to include('hasHandler' => true, 'skipPermission' => true)
    expect(requests[2]['params']).to include('instructions' => { 'skipCustomInstructions' => true },
                                             'tools' => { 'manageScheduleEnabled' => false })
    expect(Open3).to have_received(:popen2) do |env, *args, **options|
      expect(args).to eq(%w[copilot --headless --stdio --no-auto-login --no-auto-update --log-level none])
      expect(options).to include(unsetenv_others: true, chdir: env.fetch('HOME'), pgroup: true)
      expect(Dir.exist?(env['HOME'])).to be(false)
      expect([env, args, options].inspect).not_to include(config.copilot_token)
    end
    expect(Process).to have_received(:kill).with('KILL', -123)
  end

  it 'ignores unrelated notifications and informational events while waiting for the answer' do
    session(frame(method: 'account.authChanged'), event('assistant.turn_start'),
            event('assistant.message_delta', deltaContent: 'Ready'),
            event('assistant.message', content: 'Ready'), event('session.idle'))
    expect(runtime.call(payload)).to eq('text' => 'Ready')
  end

  it 'rejects a header too long to read within the frame limit' do
    respond("Content-Length: #{'0' * 128}1\r\n\r\n{")
    expect { runtime.call(payload) }.to raise_error(RubyLLM::Error, /frame size/)
  end

  it 'rejects truncated bodies even when the remaining bytes form complete JSON' do
    body = JSON.generate(jsonrpc: '2.0', id: 1, result: { protocolVersion: 4 })
    ['', body].each do |partial|
      respond("Content-Length: #{body.bytesize + 1}\r\n\r\n#{partial}")
      expect { runtime.call(payload) }.to raise_error(RubyLLM::Error, 'Invalid Copilot frame')
    end
  end

  it 'returns only a registered tool to the approval loop' do
    session(event('external_tool.requested', toolName: 'ruby_llm_0', arguments: { city: 'Paris' }))
    expect(runtime.call(payload)).to eq('call' => 'weather', 'arguments' => { 'city' => 'Paris' })
  end

  it 'accepts a tool request with no arguments' do
    session(event('external_tool.requested', toolName: 'ruby_llm_0'))
    expect(runtime.call(payload)).to eq('call' => 'weather', 'arguments' => {})
  end

  %w[external_tool.requested permission.requested user_input.requested session.error].each do |type|
    it "refuses unexpected #{type}" do
      session(event(type, toolName: 'shell'))
      expect { runtime.call(payload) }.to raise_error(RubyLLM::Error, /Unexpected Copilot tool|could not complete/)
    end
  end

  it 'redacts malformed output even if the CLI has already exited' do
    allow(Process).to receive(:kill).and_raise(Errno::ESRCH)
    respond("Content-Length: 7\r\n\r\nprivate")
    expect { runtime.call(payload) }.to raise_error(RubyLLM::Error, 'Invalid Copilot frame')
  end

  context 'when macOS answers EPERM for a CLI that is not reaped yet' do
    before { allow(Process).to receive(:kill).and_raise(Errno::EPERM) }

    it 'keeps the answer' do
      session(event('assistant.message', content: 'Hi!'), event('session.idle'))
      expect(runtime.call(payload)).to eq('text' => 'Hi!')
    end

    it 'still reports a disconnect' do
      session
      expect { runtime.call(payload) }.to raise_error(RubyLLM::ConnectionError, /disconnected/)
    end
  end

  [Errno::ENOENT, EOFError, Errno::EPIPE].each do |error|
    it "preserves #{error} raised by the stream callback" do
      session(event('assistant.message_delta', deltaContent: 'Hi'), event('session.idle'))
      failure = error.new('stream failed')
      expect { runtime.call(payload) { raise failure } }.to raise_error(equal(failure))
      expect(Process).to have_received(:kill).with('KILL', -123)
    end
  end

  it 'fails a step that ended without an answer' do
    session(event('assistant.message', content: 'partial'))
    expect { runtime.call(payload) }.to raise_error(RubyLLM::ConnectionError, /disconnected/)
  end

  context 'when the request deadline passes' do
    def pipe = @pipe ||= IO.pipe

    before do
      config.request_timeout = 0.05
      allow(Open3).to receive(:popen2).and_yield(input, pipe.first, child)
      allow(Process).to receive(:kill) { pipe.last.close unless pipe.last.closed? }
    end

    it 'terminates the CLI process group' do
      expect { runtime.call(payload) }.to raise_error(RubyLLM::ConnectionError, /timed out/) do |error|
        expect(error).to be_timeout
      end
      expect(Process).to have_received(:kill).with('KILL', -123).at_least(:once)
    end

    [5, 0, nil].each do |timeout|
      it "leaves the CLI running until the deadline with request_timeout #{timeout.inspect}" do
        config.request_timeout = timeout
        allow(Process).to receive(:kill)
        writer = Thread.new do
          sleep 0.05
          pipe.last.write(*session_frames(event('assistant.message', content: 'OK'), event('session.idle')))
        end
        expect(runtime.call(payload)).to eq('text' => 'OK')
        writer.join
        expect(Process).to have_received(:kill).once
      end
    end

    it 'drops output read once the deadline is reached' do
      allow(runtime).to receive(:now).and_return(0.0, 0.05)
      session(event('assistant.message_delta', deltaContent: 'Late'), event('session.idle'))
      chunks = []
      expect { runtime.call(payload) { |chunk| chunks << chunk } }.to raise_error(RubyLLM::ConnectionError, /timed out/)
      expect(chunks).to be_empty
    end

    it 'preserves a callback failure even after the deadline' do
      allow(runtime).to receive(:now).and_return(0.0, 0.01, 0.05)
      session(event('assistant.message_delta', deltaContent: 'Hi'), event('session.idle'))
      failure = RubyLLM::Error.new('stream failed')
      expect { runtime.call(payload) { raise failure } }.to raise_error(equal(failure))
      expect(Process).to have_received(:kill).with('KILL', -123)
    end

    it 'reports a CLI that stops at the deadline as a timeout' do
      allow(runtime).to receive(:now).and_return(0.0, 0.05)
      session
      expect { runtime.call(payload) }.to raise_error(RubyLLM::ConnectionError, /timed out/)
    end

    it 'lets a running stream callback finish, then drops what the CLI buffered' do
      pipe.last.write(frame(id: 1, result: { protocolVersion: 4 }), frame(id: 2, result: { sessionId: 'session' }),
                      frame(id: 3, result: {}), event('assistant.message_delta', deltaContent: 'Hi'),
                      event('assistant.message_delta', deltaContent: ' there'),
                      event('assistant.message', content: 'Hi there'), event('session.idle'))
      chunks = []
      expect do
        runtime.call(payload) do |chunk|
          sleep 0.2
          chunks << chunk
        end
      end.to raise_error(RubyLLM::ConnectionError, /timed out/)
      expect(chunks).to eq(['Hi'])
    end
  end

  it 'accepts a complete response exactly at the byte limit' do
    response_size = session(event('assistant.message', content: 'OK'), event('session.idle'))
    stub_const('RubyLLM::Protocols::Copilot::Exchange::MAX_BYTES', response_size)
    expect(runtime.call(payload)).to eq('text' => 'OK')
  end

  it 'counts headers and bodies across the whole stream' do
    response_size = session(event('assistant.message', content: 'OK'), event('session.idle'))
    stub_const('RubyLLM::Protocols::Copilot::Exchange::MAX_BYTES', response_size - 1)
    expect { runtime.call(payload) }.to raise_error(RubyLLM::Error, /4 MiB response limit/)
  end

  it 'rejects an oversized frame before reading its body' do
    respond("Content-Length: 4194305\r\n\r\n")
    expect { runtime.call(payload) }.to raise_error(RubyLLM::Error, /4 MiB response limit/)
  end

  it 'rejects invalid frame sizes' do
    ["Content-Length: 0\r\n\r\n", "invalid\r\n\r\n"].each do |header|
      respond(header)
      expect { described_class.new(config).call(payload) }.to raise_error(RubyLLM::Error, /frame size/)
    end
  end

  it 'requires a compatible runtime and matching session' do
    respond(frame(id: 1, result: { protocolVersion: 3 }))
    expect { runtime.call(payload) }.to raise_error(RubyLLM::ConfigurationError, /version 4/)
    respond(frame(id: 1, result: { protocolVersion: 4 }), frame(id: 2, result: { sessionId: 'wrong' }))
    expect { runtime.call(payload) }.to raise_error(RubyLLM::Error, /Unexpected Copilot session/)
  end

  it 'rejects malformed or mismatched RPC replies' do
    [frame(id: 2, result: {}), frame(id: 1, result: [], error: {}), frame(id: 1, result: {}, error: {}),
     frame(id: 1, result: []), frame(jsonrpc: '1.0', id: 1, result: {})].each do |reply|
      respond(reply)
      expect { runtime.call(payload) }.to raise_error(RubyLLM::Error, /rejected|Invalid Copilot frame/)
    end
  end

  it 'reports a missing CLI' do
    allow(Open3).to receive(:popen2).and_raise(Errno::ENOENT)
    expect { runtime.call(payload) }.to raise_error(RubyLLM::ConfigurationError, /standalone/)
  end
end
