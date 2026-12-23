# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:ran) { Queue.new }
  let(:runner) { UnsandboxedRunner.new }
  let(:instrumenter) { CaptureInstrumenter.new }
  let(:chat) { new_chat }

  def stock = tool('Stock', :sku) { |sku:| { sku:, units: sku.size } }
  def refund = tool('Refund', :order, -> { requires_approval }) { |order:| "refunded #{order}" }
  def pick = tool('Pick', :what) { |what:| "picked #{ask("Which #{what}?")}" }

  def tool(name, parameter, setup = nil, &body)
    log = ran
    Class.new(RubyLLM::Tool) do
      define_singleton_method(:name) { name }
      description "The #{name} tool"
      parameter parameter
      instance_exec(&setup) if setup
      define_method(:perform, &body)
      define_method(:execute) do |**arguments|
        perform(**arguments).tap { log << [self.name, *arguments.values] }
      end
    end
  end

  def new_chat(provider = :gemini)
    context = RubyLLM.context do |config|
      config.sandbox = runner
      config.instrumenter = instrumenter
    end
    context.chat(model: model_for(provider), provider:)
  end

  def runs = Array.new(ran.size) { ran.pop }

  def program(code, id: 'call_1', **arguments)
    call = RubyLLM::ToolCall.new(id:, name: 'run_code', arguments: { 'code' => code, **arguments })
    RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { id => call })
  end

  def start(code, *tools, language: :ruby, **options)
    chat.with_tools(*tools).with_code_execution(tools:, languages: [language], **options)
    chat.add_message(role: :user, content: 'Go')
    chat.add_message(program(code))
    chat.run_tools
  end

  def report = JSON.parse(chat.messages.last.content)

  describe 'what the model is told' do
    it 'moves the tools from the request into the description of run_code' do
      chat.with_tools(stock, refund).with_code_execution(tools: true)
      functions = chat.render[:tools].flat_map { |entry| entry[:functionDeclarations] }

      expect(functions.map { |function| function[:name] }).to contain_exactly('run_code', 'refund')
      expect(chat.tools[:run_code].description).to include('<tool call="tools.stock"', 'The Stock tool', 'tools.name(')
    end

    %i[anthropic openai gemini mistral].each do |provider|
      it "sends #{provider} no code runner of its own" do
        payload = new_chat(provider).with_tools(stock).with_code_execution(tools: true).render

        expect(payload.to_json).not_to match(/code_execution_2|programmatic|allowed_callers/)
      end
    end

    it 'leaves deferred tools with the model' do
      chat.with_tools(stock).with_tools(pick, defer: true).with_code_execution(tools: true)

      expect(chat.program_tools.keys).to eq(['stock'])
      expect(chat.render[:tools].to_json).not_to include('"name":"stock"')
    end

    it 'says nothing about tools when only shell can run' do
      chat.with_tools(stock).with_code_execution(tools: true, languages: [:shell])

      expect(chat.tools[:run_code].description).not_to include('ToolError')
    end

    it 'raises for two tools code would call by one name' do
      dashed = tool('Stock', :sku) { |sku:| sku }.tap { |klass| klass.define_method(:name) { 'my-stock' } }
      scored = tool('Stock', :sku) { |sku:| sku }.tap { |klass| klass.define_method(:name) { 'my_stock' } }
      chat.with_tools(dashed, scored).with_code_execution(tools: true)

      expect { chat.program_tools }.to raise_error(ArgumentError, /Two tools are named my_stock in code/)
    end
  end

  describe 'options' do
    it 'takes native: only with tools:' do
      expect { chat.with_code_execution(native: true) }.to raise_error(ArgumentError, /pass tools: with it/)
      expect { chat.with_code_execution(tools: true, native: 1) }.to raise_error(ArgumentError, /true or false/)
      expect(chat.with_code_execution(tools: true, native: false).code_execution).to include(native: false)
    end

    it 'batches chats whose code runs here' do
      chat.with_tools(stock).with_code_execution(tools: true).ask_later('Go')

      expect(RubyLLM::Batch.send(:normalize_chats, [chat])).to eq([chat])
    end
  end

  {
    ruby: "puts %w[a bb].sum { |sku| tools.stock(sku: sku)['units'] }",
    python: "print(sum(tools.stock(sku=sku)['units'] for sku in ['a', 'bb']))",
    javascript: <<~JAVASCRIPT
      async function main() {
        const found = await Promise.all(["a", "bb"].map((sku) => tools.stock({ sku })));
        console.log(found.reduce((sum, item) => sum + item.units, 0));
      }
      main();
    JAVASCRIPT
  }.each do |language, code|
    it "lets #{language} call tools and gives the model only what it prints" do
      command = RubyLLM::CodeExecution::Language[language].program
      skip "#{command} is not installed" unless system(command, '--version', out: File::NULL, err: File::NULL)

      start(code, stock, language:)

      expect(report).to include('exit_code' => 0, 'stdout' => "3\n")
      expect(runs).to contain_exactly(%w[stock a], %w[stock bb])
      expect(chat.messages.count(&:tool_result?)).to eq(1)
    end
  end

  it 'runs each call through the callbacks and instrumentation of any other' do
    seen = []
    chat.before_tool_call { |call| seen << [:before, call.name] }
    chat.after_tool_result { |result| seen << [:after, result.class] }
    chat.around_tool_call { |call, &run| run.call.tap { seen << [:around, call.name] } }
    start("tools.stock(sku: 'a')", stock)
    ids = instrumenter.events.filter_map { |name, payload| payload[:tool_call_id] if name == 'tool_call.ruby_llm' }

    expect(seen).to eq([[:before, 'run_code'], [:before, 'stock'], [:around, 'stock'], [:after, Hash],
                        [:around, 'run_code'], [:after, String]])
    expect(ids).to contain_exactly('call_1/1', 'call_1')
  end

  def meet_at(gate, who)
    gate << who
    sleep 0.01 until gate.size == 2
    who
  end

  it 'runs parallel calls together when the chat does' do
    example = self
    gate = Queue.new
    meet = tool('Meet', :who) { |who:| example.meet_at(gate, who) }
    chat.with_tool_options(concurrency: :threads)
    start('puts %w[a b].map { |who| Thread.new { tools.meet(who: who) } }.map(&:value).join', meet)

    expect(report['stdout']).to eq("ab\n")
  end

  %i[threads fibers].each do |mode|
    it "starts a call that arrives while another runs on #{mode}" do
      gate = Queue.new
      example = self
      meet = tool('Meet', :who) { |who:| example.meet_at(gate, who) }
      chat.with_tool_options(concurrency: mode)
      start("first = Thread.new { tools.meet(who: 'a') }\nsleep 0.5\nputs tools.meet(who: 'b') + first.value", meet)

      expect(report['stdout']).to eq("ba\n")
    end
  end

  it 'runs no more calls at once than the chat allows, and an exclusive one alone' do
    running = Queue.new
    most = Queue.new
    count = lambda do |given|
      running << given
      most << [given, running.size]
      sleep 0.05
      running.pop
    end
    shared = tool('Shared', :given) { |given:| count.call(given).to_s }
    alone = tool('Alone', :given, -> { exclusive }) { |given:| count.call(given).to_s }
    chat.with_tool_options(concurrency: :threads, workers: 2)
    start(<<~RUBY, shared, alone)
      calls = 6.times.map { |i| Thread.new { i == 3 ? tools.alone(given: 'alone') : tools.shared(given: 'shared') } }
      calls.each(&:join)
    RUBY
    sizes = Array.new(most.size) { most.pop }

    expect(sizes.size).to eq(6)
    expect(sizes.map(&:last).max).to eq(2)
    expect(sizes.to_h['alone']).to eq(1)
  end

  it 'reports output as progress' do
    lines = []
    chat.after_tool_progress { |_, progress| lines << progress.message }
    start("puts 'working'; tools.stock(sku: 'a')", stock)

    expect(lines).to eq(['working'])
  end

  describe 'results' do
    { 'text' => 'text', 'text that is only a number' => '42', 'a list' => [1, { 'a' => 2 }], 'nothing' => nil,
      'a number' => 4 }.each do |label, value|
      it "returns #{label} as data" do
        give = tool('Give', :given) { |**| value }
        start("p tools.give(given: 'x')", give)

        expect(report['stdout']).to eq("#{value.inspect}\n")
      end
    end

    it 'lets Ruby read a result by String or Symbol' do
      nested = tool('Nested', :given) { |**| { a: { b: [{ c: 1 }] } } }
      start(<<~RUBY, nested)
        result = tools.nested(given: 'x')
        p result[:a]['b'][0][:c], result.dig(:a, :b, 0, :c), result.fetch(:a).key?(:b), result.fetch(:z, 2), result[:z]
      RUBY

      expect(report['stdout'].split("\n")).to eq(%w[1 1 true 2 nil])
    end

    it 'returns JSON text as data, as an MCP server gives it' do
      give = tool('Give', :given) { |**| '{"units": 3}' }
      start("p tools.give(given: 'x')['units']", give)

      expect(report['stdout']).to eq("3\n")
    end

    it 'raises ToolError for a result that cannot be written as JSON' do
      give = tool('Give', :given) { |**| { bytes: "\xFF" } }
      start("begin; tools.give(given: 'x'); rescue ToolError; puts 'unreadable'; end", give)

      expect(report['stdout']).to eq("unreadable\n")
    end

    it 'names a file the code cannot read' do
      draw = tool('Draw', :given) { |**| ['Done', RubyLLM::Attachment.new(StringIO.new('x'), filename: 'a.png')] }
      start("puts tools.draw(given: 'x')", draw)

      expect(report['stdout']).to eq("Done\n\n[a.png: code cannot read this file]\n")
    end

    it 'raises ToolError for a tool that answers with an error, and for an unknown tool' do
      broken = tool('Broken', :given) { |**| { error: 'No stock' } }
      start("begin; tools.broken(given: 1); rescue ToolError => e; puts e.message; end\ntools.nope", broken)

      expect(report['stdout']).to eq("No stock\n")
      expect(report['stderr']).to include('There is no tool named nope')
      expect(report['completed_calls']).to eq(['broken({"given":1})'])
    end

    it 'ends the turn for a tool that halts' do
      finish = tool('Finish', :given) { |**| halt('Bye') }
      start("puts tools.finish(given: 'x')", finish)

      expect(report['stdout']).to eq("Bye\n")
      expect(chat.messages.last.finish_reason).to eq(:halted)
    end

    it 'raises what a tool raises, and stops the program' do
      failing = tool('Failing', :given) { |**| raise 'Database down' }

      expect { start("tools.failing(given: 'x'); sleep 60", failing) }.to raise_error('Database down')
    end
  end

  describe 'a call that needs approval' do
    let(:code) { "puts tools.stock(sku: 'a')['units']\nputs tools.refund(order: '1')" }

    it 'pauses the program and carries on without running a finished call again' do
      start(code, stock, refund)
      question = chat.pending_questions.first

      expect(chat).to be_waiting
      expect(question).to be_approval
      expect(question.id).to eq(question.tool_call.id)
      expect([question.tool_call.name, question.tool_call.arguments]).to eq(['refund', { 'order' => '1' }])
      expect(runs).to eq([%w[stock a]])

      question.approve
      chat.run_tools

      expect(runs).to eq([%w[refund 1]])
      expect(report['stdout']).to eq("1\nrefunded 1\n")
    end

    it 'takes the id, and the first decision of two' do
      start(code, stock, refund)
      id = chat.pending_questions.first.id
      chat.approve(id)
      chat.decline(id)
      chat.run_tools

      expect(runs).to include(%w[refund 1])
    end

    it 'runs with the arguments the person changed and tells the model' do
      start(code, stock, refund)
      chat.approve(chat.pending_questions.first, arguments: { 'order' => '9' })
      chat.run_tools

      expect(runs).to include(%w[refund 9])
      expect(report['approval_notes'].first).to include('changed arguments: {"order":"9"}')
    end

    it 'raises ToolError with the note of a declined call' do
      start("begin; tools.refund(order: '1'); rescue ToolError => e; puts e.message; end", refund)
      chat.decline(chat.pending_questions.first, 'Shipped already')
      chat.run_tools

      expect(report['stdout']).to eq("Shipped already\n")
      expect(runs).to be_empty
    end

    it 'cannot be remembered' do
      start(code, stock, refund)

      expect { chat.pending_questions.first.approve(remember: true) }.to raise_error(ArgumentError, /one at a time/)
      expect(chat).to be_waiting
    end

    it 'asks for every parallel call at once' do
      start('puts 3.times.map { |i| Thread.new { tools.refund(order: i.to_s) } }.map(&:value)', refund)

      expect(chat.pending_questions.size).to eq(3)
      chat.pending_questions.each(&:approve)
      chat.run_tools
      expect(runs).to contain_exactly(%w[refund 0], %w[refund 1], %w[refund 2])
    end

    it 'follows a block that decides without asking' do
      decision = nil
      gated = tool('Gated', :given, -> { requires_approval { |_call| decision } }) { |given:| given }
      start("puts tools.gated(given: 'x')", gated)
      expect(chat).to be_waiting

      decision = true
      chat.run_tools
      expect(report['stdout']).to eq("x\n")
    end

    it 'stops a program that makes other calls the second time' do
      stub_const('RubyLLM::CodeExecution::Program::DIVERGED', 0.3)
      start("tools.stock(sku: Process.clock_gettime(1).to_s); tools.refund(order: '1')", stock, refund)
      chat.pending_questions.first.approve
      chat.run_tools

      expect(runs.map(&:first)).to eq(['stock'])
      expect(report['error']).to include('made different calls')
      expect(report['completed_calls'].size).to eq(1)
    end

    it 'holds a new call until the finished ones are back' do
      marker = File.join(Dir.mktmpdir, 'ran')
      code = <<~RUBY
        early = Thread.new { puts tools.stock(sku: 'new')['units'] } if File.exist?(#{marker.inspect})
        sleep 0.3
        puts tools.stock(sku: 'a')['units']
        File.write(#{marker.inspect}, '')
        early&.join
        puts tools.refund(order: '1')
      RUBY
      start(code, stock, refund)
      chat.approve('call_1/2').run_tools

      expect(report['stdout']).to eq("1\n3\nrefunded 1\n")
      expect(runs).to eq([%w[stock a], %w[stock new], %w[refund 1]])
    ensure
      FileUtils.rm_rf(File.dirname(marker))
    end

    it 'reports the output of a program that runs again once' do
      lines = []
      chat.after_tool_progress { |_, progress| lines << progress.message }
      start("puts 'one'; $stdout.flush; tools.refund(order: '1'); puts 'two'", refund)
      chat.approve('call_1/1').run_tools

      expect(lines).to eq(%w[one two])
    end

    it 'starts no call once the program is told to stop' do
      start(<<~RUBY, stock, refund)
        def call(name, arguments)
          UNIXSocket.open(ENV['RUBYLLM_TOOLS_SOCKET']) do |socket|
            socket.puts(JSON.generate(name:, arguments:))
            socket.gets
          end
        end
        call('refund', order: '1')
        call('stock', sku: 'late')
      RUBY

      expect(chat.pending_questions.map(&:id)).to eq(['call_1/1'])
      expect(runs).to be_empty
    end

    it 'raises ToolError for a call a block denies' do
      guarded = tool('Guarded', :given, -> { requires_approval { false } }) { |given:| given }
      start("begin; tools.guarded(given: 'x'); rescue ToolError => e; puts e.message; end", guarded)

      expect(report['stdout']).to include('denied the guarded tool call')
      expect(runs).to be_empty
    end

    it 'returns the Hash a call was declined with' do
      start("puts tools.refund(order: '1')['reason']", refund)
      chat.decline('call_1/1', { reason: 'Shipped already' }).run_tools

      expect(report['stdout']).to eq("Shipped already\n")
    end

    it 'keeps a question about a tool the chat no longer has' do
      start("tools.refund(order: '1')", stock, refund)
      chat.with_tools(nil).with_tools(stock)

      expect(chat.pending_questions.map(&:id)).to eq(['call_1/1'])
      expect(chat).to be_waiting
    end

    it 'answers a call to a namespaced tool' do
      crm = tool('Refund', :order, -> { namespace(:crm) && requires_approval }) { |order:| "refunded #{order}" }
      start("puts tools.crm_refund(order: '1')", crm)
      chat.approve('call_1/1').run_tools

      expect(report['stdout']).to eq("refunded 1\n")
    end

    it 'does not repeat a call that was interrupted after the answer' do
      start(code, stock, refund)
      chat.pending_questions.first.approve
      state = chat.instance_variable_get(:@tool_call_state)
      call = chat.messages.last.tool_calls['call_1']
      input = state.input(call)
      input['program']['calls'].last['started'] = true
      state.record_input(call, input)
      runs
      chat.run_tools

      expect(runs).to be_empty
      expect(report['stderr']).to include('interrupted')
    end
  end

  it 'pauses for a question a tool asks and gives it the answer' do
    start("puts tools.pick(what: 'seat')", pick)
    question = chat.pending_questions.first

    expect([question.message, question.approval?, question.tool_call.name]).to eq(['Which seat?', false, 'pick'])

    question.answer('window')
    chat.run_tools
    expect(report['stdout']).to eq("picked window\n")
  end

  it 'gives each question a tool asks its own answer' do
    trip = tool('Trip', :given) { |**| "#{ask('From?')} to #{ask('Until?')}" }
    start("puts tools.trip(given: 'x')", trip)
    chat.pending_questions.first.answer('Berlin')
    chat.run_tools
    chat.pending_questions.first.answer('Rome')
    chat.run_tools

    expect(report['stdout']).to eq("Berlin to Rome\n")
  end

  it 'runs a tool the person approved for the rest of the chat' do
    gated = refund
    chat.with_tools(gated)
    chat.add_message(role: :user, content: 'Go')
    call = RubyLLM::ToolCall.new(id: 'call_0', name: 'refund', arguments: { 'order' => '0' })
    chat.add_message(role: :assistant, content: '', tool_calls: { 'call_0' => call })
    chat.approve('call_0', remember: true).run_tools
    start("puts tools.refund(order: '1')", gated)

    expect(report['stdout']).to eq("refunded 1\n")
  end

  it 'waits for a task while the program runs' do
    slow = Class.new(RubyLLM::Tool) do
      def self.name = 'Slow'
      description 'Slow'
      def execute = RubyLLM::Task.new(poll_interval: 0.05)
      def resume(_task) = 'finished'
    end
    start('puts tools.slow', slow)

    expect(report['stdout']).to eq("finished\n")
  end

  it 'keeps an exclusive tool on its own' do
    alone = tool('Alone', :given, -> { exclusive }) { |given:| given }
    chat.with_tools(alone).with_code_execution(tools: [alone])

    expect(chat.tools[:run_code]).to be_exclusive
  end

  it 'reports the calls that ran when the program passes its time limit' do
    allow(runner).to receive(:timeout).and_return(1)
    start("tools.stock(sku: 'a'); sleep 30", stock)

    expect(report).to include('error' => /time limit/, 'completed_calls' => ['stock({"sku":"a"})'])
  end

  it 'stops the program when the chat is cancelled' do
    stop = tool('Stop', :given) { |**| 'stopping' }
    chat.after_tool_result { |result| chat.cancel if result == 'stopping' }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    expect { start("tools.stop(given: 'x'); sleep 60", stop) }.to raise_error(RubyLLM::CancelledError)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 30
  end

  it 'carries on with a model from another provider' do
    start("puts tools.stock(sku: 'abc')['units']", stock)
    chat.with_model(model_for(:anthropic), provider: :anthropic)

    expect(chat.render[:messages].to_json).to include('exit_code')
    expect(chat.render[:tools].map { |entry| entry[:name] }).to eq(['run_code'])
  end

  it 'limits the calls of one program' do
    stub_const('RubyLLM::CodeExecution::Program::MAX_CALLS', 2)
    start('3.times { |i| tools.stock(sku: i.to_s) }', stock)

    expect(runs.size).to eq(2)
    expect(report['stderr']).to include('tool calls')
  end

  it 'answers a request that is not a call with an error' do
    start(<<~RUBY, stock)
      %w[nonsense [] {"name":1}].each do |line|
        UNIXSocket.open(ENV['RUBYLLM_TOOLS_SOCKET']) { |socket| socket.puts(line); puts socket.gets }
      end
    RUBY

    expect(report['stdout'].lines.size).to eq(3)
    expect(report['stdout'].lines).to all(include('named arguments'))
  end

  it 'explains a temporary directory whose path is too long for a socket' do
    expect { RubyLLM::CodeExecution::Bridge.new("/#{'x' * 120}", Queue.new) }
      .to raise_error(RubyLLM::ConfigurationError, /TMPDIR/)
  end

  describe 'when something stops the program' do
    def stuck = tool('Stuck', :given, -> { timeout false }) { |**| sleep 30 }

    %i[threads fibers].each do |mode|
      it "raises what a tool raises on #{mode}, after the calls beside it finish" do
        failing = tool('Failing', :given) { |**| raise 'Database down' }
        slow = tool('Slow', :given) { |given:| sleep(0.5) && given }
        chat.with_tool_options(concurrency: mode)
        code = "Thread.new { tools.slow(given: 'x') }\nsleep 0.1\ntools.failing(given: 'x')\nsleep 30"

        expect { start(code, failing, slow) }.to raise_error('Database down')
        expect(runs).to eq([%w[slow x]])
      end

      it "stops its calls on #{mode} when run_code passes its time limit" do
        chat.with_tool_options(concurrency: mode, timeout: 1.5)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        start("tools.stuck(given: 'x')", stuck)

        expect(chat.messages.last.content).to include('timeout and was stopped')
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 20
      end
    end

    it 'cancels the tasks it waited for' do
      cancelled = ran
      task = Class.new(RubyLLM::Task) { define_method(:cancel) { cancelled << :cancelled } }
      endless = Class.new(RubyLLM::Tool) do
        def self.name = 'Endless'
        description 'Endless'
        def execute = RubyLLM::Task.new(poll_interval: 60)
        define_method(:task) { |_state, tool_call: nil| task.new(poll_interval: 60, tool_call:) }
      end
      allow(runner).to receive(:timeout).and_return(1)
      start('tools.endless', endless)

      expect(report['error']).to include('time limit')
      expect(runs).to eq([:cancelled])
    end

    it 'raises what the sandbox raises' do
      chat.with_tools(stock).with_code_execution(tools: true, languages: [:ruby])
      chat.tools[:run_code].languages
      allow(runner).to receive(:run).and_raise(RubyLLM::ConfigurationError, 'No sandbox here')

      expect { start('puts 1', stock) }.to raise_error(RubyLLM::ConfigurationError, 'No sandbox here')
    end

    it 'carries on when the code hangs up before its answer' do
      slow = tool('Slow', :given) { |given:| sleep(0.3) && given }
      start(<<~RUBY, slow)
        UNIXSocket.open(ENV['RUBYLLM_TOOLS_SOCKET']) { |s| s.puts('{"name":"slow","arguments":{"given":"a"}}') }
        puts tools.slow(given: 'b')
      RUBY

      expect(report['stdout']).to eq("b\n")
    end

    it 'raises on a platform without Unix sockets' do
      hide_const('UNIXServer')

      expect { start('puts 1', stock) }.to raise_error(RubyLLM::ConfigurationError, /this platform/)
    end

    it 'ignores a connection that sends nothing' do
      start("UNIXSocket.open(ENV['RUBYLLM_TOOLS_SOCKET']).close; puts tools.stock(sku: 'a')['units']", stock)

      expect(report['stdout']).to eq("1\n")
    end
  end
end
