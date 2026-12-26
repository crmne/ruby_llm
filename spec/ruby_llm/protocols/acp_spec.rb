# frozen_string_literal: true

require 'spec_helper'
require 'etc'

RSpec.describe RubyLLM::Protocols::ACP do
  let(:command) { [RbConfig.ruby, File.expand_path('../../fixtures/acp/agent.rb', __dir__)] }
  let(:context) do
    RubyLLM.context do |config|
      config.antigravity_home = Etc.getpwuid.dir
      config.request_timeout = 4
    end
  end
  let(:chat) { context.chat(provider: :antigravity, model: model_for(:gemini)) }

  {
    codex: %w[codex-acp], claude_code: %w[claude-agent-acp], antigravity: %w[agy acp],
    copilot: %w[copilot --acp --stdio]
  }.each do |agent, argv|
    it "streams through #{agent} with a model selected by its agent" do
      model_id = model_for({ antigravity: :gemini, claude_code: :anthropic }.fetch(agent, :openai))
      ctx = RubyLLM.context { |config| config.public_send("#{agent}_home=", Etc.getpwuid.dir) }
      conversation = ctx.chat(provider: agent, model: model_id)
      expect(conversation.provider.list_models).to eq([])
      expect(conversation.provider.acp_command).to eq(argv)
      allow(conversation.provider).to receive(:acp_command).and_return(command)
      chunks = []
      result = conversation.ask('Hello') { |chunk| chunks << chunk.content }
      expect(chunks).to eq([model_id, ' 1 Hello'])
      expect(result.content).to eq(chunks.join)
      expect(result.finish_reason).to eq(:stop)
      expect(conversation.ask('Again').content).to eq("#{model_id} 3 Again")
    end
  end

  it 'does not let a home directory pretend to be a different OS user' do
    ctx = RubyLLM.context { |config| config.codex_home = Dir.tmpdir }
    expect { ctx.chat(provider: :codex, model: 'default').ask('Hello') }
      .to raise_error(RubyLLM::ConfigurationError, /profile owner/)
  end

  it 'starts the agent with only PATH, HOME and TMPDIR from the environment' do
    allow(chat.provider).to receive(:acp_command).and_return(command)
    allow(Open3).to receive(:popen2).and_call_original
    chat.ask('Hello')
    expect(Open3).to have_received(:popen2) do |env, *, **options|
      expect(env.keys).to contain_exactly('PATH', 'HOME', 'TMPDIR')
      expect(options).to include(unsetenv_others: true, pgroup: true)
    end
  end

  it 'rejects an ambiguous Copilot billing choice' do
    context.config.copilot_token = 'synthetic'
    context.config.copilot_home = Etc.getpwuid.dir
    expect { context.chat(provider: :copilot, model: 'default') }.to raise_error(RubyLLM::ConfigurationError)
    expect(RubyLLM::Provider.configured_providers(context.config)).to include(RubyLLM::Providers::Copilot)
  end

  context 'with a running agent' do
    before { allow(chat.provider).to receive(:acp_command).and_return(command) }

    let(:tool) do
      Class.new(RubyLLM::Tool) do
        def self.name = 'CityLookup'

        description 'Look up a city'
        parameter :city, description: 'City name'

        def execute(city:) = "Found #{city}"
      end
    end

    it 'returns a dynamic Claude tool to Chat without authorizing the agent' do
      expect(chat.with_tools(tool).ask('claude').content).to include('Found Paris')
    end

    it 'denies a permission request from another session' do
      expect(chat.with_tools(tool).ask('foreign').content).to end_with('foreign')
    end

    it 'refuses a request for permission' do
      expect(chat.ask('permission').content).to end_with('permission')
    end

    it 'reports missing authorization without quoting the agent' do
      expect { chat.ask('auth') }.to raise_error(RubyLLM::UnauthorizedError, /Sign in/)
    end

    it 'times out an unresponsive agent' do
      chat.provider.config.request_timeout = 0.3
      expect { chat.ask('timeout') }.to raise_error(RubyLLM::ConnectionError, /timed out/) { |error|
        expect(error).to be_timeout
      }
    end

    it 'rejects a tool call during initialization' do
      allow(chat.provider).to receive(:acp_command).and_return(command + ['early'])
      expect { chat.with_tools(tool).ask('Hello') }.to raise_error(RubyLLM::Error, /Unexpected ACP tool request/)
    end

    it 'returns a call for RubyLLM to execute and includes the result on the next step' do
      expect(chat.with_tools(tool).ask('lookup').content).to include('Found Paris')
      expect(chat.messages.map(&:role)).to eq(%i[user assistant tool assistant])
    end

    it 'leaves protected calls pending with RubyLLM' do
      tool = Class.new(RubyLLM::Tool) do
        def self.name = 'ProtectedLookup'

        description 'Look up a city'
        parameter :city, description: 'City name'
        requires_approval

        def execute(**) = raise('unapproved execution')
      end
      chat.with_tools(tool).ask('lookup')
      expect(chat.pending_questions.sole).to be_approval
    end
  end

  it 'reports a missing agent without including the prompt' do
    allow(chat.provider).to receive(:acp_command).and_return(['/no/such/agent', 'acp'])
    allow(Open3).to receive(:popen2).and_call_original
    expect { chat.ask('private') }.to raise_error(RubyLLM::ConfigurationError, /Install .+agent/)
    expect(Open3).not_to have_received(:popen2)
  end

  it 'looks for a bare agent command on PATH and ignores directories' do
    session = described_class::Session.new(chat.provider)
    Dir.mktmpdir do |dir|
      agent = File.join(dir, 'agent')
      File.write(agent, '')
      File.chmod(0o755, agent)
      Dir.mkdir(File.join(dir, 'folder'))
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with('PATH').and_return(['/no/such/dir', dir].join(File::PATH_SEPARATOR))
      expect(%w[agent folder missing].map { |name| session.send(:installed?, name) }).to eq([true, false, false])
      expect([agent, dir].map { |path| session.send(:installed?, path) }).to eq([true, false])
      Dir.chdir(dir) do
        allow(ENV).to receive(:fetch).with('PATH').and_return('.')
        expect(%w[agent ./agent].map { |name| session.send(:installed?, name) }).to eq([false, false])
      end
    end
  end

  it 'rejects HTTP options and generation settings before launching the agent' do
    allow(Open3).to receive(:popen2)
    expect { chat.with_temperature(0.5).ask('Hello') }.to raise_error(ArgumentError, /temperature/)
    expect { context.chat(provider: :antigravity, model: 'default').with_headers('X' => 'a').ask('Hello') }
      .to raise_error(ArgumentError, /headers/)
    expect { context.chat(provider: :antigravity, model: 'default').with_provider_options(foo: 'a').ask('Hello') }
      .to raise_error(ArgumentError, /parameters/)
    expect(Open3).not_to have_received(:popen2)
  end

  {
    'both' => /rejected/,
    'bad-version' => /Invalid ACP frame/,
    'wrong-version' => /version/,
    'missing-session' => /session/,
    'malformed' => /Invalid ACP frame/,
    'invalid-text' => /Invalid ACP text/,
    'wrong-id' => /response id/,
    'refusal' => /rejected/,
    'empty' => /no text/,
    'cancelled' => /did not finish/,
    'disconnect' => /disconnected/
  }.each do |scenario, reason|
    it "handles #{scenario} without saving a partial answer" do
      allow(chat.provider).to receive(:acp_command).and_return(command + [scenario])
      expect { chat.ask('Hello') }.to raise_error(RubyLLM::Error, reason)
      expect(chat.messages.map(&:role)).not_to include(:assistant)
    end
  end

  {
    'max-tokens' => [:max_tokens, '%s 1 Hello'], 'turn-limit' => [:max_turn_requests, '%s 1 Hello'],
    'refused' => [:content_filter, '']
  }.each do |scenario, (reason, content)|
    it "keeps the answer and its finish reason when the turn ends with #{scenario}" do
      allow(chat.provider).to receive(:acp_command).and_return(command + [scenario])
      answer = chat.ask('Hello')
      expect(answer.finish_reason).to eq(reason)
      expect(answer.content.to_s).to eq(format(content, model_for(:gemini)))
    end
  end

  [Errno::ENOENT, EOFError, Errno::EPIPE].each do |error|
    it "lets #{error} raised by the stream callback through unchanged" do
      allow(chat.provider).to receive(:acp_command).and_return(command)
      expect { chat.ask('Hello') { raise error } }.to raise_error(error)
    end
  end

  it 'reports the deadline passing while the stream callback runs as a timeout' do
    allow(chat.provider).to receive(:acp_command).and_return(command)
    chat.provider.config.request_timeout = 0.3
    expect { chat.ask('Hello') { sleep 2 } }.to raise_error(RubyLLM::ConnectionError, /timed out/)
    expect do
      chat.ask('Hello') do
        sleep 2
      rescue StandardError
        nil
      end
    end.to raise_error(RubyLLM::ConnectionError, /timed out/)
  end

  it 'stops streaming once the deadline has passed' do
    allow(chat.provider).to receive(:acp_command).and_return(command)
    allow(described_class::Session).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap { |session| allow(session).to receive(:now).and_return(0.0, 4.0) }
    end
    chunks = []
    expect { chat.ask('Hello') { |chunk| chunks << chunk } }.to raise_error(RubyLLM::ConnectionError, /timed out/)
    expect(chunks).to be_empty
  end

  [nil, 0].each do |timeout|
    it "runs the agent without a deadline when request_timeout is #{timeout.inspect}" do
      allow(chat.provider).to receive(:acp_command).and_return(command)
      chat.provider.config.request_timeout = timeout
      expect(chat.ask('Hello').content).to end_with('Hello')
    end
  end

  it 'lets a Timeout::Error raised by the stream callback through unchanged' do
    allow(chat.provider).to receive(:acp_command).and_return(command)
    expect { chat.ask('Hello') { raise Timeout::Error } }.to raise_error(Timeout::Error)
  end

  it 'asks to install an agent that cannot start' do
    allow(chat.provider).to receive(:acp_command).and_return(command)
    allow(Open3).to receive(:popen2).and_raise(Errno::ENOENT)
    expect { chat.ask('Hello') }.to raise_error(RubyLLM::ConfigurationError, /Install/)
  end

  it 'selects the model with session/set_model when the agent offers no model option' do
    allow(chat.provider).to receive(:acp_command).and_return(command + ['set-model'])
    expect(chat.ask('Hello').content).to eq("#{model_for(:gemini)} 1 Hello")
  end

  it 'ignores unrelated events, denies editor requests and retains the default model' do
    conversation = context.chat(provider: :antigravity, model: 'default')
    allow(conversation.provider).to receive(:acp_command).and_return(command)
    expect(conversation.provider.api_base).to be_nil
    expect(conversation.provider.headers).to eq({})
    expect(conversation.ask('events').content).to eq('default 1 events')
  end

  context 'with instructions' do
    let(:conversation) { context.chat(provider: :antigravity, model: 'default').with_instructions('Be brief') }

    it 'appends every system message to the system prompt of an agent that takes one' do
      allow(conversation.provider).to receive(:acp_command).and_return(command + ['system-prompt'])
      conversation.add_message(role: :user, content: 'Hi')
      conversation.with_instructions('Answer in French', append: true)
      blocks = ['Be brief', 'Answer in French'].map { |text| { type: 'text', text: text } }
      sent = JSON.generate(mode: 'append', content: blocks)
      expect(conversation.ask('Hello').content).to eq("#{sent} 2 Hello")
      expect(conversation.with_instructions(nil).ask('Again').content).to eq('default 4 Again')
    end

    it 'leaves out system messages without text' do
      allow(conversation.provider).to receive(:acp_command).and_return(command + ['system-prompt'])
      [nil, ''].each { |content| conversation.add_message(role: :system, content: content) }
      sent = JSON.generate(mode: 'append', content: [{ type: 'text', text: 'Be brief' }])
      expect(conversation.ask('Hello').content).to eq("#{sent} 1 Hello")
      conversation.with_instructions(nil).add_message(role: :system, content: nil)
      expect(conversation.ask('Again').content).to eq('default 3 Again')
    end

    it 'takes a system message that a hook adds with a Symbol or a String role' do
      allow(conversation.provider).to receive(:acp_command).and_return(command + ['system-prompt'])
      conversation.before_request do |payload|
        payload[:messages].push({ role: :system, content: 'Symbol' }, { role: 'system', content: 'String' })
      end
      blocks = ['Be brief', 'Symbol', 'String'].map { |text| { type: 'text', text: text } }
      sent = JSON.generate(mode: 'append', content: blocks)
      expect(conversation.ask('Hello').content).to eq("#{sent} 1 Hello")
    end

    it 'keeps them in the transcript for other agents' do
      allow(conversation.provider).to receive(:acp_command).and_return(command)
      expect(conversation.ask('Hello').content).to eq('default 2 Hello')
    end
  end

  it 'bounds the total bytes across frames' do
    stub_const('RubyLLM::Protocols::ACP::Session::LIMIT', 320)
    allow(chat.provider).to receive(:acp_command).and_return(command)
    expect { chat.ask('hello') }.to raise_error(RubyLLM::Error, /too large/)
  end

  it 'rejects attachments and forced tool choices' do
    allow(Open3).to receive(:popen2)
    expect { chat.ask('read', with: command.last) }.to raise_error(ArgumentError, /text only/)
    expect { chat.with_tool_options(choice: :required).ask('use a tool') }.to raise_error(ArgumentError, /tool_choice/)
    expect(Open3).not_to have_received(:popen2)
  end

  it 'rejects token-based execution when only a local Copilot profile is configured' do
    context.config.copilot_home = Etc.getpwuid.dir
    provider = context.chat(provider: :copilot, model: 'default').provider
    expect { provider.run_step({}) }.to raise_error(RubyLLM::ConfigurationError, /token/)
  end

  it 'ignores permission requests for built-in or unrelated tools' do
    tools = described_class::Tools.new([{ name: 'lookup' }])
    name = 'mcp__rubyllm__lookup'
    meta = { 'toolName' => name, 'mcpServer' => { 'name' => 'rubyllm', 'source' => 'dynamic' } }
    [nil, 'x', meta.except('mcpServer'), meta.merge('toolName' => 'other')].each do |info|
      call = { 'name' => name, 'rawInput' => {}, '_meta' => { 'claudeCode' => info } }
      expect(tools.capture('toolCall' => call)).to be_nil
    end
    expect(tools.capture('toolCall' => { 'name' => name, 'rawInput' => {}, '_meta' => 'x' })).to be_nil
    expect(tools.capture('toolCall' => { 'name' => name, '_meta' => { 'claudeCode' => meta }, 'rawInput' => [] }))
      .to be_nil
    expect(tools.capture({})).to be_nil
  end

  it 'requires advertised support before exposing tools' do
    tools = described_class::Tools.new([{ name: 'lookup' }])
    expect(described_class::Tools.new([]).servers({})).to be_empty
    expect { tools.servers({}) }.to raise_error(RubyLLM::ConfigurationError, /Ruby tools/)
  end

  it 'rejects invalid routing and unregistered tool requests' do
    tools = described_class::Tools.new([{ name: 'lookup' }])
    server = tools.servers('agentCapabilities' => { 'mcpCapabilities' => { 'acp' => true } }).first
    request = { 'method' => 'tools/call', 'requestId' => 'r', 'serverId' => server.fetch(:serverId),
                'sessionId' => 's' }
    [nil, request.merge('serverId' => 'x'), request.merge('sessionId' => 'x'),
     request.except('requestId')].each do |bad|
      expect(tools.reply(bad, session: 's', prompting: true).dig(:error, :code)).to eq(-32_602)
    end
    meta = { '_meta' => { 'io.modelcontextprotocol/protocolVersion' => '2026-07-28' } }
    [{ 'name' => 'other' }, { 'name' => 'lookup', 'arguments' => [] }].each do |params|
      reply = tools.reply(request.merge('params' => params.merge(meta)), session: 's', prompting: true)
      expect(reply.dig(:result, :error, :code)).to eq(-32_602)
    end
  end

  it 'checks the MCP revision of every request and accepts a null session' do
    tools = described_class::Tools.new([{ name: 'lookup' }])
    server = tools.servers('agentCapabilities' => { 'mcpCapabilities' => { 'acp' => true } }).first
    ping = { 'method' => 'ping', 'requestId' => 'r', 'serverId' => server.fetch(:serverId) }
    version = ->(value) { { 'params' => { '_meta' => { 'io.modelcontextprotocol/protocolVersion' => value } } } }
    reply = ->(request) { tools.reply(request, session: 's', prompting: true) }

    expect(reply.call(ping.merge(version.call('2026-07-28')))).to eq(result: { result: {} })
    expect(reply.call(ping.merge(version.call('2026-07-28'), 'sessionId' => nil))).to eq(result: { result: {} })
    [ping, ping.merge('params' => nil), ping.merge('params' => { '_meta' => 'x' }),
     ping.merge(version.call(5))].each do |request|
      expect(reply.call(request).dig(:result, :error, :code)).to eq(-32_602)
    end
    expect(reply.call(ping.merge(version.call('2025-11-25'))).dig(:result, :error))
      .to include(code: -32_022, data: { supported: ['2026-07-28'], requested: '2025-11-25' })
  end

  it 'stops the dedicated process group even when the agent has already exited' do
    child = instance_double(Process::Waiter, pid: 123_456, alive?: false)
    allow(Process).to receive(:kill).and_raise(Errno::ESRCH)
    described_class::Session.new(chat.provider).send(:stop, child)
    expect(Process).to have_received(:kill).with('KILL', -123_456)
  end
end
