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

  # JRuby takes several seconds to start a program.
  def time_to_start = RUBY_ENGINE == 'ruby' ? 4 : 15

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
      expect(chat.render[:tools].to_json).to include('"name":"stock"')
    end

    it 'lets a tool share its name with a tool choice' do
      auto = tool('Auto', :given) { |given:| given }
      chat.with_tools(auto).with_code_execution(tools: true).with_tool_options(choice: :auto)

      expect { chat.render }.not_to raise_error
    end

    it 'refuses to force a call only code can make' do
      chat.with_tools(stock).with_code_execution(tools: true).with_tool_options(choice: :stock)

      expect { chat.render }.to raise_error(ArgumentError, /Choose run_code/)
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
      needs_async(mode)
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

    it 'raises ToolError for text that is not UTF-8' do
      give = tool('Give', :given) { |**| "\xFF" }
      start("begin; tools.give(given: 'x'); rescue ToolError => e; puts e.message; end", give)

      expect(report['stdout']).to include('cannot be written as JSON')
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

    it 'keeps approval notes across later pauses in the same program' do
      start("puts tools.refund(order: '1')\nputs tools.refund(order: '2')", refund)
      chat.approve(chat.pending_questions.first, arguments: { 'order' => '9' })
      chat.run_tools

      expect(chat).to be_waiting
      chat.approve(chat.pending_questions.first)
      chat.run_tools

      expect(runs).to eq([%w[refund 9], %w[refund 2]])
      expect(report['approval_notes']).to eq(['The user approved refund with changed arguments: {"order":"9"}'])
    end

    it 'reports the arguments the user approved when the tool changes them in place' do
      trimming = tool('Refund', :order, -> { requires_approval }) { |order:| order.strip! || order }
      start("puts tools.refund(order: '1')", trimming)
      chat.approve(chat.pending_questions.first, arguments: { 'order' => ' 9 ' })
      chat.run_tools

      expect(report['stdout']).to eq("9\n")
      expect(report['approval_notes']).to eq(['The user approved refund with changed arguments: {"order":" 9 "}'])
    end

    it 'keeps the approved arguments in the note when the call resumes after changing them' do
      trimming = tool('Refund', :order, -> { requires_approval }) do |order:|
        order.strip!
        RubyLLM::Task.new(poll_interval: 0.05)
      end
      trimming.define_method(:resume) { |_task, **| 'refunded' }
      asking = tool('Pick', :what, -> { requires_approval }) do |what:|
        what.strip!
        "picked #{ask("Which #{what}?")}"
      end
      start("puts tools.refund(order: '1')\nputs tools.pick(what: 'size')", trimming, asking)
      chat.approve(chat.pending_questions.first, arguments: { 'order' => ' 9 ' })
      chat.run_tools
      chat.approve(chat.pending_questions.first, arguments: { 'what' => ' color ' })
      chat.run_tools
      chat.pending_questions.first.answer('red')
      chat.run_tools

      expect(report['stdout']).to eq("refunded\npicked red\n")
      expect(report['approval_notes']).to eq(
        ['The user approved refund with changed arguments: {"order":" 9 "}',
         'The user approved pick with changed arguments: {"what":" color "}']
      )
    end

    it 'does not record an approval note when a resolver denies edited arguments' do
      policy = -> { requires_approval { |call| false if call.arguments['given'] == 'blocked' } }
      gated = tool('Gated', :given, policy) { |given:| given }
      start("begin; tools.gated(given: 'ok'); rescue ToolError => e; puts e.message; end", gated)
      chat.approve(chat.pending_questions.first, arguments: { 'given' => 'blocked' })
      chat.run_tools

      expect(report['stdout']).to include('denied')
      expect(report['approval_notes']).to be_nil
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
      start("tools.stock(sku: Process.clock_gettime(Process::CLOCK_MONOTONIC).to_s); tools.refund(order: '1')", stock,
            refund)
      chat.pending_questions.first.approve
      chat.run_tools

      expect(runs.map(&:first)).to eq(['stock'])
      expect(report['error']).to include('made different calls')
      expect(report['completed_calls'].size).to eq(1)
    end

    it 'holds a new call until the finished ones are back' do
      marker = File.join(Dir.mktmpdir, 'ran')
      code = <<~RUBY
        early = Thread.new { tools.stock(sku: 'new')['units'] } if File.exist?(#{marker.inspect})
        sleep 0.3
        puts tools.stock(sku: 'a')['units']
        File.write(#{marker.inspect}, '')
        refund = tools.refund(order: '1')
        puts early.value if early
        puts refund
      RUBY
      start(code, stock, refund)
      chat.approve('call_1/2').run_tools

      expect(report['stdout']).to eq("1\n3\nrefunded 1\n")
      expect(runs).to eq([%w[stock a], %w[refund 1], %w[stock new]])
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
        RubyLLMTools.exchange('{"name":"refund","arguments":{"order":"1"}}')
        RubyLLMTools.exchange('{"name":"stock","arguments":{"sku":"late"}}')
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

    it 'asks the tool again about the arguments the person changed' do
      deny = ->(call) { false if call.arguments['given'] == '99' }
      capped = tool('Capped', :given, -> { requires_approval(&deny) }) { |given:| given }
      start("begin; tools.capped(given: '1'); rescue ToolError => e; puts e.message; end", capped)
      chat.approve('call_1/1', arguments: { 'given' => '99' }).run_tools

      expect(report['stdout']).to include('denied the capped tool call')
      expect(runs).to be_empty
    end

    it 'runs nothing new when the program skips a call it waited for' do
      marker = File.join(Dir.mktmpdir, 'ran')
      stub_const('RubyLLM::CodeExecution::Program::DIVERGED', 0.5)
      start(<<~RUBY, stock, refund)
        tools.stock(sku: 'new') if File.exist?(#{marker.inspect})
        File.write(#{marker.inspect}, '')
        tools.refund(order: '1')
      RUBY
      chat.approve('call_1/1').run_tools

      expect(runs).to be_empty
      expect(report['error']).to be_a(String)
    ensure
      FileUtils.rm_rf(File.dirname(marker))
    end

    it 'keeps the calls after an exclusive one waiting with it' do
      page = tool('Page', :given, -> { exclusive && requires_approval }) { |given:| given }
      start(<<~RUBY, stock, page)
        first = Thread.new { tools.page(given: 'x') }
        sleep 0.15
        puts tools.stock(sku: 'a')['units'], first.value
      RUBY
      before = runs
      chat.approve('call_1/1').run_tools

      expect([before, runs]).to eq([[], [%w[page x], %w[stock a]]])
    end

    it 'keeps an exclusive call after another that waits' do
      first = tool('First', :given, -> { exclusive && requires_approval }) { |given:| given }
      second = tool('Second', :given, -> { exclusive }) { |given:| given }
      start(<<~RUBY, first, second)
        waiting = Thread.new { tools.first(given: 'x') }
        sleep 0.15
        puts tools.second(given: 'y'), waiting.value
      RUBY
      before = runs
      chat.approve('call_1/1').run_tools

      expect([before, runs]).to eq([[], [%w[first x], %w[second y]]])
    end

    it 'keeps an exclusive call after any call that waits' do
      page = tool('Page', :given, -> { exclusive }) { |given:| given }
      start(<<~RUBY, refund, page)
        waiting = Thread.new { tools.refund(order: '1') }
        sleep 0.15
        puts tools.page(given: 'x'), waiting.value
      RUBY
      before = runs
      chat.approve('call_1/1').run_tools

      expect([before, runs]).to eq([[], [%w[refund 1], %w[page x]]])
    end

    it 'runs an exclusive call before a later one that waits' do
      slow = tool('Slow', :given) { |given:| sleep(0.5) && given }
      page = tool('Page', :given, -> { exclusive }) { |given:| given }
      chat.with_tool_options(concurrency: :threads)
      start(<<~RUBY, slow, page, refund)
        calls = [Thread.new { tools.slow(given: 'a') }]
        sleep 0.15
        calls << Thread.new { tools.page(given: 'b') }
        sleep 0.15
        tools.refund(order: '1')
      RUBY

      expect(runs).to eq([%w[slow a], %w[page b]])
      expect(chat.pending_questions.map(&:id)).to eq(['call_1/3'])
    end

    it 'keeps the first of two decisions made at once' do
      start("puts tools.refund(order: '1')", refund)
      first, second = Array.new(2) { chat.pending_questions.first }
      allow(chat).to receive(:pending_questions).and_return([second])
      chat.decline(first)
      chat.approve(second)

      expect(first.response).not_to be_nil
      expect(second.response).to be_nil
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

  it 'resumes a task only when a worker is free' do
    running = Queue.new
    most = Queue.new
    count = lambda do
      running << 1
      most << running.size
      sleep 0.4
      running.pop
    end
    slow = Class.new(RubyLLM::Tool) do
      def self.name = 'Slow'
      description 'Slow'
      def execute = RubyLLM::Task.new(poll_interval: 0.1)
      define_method(:resume) { |_task| count.call && 'finished' }
    end
    busy = tool('Busy', :given) { |given:| count.call && given }
    chat.with_tool_options(concurrency: :threads, workers: 1)
    start(<<~RUBY, slow, busy)
      task = Thread.new { tools.slow }
      sleep 0.05
      puts tools.busy(given: 'x'), task.value
    RUBY

    expect(report['stdout']).to eq("x\nfinished\n")
    expect(Array.new(most.size) { most.pop }.max).to eq(1)
  end

  it 'finishes a task that started before an exclusive call waits' do
    slow = Class.new(RubyLLM::Tool) do
      def self.name = 'Slow'
      description 'Slow'
      def execute = RubyLLM::Task.new(poll_interval: 0.6)
      def resume(_task) = 'finished'
    end
    page = tool('Page', :given, -> { exclusive && requires_approval }) { |given:| given }
    start(<<~RUBY, slow, page)
      task = Thread.new { tools.slow }
      sleep 0.2
      puts tools.page(given: 'x'), task.value
    RUBY
    chat.approve('call_1/2').run_tools

    expect(report['stdout']).to eq("x\nfinished\n")
  end

  it 'keeps an exclusive tool on its own' do
    alone = tool('Alone', :given, -> { exclusive }) { |given:| given }
    chat.with_tools(alone).with_code_execution(tools: [alone])

    expect(chat.tools[:run_code]).to be_exclusive
  end

  it 'reports the calls that ran when the program passes its time limit' do
    allow(runner).to receive(:timeout).and_return(time_to_start)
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
        puts RubyLLMTools.exchange(line)
      end
    RUBY

    expect(report['stdout'].lines.size).to eq(3)
    expect(report['stdout'].lines).to all(include('named arguments'))
  end

  describe 'when something stops the program' do
    def stuck = tool('Stuck', :given, -> { timeout false }) { |**| sleep 30 }

    %i[threads fibers].each do |mode|
      it "raises what a tool raises on #{mode}, after the calls beside it finish" do
        needs_async(mode)
        failing = tool('Failing', :given) { |**| raise 'Database down' }
        slow = tool('Slow', :given) { |given:| sleep(0.5) && given }
        chat.with_tool_options(concurrency: mode)
        code = "Thread.new { tools.slow(given: 'x') }\nsleep 0.1\ntools.failing(given: 'x')\nsleep 30"

        expect { start(code, failing, slow) }.to raise_error('Database down')
        expect(runs).to eq([%w[slow x]])
      end

      it "stops its calls on #{mode} when run_code passes its time limit" do
        needs_async(mode)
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
      allow(runner).to receive(:timeout).and_return(time_to_start)
      start('tools.endless', endless)

      expect(report['error']).to include('time limit')
      expect(runs).to eq([:cancelled])
    end

    it 'cancels a task that waits for a worker' do
      cancelled = ran
      task = Class.new(RubyLLM::Task) { define_method(:cancel) { cancelled << :cancelled } }
      slow = Class.new(RubyLLM::Tool) do
        def self.name = 'Slow'
        description 'Slow'
        def execute = RubyLLM::Task.new(poll_interval: 0.1)
        define_method(:task) { |_state, tool_call: nil| task.new(poll_interval: 0.1, tool_call:) }
        def resume(task) = task
      end
      failing = tool('Failing', :given) { |**| sleep(0.6) && raise('Database down') }
      chat.with_tool_options(concurrency: :threads, workers: 1)

      expect { start("Thread.new { tools.slow }\nsleep 0.05\ntools.failing(given: 'x')", slow, failing) }
        .to raise_error('Database down')
      expect(runs).to eq([:cancelled])
    end

    it 'raises what the sandbox raises' do
      chat.with_tools(stock).with_code_execution(tools: true, languages: [:ruby])
      chat.tools[:run_code].languages
      allow(runner).to receive(:run).and_raise(RubyLLM::ConfigurationError, 'No sandbox here')

      expect { start('puts 1', stock) }.to raise_error(RubyLLM::ConfigurationError, 'No sandbox here')
    end

    it 'reads no link, pipe, or directory the code leaves as a request' do
      secret = Tempfile.create('secret').tap { |file| file.write('{"name":"stock","arguments":{"sku":"s"}}') }
      secret.close
      start(<<~RUBY, stock)
        requests, replies = ENV.values_at('RUBYLLM_TOOLS_REQUESTS', 'RUBYLLM_TOOLS_REPLIES')
        ids = %w[a b c].map { |digit| digit * 32 }
        File.symlink(#{secret.path.inspect}, File.join(requests, "\#{ids[0]}.json"))
        File.mkfifo(File.join(requests, "\#{ids[1]}.json"))
        Dir.mkdir(File.join(requests, "\#{ids[2]}.json"))
        File.write(File.join(requests, 'other.json'), '{"name":"stock","arguments":{"sku":"o"}}')
        paths = ids.map { |id| File.join(replies, "\#{id}.json") }
        sleep 0.01 until paths.all? { |path| File.exist?(path) }
        paths.each { |path| puts File.read(path) }
        puts tools.stock(sku: 'a')['units']
      RUBY

      expect(report['stdout'].lines.first(3)).to all(include('named arguments'))
      expect(runs).to eq([%w[stock a]])
    ensure
      File.unlink(secret.path)
    end

    it 'keeps the finished calls when a tool raises, for the next run' do
      failures = ['Database down']
      flaky = tool('Flaky', :given) { |given:| failures.any? ? raise(failures.pop) : given }
      expect { start("tools.stock(sku: 'a'); puts tools.flaky(given: 'x')", stock, flaky) }
        .to raise_error('Database down')
      expect(chat.pending_tasks).to be_empty
      chat.run_tools

      expect(report['stdout']).to eq("x\n")
      expect(runs).to eq([%w[stock a], %w[flaky x]])
    end

    it 'raises when a tool exits its thread' do
      quitter = tool('Quitter', :given) { |**| Thread.exit }
      chat.with_tool_options(concurrency: :threads)

      expect { start("tools.quitter(given: 'x')", quitter) }.to raise_error(RubyLLM::Error, /exited its thread/)
    end

    it 'answers a request the code takes back before it is read' do
      allow(File).to receive(:lstat).and_wrap_original do |lstat, path|
        path.end_with?("#{'a' * 32}.json") ? raise(Errno::ENOENT) : lstat.call(path)
      end
      start(<<~RUBY, stock)
        File.write(File.join(ENV['RUBYLLM_TOOLS_REQUESTS'], "\#{'a' * 32}.json"), '')
        puts tools.stock(sku: 'a')['units']
      RUBY

      expect(report['stdout']).to eq("1\n")
    end

    it 'raises when the requests cannot be read' do
      allow(Dir).to receive(:each_child).and_raise(Errno::EACCES)

      expect { start('sleep 30', stock) }.to raise_error(Errno::EACCES)
    end
  end
end
