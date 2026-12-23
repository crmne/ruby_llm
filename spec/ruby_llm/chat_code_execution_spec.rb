# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:cache_dir) { Dir.mktmpdir('ruby_llm-packages-spec') }
  let(:sandbox) { FakeSandbox.new }
  let(:context) do
    RubyLLM.context do |config|
      config.sandbox = sandbox
      config.package_cache_dir = cache_dir
    end
  end
  let(:chat) { context.chat(model: model_for(:openai), provider: :openai) }
  let(:fixture_png) { File.expand_path('../fixtures/ruby.png', __dir__) }

  after { FileUtils.rm_rf(cache_dir) }

  def tool_call(code:, language: 'ruby', id: 'call_1')
    RubyLLM::ToolCall.new(id:, name: 'run_code', arguments: { 'language' => language, 'code' => code })
  end

  def run_code(code, language: 'ruby')
    chat.tools[:run_code].call(language:, code:)
  end

  def report(result)
    JSON.parse(Array(result).first)
  end

  def writing(files)
    FakeSandbox.new do |run|
      files.each do |name, content|
        path = File.join(run[:directory], name)
        FileUtils.mkdir_p(File.dirname(path))
        File.binwrite(path, content)
      end
      FakeSandbox.result(stdout: 'done')
    end
  end

  describe 'usage of a run' do
    let(:sandbox) { FakeSandbox.new { FakeSandbox.result(cpu_time: 1.25) } }

    def run_one_call
      call = tool_call(code: 'puts 1')
      chat.with_code_execution
      allow(chat.provider).to receive(:complete).and_return(
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }),
        RubyLLM::Message.new(role: :assistant, content: 'done', input_tokens: 1, output_tokens: 1)
      )
      chat.ask('Run it')
    end

    it 'adds an entry with the CPU seconds it used' do
      run_one_call

      entry = chat.usage_entries.find { |usage| usage.operation == :code_execution }
      expect(entry.provider).to eq('sandbox')
      expect(entry.model).to eq('FakeSandbox')
      expect(entry).to be_succeeded
      expect(entry.tokens.server_tool_use).to eq('code_execution_seconds' => 1.25)
    end

    it 'falls back to the time the run took when the sandbox measures no CPU time' do
      allow(sandbox).to receive(:run).and_return(FakeSandbox.result)

      run_one_call

      entry = chat.usage_entries.find { |usage| usage.operation == :code_execution }
      expect(entry.tokens.server_tool_use['code_execution_seconds']).to be_a(Float).and be > 0
    end

    it 'attributes the entry to the owner of the chat, also with concurrent tools' do
      owner = Object.new
      chat.with_owner(owner).with_tool_options(concurrency: :threads)

      run_one_call

      expect(chat.usage_entries.find { |usage| usage.operation == :code_execution }.owner).to equal(owner)
    end

    it 'attributes the entry to the owner of the block' do
      owner = Object.new

      RubyLLM.with_owner(owner) { run_one_call }

      expect(chat.usage_entries.find { |usage| usage.operation == :code_execution }.owner).to equal(owner)
    end

    context 'when the sandbox raises' do
      let(:sandbox) { FakeSandbox.new { raise 'the sandbox broke' } }

      it 'adds an entry for the failed run' do
        chat.with_code_execution

        expect { run_code('puts 1') }.to raise_error(RuntimeError, 'the sandbox broke')

        entry = chat.usage_entries.find { |usage| usage.operation == :code_execution }
        expect(entry).to be_failed
        expect(entry.tokens.server_tool_use['code_execution_seconds']).to be_a(Float)
      end
    end

    context 'when the run is cancelled' do
      let(:sandbox) { FakeSandbox.new { raise RubyLLM::CancelledError } }

      it 'adds an entry for the cancelled run' do
        chat.with_code_execution

        expect { run_code('puts 1') }.to raise_error(RubyLLM::CancelledError)

        entry = chat.usage_entries.find { |usage| usage.operation == :code_execution }
        expect(entry).to be_cancelled
        expect(entry.tokens.server_tool_use['code_execution_seconds']).to be_a(Float)
      end
    end

    context 'when the run times out' do
      let(:sandbox) { FakeSandbox.new { FakeSandbox.result(timed_out: true, cpu_time: 3.5) } }

      it 'adds an entry with the seconds it used' do
        run_one_call

        entry = chat.usage_entries.find { |usage| usage.operation == :code_execution }
        expect(entry.tokens.server_tool_use['code_execution_seconds']).to eq(3.5)
      end
    end

    it 'never breaks the run when the entry cannot be written' do
      allow(chat).to receive(:add_usage_entry).and_raise(RuntimeError, 'ledger down')
      chat.with_code_execution

      expect(report(run_code('puts 1'))['exit_code']).to eq(0)
    end

    it 'adds no entry for a sandbox class without a name, rather than invent one' do
      anonymous = Class.new(FakeSandbox) { def self.name = nil }.new
      unnamed = RubyLLM.context do |config|
        config.sandbox = anonymous
        config.package_cache_dir = cache_dir
      end.chat(model: model_for(:openai), provider: :openai).with_code_execution

      unnamed.tools[:run_code].call(language: 'ruby', code: 'puts 1')

      expect(unnamed.usage_entries).to be_empty
      expect(anonymous.runs).not_to be_empty
    end

    it 'leaves what the chat cost alone' do
      tokens = RubyLLM::Tokens.new(input: 1000, output: 1000)
      priced = RubyLLM::Accounting::Usage::Entry.new(
        operation: :chat, provider: 'openai', model: chat.model.id, status: :succeeded, tokens:,
        cost: RubyLLM::Cost.new(amounts: { input: 0.5 }, reported: true, total: 0.5)
      )
      chat.with_code_execution
      chat.add_usage_entry(priced)

      run_code('puts 1')

      expect(chat.usage_entries.map(&:operation)).to eq(%i[chat code_execution])
      expect(chat.cost.total).to eq(0.5)
    end

    it 'names the class configured for an MXC sandbox, not the wrapper around it' do
      stub_const('CodeSandbox', Class.new)
      chat.with_code_execution
      tool = chat.tools[:run_code]

      expect(tool.send(:sandbox_class, RubyLLM::Sandbox::MXC.new(CodeSandbox))).to eq(CodeSandbox)
      expect(tool.send(:sandbox_class, RubyLLM::Sandbox::MXC.new(CodeSandbox.new))).to eq(CodeSandbox)
    end
  end

  describe 'files a store refuses' do
    let(:sandbox) { writing("bad\nname.txt" => 'x', 'kept.txt' => 'y') }

    it 'saves the rest and names the refused file, because the run already happened' do
      skip 'Windows file names cannot hold a newline' if Gem.win_platform?

      store = RubyLLM::FileStore::Memory.new
      chat.with_file_store(store).with_code_execution

      result = report(run_code('puts 1'))

      expect(store.list.map(&:path)).to eq(['kept.txt'])
      expect(result['unsaved_files']).to eq(["bad\nname.txt"])
      expect(result['files_error']).to include('not a path')
    end
  end

  describe 'a run after a file is saved' do
    let(:sandbox) { writing('kept.txt' => 'y') }

    it 'lets a failing after_file_write callback through instead of calling the file unsaved' do
      chat.with_file_store(RubyLLM::FileStore::Memory.new).with_code_execution
      chat.after_file_write { raise ArgumentError, 'callback failed' }

      expect { run_code('puts 1') }.to raise_error(ArgumentError, 'callback failed')
    end
  end

  describe 'describing attachments' do
    def binary(content)
      RubyLLM::Attachment.new(StringIO.new(content), filename: 'report.bin')
    end

    def described_in(attachment)
      chat.send(:unsupported_attachment_handler).call(attachment).content
    end

    it 'keeps the name a file arrived under, and says where a newer file of that name moved it' do
      chat.with_code_execution
      older = binary('old')
      chat.add_message(role: :user, content: 'One', attachments: [older])
      expect(described_in(older)).to include('attachments/report.bin')

      newer = binary('new')
      chat.add_message(role: :user, content: 'Two', attachments: [newer])

      expect(described_in(older)).to include('read it at attachments/report.bin.')
      expect(described_in(older)).not_to include('report-2.bin')
      expect(described_in(newer)).to include('read it at attachments/report.bin. ' \
                                             'The earlier report.bin is now at attachments/report-2.bin.')
    end

    it 'moves an earlier file once, to a name it keeps' do
      chat.with_code_execution
      files = %w[one two three].map { |content| binary(content) }
      files.each { |file| chat.add_message(role: :user, content: 'Here', attachments: [file]) }

      expect(described_in(files[1])).to end_with('The earlier report.bin is now at attachments/report-2.bin.')
      expect(described_in(files[2])).to end_with('attachments/report.bin. ' \
                                                 'The earlier report.bin is now at attachments/report-3.bin.')
    end

    it 'says where a numbered file moved when a folder needs its name' do
      chat.with_code_execution
      chat.add_message(role: :user, content: 'One', attachments: [binary('old')])
      chat.add_message(role: :user, content: 'Two', attachments: [binary('new')])
      part = RubyLLM::Attachment.new(StringIO.new('part'), filename: 'report-2.bin/part.bin')
      chat.add_message(role: :user, content: 'Three', attachments: [part])

      expect(described_in(part)).to end_with('The earlier report-2.bin is now at attachments/report-3.bin.')
    end

    it 'has no handler without code execution or a callback' do
      expect(chat.send(:unsupported_attachment_handler)).to be_nil
    end

    it 'describes nothing without code execution' do
      chat.convert_unsupported_attachments { nil }

      expect(chat.send(:unsupported_attachment_handler).call(binary('old'))).to be_nil
    end

    it 'prefers a conversion, made once, over a description' do
      file = binary('old')
      converted = RubyLLM::Attachment.new(StringIO.new('text'), filename: 'report.txt')
      calls = 0
      chat.with_code_execution.convert_unsupported_attachments do
        calls += 1
        converted
      end

      2.times { expect(chat.send(:unsupported_attachment_handler).call(file)).to equal(converted) }
      expect(calls).to eq(1)
    end

    it 'shows the model the same transcript after a newer file of the same name arrives' do
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'run_code', arguments: {})
      messages = [
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { 'call_1' => call }),
        RubyLLM::Message.new(role: :tool, content: 'ran', tool_call_id: 'call_1', attachments: [binary('old')])
      ]
      before = RubyLLM::CodeExecution.for_model(messages)[1].attachments.first.content

      later = messages + [RubyLLM::Message.new(role: :user, content: 'Hi', attachments: [binary('new')])]
      after = RubyLLM::CodeExecution.for_model(later)[1].attachments.first.content

      expect(after).to eq(before)
    end

    def returned(id, *files)
      call = RubyLLM::ToolCall.new(id: id, name: 'run_code', arguments: {})
      [RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { id => call }),
       RubyLLM::Message.new(role: :tool, content: 'ran', tool_call_id: id, attachments: files)]
    end

    it 'keeps the first description of a file that is attached again' do
      first = binary('old')
      messages = returned('call_1', first)
      before = RubyLLM::CodeExecution.for_model(messages)[1].attachments.first.content

      later = messages + returned('call_2', binary('new')) + returned('call_3', first)
      after = RubyLLM::CodeExecution.for_model(later)[1].attachments.first.content

      expect(after).to eq(before)
    end

    it 'says where a file moved when it is attached again beside the newer one' do
      first = binary('old')
      newer = binary('new')

      seen = RubyLLM::CodeExecution.for_model(returned('call_1', first) + returned('call_2', first, newer))

      expect(seen[3].attachments.last.content).to end_with('The earlier report.bin is now at attachments/report-2.bin.')
    end

    it 'reports no move between two files that arrive together' do
      seen = RubyLLM::CodeExecution.for_model(returned('call_1', binary('old'), binary('new')))

      expect(seen[1].attachments.map(&:content)).to all(end_with('.bin.'))
    end

    it 'says where an earlier file moved when the newer one is shown in full' do
      long = RubyLLM::Attachment.new(StringIO.new('a,b' * RubyLLM::CodeExecution::MAX_MODEL_TEXT), filename: 'rows.csv')
      short = RubyLLM::Attachment.new(StringIO.new('a,b'), filename: 'rows.csv')

      seen = RubyLLM::CodeExecution.for_model(returned('call_1', long) + returned('call_2', short))

      expect(seen[1].attachments.sole.content).to include('read it at attachments/rows.csv.')
      expect(seen[3].attachments.first).to equal(short)
      expect(seen[3].attachments.last.content).to eq('The earlier rows.csv is now at attachments/rows-2.csv.')
    end
  end

  describe '#with_code_execution' do
    it 'enables code execution with Ruby and shell by default' do
      expect(chat.with_code_execution).to be(chat)
      expect(chat.code_execution).to eq(languages: %i[ruby shell])
      expect(chat.tools.keys).to include(:run_code)
    end

    it 'accepts options as keywords or a Hash' do
      chat.with_code_execution(languages: [:python], gems: %w[prawn])
      expect(chat.code_execution).to eq(languages: [:python], gems: %w[prawn])

      chat.with_code_execution({ 'languages' => ['ruby'] })
      expect(chat.code_execution).to eq(languages: [:ruby])
    end

    it 'adds Python when Python packages are declared' do
      chat.with_code_execution(python: %w[pandas])

      expect(chat.code_execution[:languages]).to eq(%i[ruby python shell])
      expect(chat.with_code_execution(virtualenv: '/opt/venv').code_execution[:languages]).to eq(%i[ruby python shell])
    end

    it 'adds JavaScript when npm packages are declared' do
      chat.with_code_execution(npm: %w[pptxgenjs])

      expect(chat.code_execution[:languages]).to eq(%i[ruby javascript shell])
      expect(chat.tools[:run_code].description).to include('JavaScript has these npm packages: pptxgenjs.')
      expect(chat.with_code_execution(node_modules: '/opt/app/node_modules', python: %w[pandas])
                 .code_execution[:languages]).to eq(%i[ruby python javascript shell])
    end

    it 'disables code execution with false' do
      chat.with_code_execution.with_code_execution(false)

      expect(chat.code_execution).to be(false)
      expect(chat.tools).not_to have_key(:run_code)
    end

    it 'rejects nil, unknown options, unknown languages, and options with false' do
      expect { chat.with_code_execution(nil) }.to raise_error(ArgumentError, /accepts false or code execution/)
      expect { chat.with_code_execution(memory: 1) }.to raise_error(ArgumentError, /got memory/)
      expect { chat.with_code_execution(timeout: 5) }.to raise_error(ArgumentError, /got timeout/)
      expect { chat.with_code_execution(languages: [:cobol]) }.to raise_error(ArgumentError, /got cobol/)
      expect { chat.with_code_execution(languages: []) }.to raise_error(ArgumentError, /at least one language/)
      expect { chat.with_code_execution(gems: nil) }.to raise_error(ArgumentError, /cannot be nil/)
      expect { chat.with_code_execution(false, gems: %w[a]) }.to raise_error(ArgumentError, /does not accept/)
      expect { chat.with_code_execution(gems: %w[a], gem_home: '/g') }.to raise_error(ArgumentError, /not both/)
      expect { chat.with_code_execution(python: %w[a], virtualenv: '/v') }.to raise_error(ArgumentError, /not both/)
      expect { chat.with_code_execution(npm: %w[a], node_modules: '/n') }.to raise_error(ArgumentError, /not both/)
    end

    it 'raises ConfigurationError without a sandbox' do
      plain = RubyLLM.context { |config| config.sandbox = nil }.chat(model: model_for(:openai), provider: :openai)

      expect { plain.with_code_execution }.to raise_error(RubyLLM::ConfigurationError, /config.sandbox/)
    end

    it "runs in the sandbox of the chat's current context" do
      other = FakeSandbox.new
      chat.with_code_execution.with_context(RubyLLM.context { |config| config.sandbox = other })

      run_code('puts 1')

      expect(other.code_runs.size).to eq(1)
      expect(sandbox.code_runs).to be_empty
    end

    it 'raises ConfigurationError when the current context has no sandbox' do
      chat.with_code_execution.with_context(RubyLLM.context { |config| config.sandbox = nil })

      expect { run_code('puts 1') }.to raise_error(RubyLLM::ConfigurationError, /config.sandbox/)
    end

    it 'refuses a tool of the same name' do
      own = Class.new(RubyLLM::Tool) do
        def self.tool_name = 'run_code'
        def execute = 'mine'
      end
      chat.with_tools(own).with_code_execution

      expect { chat.tools }.to raise_error(ArgumentError, /Two tools are named run_code/)
    end
  end

  describe 'the run_code tool' do
    def progress_of(sandbox, code: 'puts 1')
      reported = []
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      tool = chat.with_code_execution.tools[:run_code]
      RubyLLM::Support::ProgressReporter.listen(->(progress) { reported << progress.message }) do
        tool.call(language: 'ruby', code:)
      end
      reported
    end

    it 'reports each line of its output as progress while the code runs' do
      sandbox = FakeSandbox.new(output: ["Downloading\n", "Converting page 1\n", 'Converting page 2'])

      expect(progress_of(sandbox)).to eq(['Downloading', 'Converting page 1', 'Converting page 2'])
      expect(sandbox.code_runs.last[:streamed]).to be(true)
    end

    it 'strips the lines it reports and skips blank ones' do
      sandbox = FakeSandbox.new(output: ["  Done  \n", "\n", "  \t\n"])

      expect(progress_of(sandbox)).to eq(['Done'])
    end

    it 'reports only the start of a long line' do
      sandbox = FakeSandbox.new(output: ["#{'a' * 500}\n"])

      expect(progress_of(sandbox)).to eq(['a' * 200])
    end

    it 'does not stream the output when nothing listens for progress' do
      sandbox = FakeSandbox.new(output: ["Downloading\n"])
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      chat.with_code_execution.tools[:run_code].call(language: 'ruby', code: 'puts 1')

      expect(sandbox.code_runs.last[:streamed]).to be(false)
    end

    it 'lists only the languages the sandbox can run' do
      sandbox = FakeSandbox.new(missing: ['python3'])
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      tool = chat.with_code_execution(languages: %i[ruby python shell]).tools[:run_code]

      expect(tool.languages).to eq(%i[ruby shell])
      expect(tool.parameters_schema.dig('properties', 'language', 'enum')).to eq(%w[ruby shell])
      expect(tool.description).to start_with('Runs Ruby or shell code in a sandbox')
      expect(tool.description).not_to include('Python')
    end

    it 'raises ConfigurationError when the sandbox runs none of the languages' do
      sandbox = FakeSandbox.new(missing: ['python3'])
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      tool = chat.with_code_execution(languages: [:python]).tools[:run_code]

      expect { tool.languages }.to raise_error(RubyLLM::ConfigurationError, /cannot run python/)
    end

    it 'says why the sandbox cannot run a language, in the error and the debug log' do
      sandbox = FakeSandbox.new(missing: ['ruby'])
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      tool = chat.with_code_execution(languages: [:ruby]).tools[:run_code]
      logged = []
      allow(RubyLLM.logger).to receive(:debug) { |*, &message| logged << message&.call }

      expect { tool.languages }
        .to raise_error(RubyLLM::ConfigurationError, 'The sandbox cannot run ruby: ruby: not found')
      expect(logged).to include('Code execution cannot run Ruby: ruby: not found')
    end

    it 'says how a language check ended when it printed nothing' do
      sandbox = FakeSandbox.new { |run| FakeSandbox.result(exit_code: -1) if run }
      allow(sandbox).to receive(:check?).and_return(false)
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      tool = chat.with_code_execution(languages: %i[ruby shell]).tools[:run_code]

      expect { tool.languages }.to raise_error(
        RubyLLM::ConfigurationError,
        'The sandbox cannot run ruby: the check exited with -1; shell: the check exited with -1'
      )
    end

    it 'says when a language check ran out of time' do
      sandbox = FakeSandbox.new { |run| FakeSandbox.result(timed_out: true, exit_code: 0) if run }
      allow(sandbox).to receive(:check?).and_return(false)
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      tool = chat.with_code_execution(languages: [:ruby]).tools[:run_code]

      expect { tool.languages }
        .to raise_error(RubyLLM::ConfigurationError, 'The sandbox cannot run ruby: the check timed out')
    end

    it "lets the code and the language checks load the libraries Ruby's extensions link" do
      sandbox = FakeSandbox.new
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      chat.with_code_execution.tools[:run_code].call(language: 'ruby', code: 'puts 1')
      libraries = RubyLLM::CodeExecution::RubyInstallation.current.libraries

      expect(sandbox.runs.map { |run| run[:libraries] }.uniq).to eq([libraries])
      expect(libraries).to include(RbConfig.ruby)
    end

    it 'checks what a sandbox can run once, however many chats use it' do
      chats = Array.new(2) { context.chat(model: model_for(:openai), provider: :openai).with_code_execution }

      chats.each { |chat| chat.tools[:run_code].languages }

      expect(sandbox.runs.size).to eq(2)
    end

    it 'checks a sandbox Proc once, when it builds a new sandbox each call' do
      built = []
      tool = chat.with_code_execution(sandbox: -> { FakeSandbox.new.tap { |one| built << one } }).tools[:run_code]

      3.times { tool.languages }

      expect(built.sum { |one| one.runs.size }).to eq(2)
      expect(tool.instance_variable_get(:@languages).size).to eq(1)
    end

    it 'checks a sandbox a Proc names as its class, shared by every chat' do
      checks = 0
      stub_const('NamedSandbox', Class.new(FakeSandbox) do
        define_method(:run) do |*command, **options, &block|
          checks += 1
          super(*command, **options, &block)
        end
      end)

      2.times { chat.with_code_execution(sandbox: -> { 'NamedSandbox' }).tools[:run_code].languages }

      expect(checks).to eq(2)
    end

    it 'checks the sandbox it keys the answer under, when a Proc changes its answer' do
      able = Class.new(FakeSandbox)
      unable = Class.new(FakeSandbox) { define_method(:initialize) { super(missing: %w[ruby sh]) } }
      answers = [able, unable]
      tool = chat.with_code_execution(sandbox: -> { answers.shift }).tools[:run_code]
      answers.replace([able, unable])

      expect(tool.languages).to eq(%i[ruby shell])
    end

    it 'checks each sandbox class a Proc returns' do
      current = FakeSandbox
      tool = chat.with_code_execution(sandbox: -> { current }).tools[:run_code]

      tool.languages
      current = Class.new(FakeSandbox)

      expect(tool.languages).to eq(%i[ruby shell])
      expect(tool.instance_variable_get(:@languages).size).to eq(2)
    end

    it 'lets go of a sandbox once nothing else uses it' do
      skip 'JRuby turns off ObjectSpace.each_object' unless RUBY_ENGINE == 'ruby'

      sandbox_class = Class.new(FakeSandbox)
      Thread.new do
        10.times { chat.with_code_execution(sandbox: sandbox_class.new).tools[:run_code].languages }
        chat.with_code_execution(false)
      end.join
      GC.start

      expect(ObjectSpace.each_object(sandbox_class).count).to be < 10
    end

    it "describes the sandbox's timeout and network, and the declared packages" do
      online = FakeSandbox.new(timeout: 30, network: { allow: ['pypi.org'] })
      tool = chat.with_code_execution(sandbox: online, gems: %w[prawn], python: %w[pandas]).tools[:run_code]

      expect(tool.description).to include('Stops after 30 seconds.')
      expect(tool.description).to include('Can reach only pypi.org.')
      expect(tool.description).to include("Ruby #{RUBY_VERSION} has these gems: prawn.")
      expect(tool.description).to include('Python has these packages: pandas.')
      expect(chat.with_code_execution(sandbox: FakeSandbox.new(network: true)).tools[:run_code].description)
        .to include('Can reach the network.')
      expect(chat.with_code_execution.tools[:run_code].description).to include('No network access.')
    end

    it 'runs the code in a fresh run directory with only the Ruby installation readable' do
      sandbox = FakeSandbox.new(timeout: 12)
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      result = chat.with_code_execution.tools[:run_code].call(language: 'ruby', code: 'puts 1 + 1')
      run = sandbox.code_runs.last

      expect(report(result)).to eq('exit_code' => 0, 'stdout' => '', 'stderr' => '')
      expect(run[:command]).to eq(['ruby', File.join(File.dirname(run[:directory]), 'source', 'main.rb')])
      expect(run[:readable]).to include(RbConfig::CONFIG['prefix'])
      expect(run[:readable]).not_to include(Dir.pwd)
      expect(run[:denied]).to eq(RubyLLM::CodeExecution::RubyInstallation.current.denied)
      scratch = File.dirname(run[:directory])
      expect(run[:writable]).to eq([run[:directory], File.join(scratch, 'home'), File.join(scratch, 'tmp')])
      expect(run[:network]).to be_nil
      expect(run[:timeout]).to eq(12)
      expect(run[:env]).to include('HOME' => File.join(scratch, 'home'), 'TMPDIR' => File.join(scratch, 'tmp'),
                                   'XDG_CACHE_HOME' => File.join(scratch, 'home', '.cache'))
      expect(run[:env].keys).to contain_exactly('PATH', 'HOME', 'XDG_CACHE_HOME', 'TMPDIR', 'LANG', 'RUN_DIR')
      expect(run[:env]['RUN_DIR']).to eq(run[:directory])
      expect(run[:env]['PATH']).to start_with(RbConfig::CONFIG['bindir'])
      expect(File.exist?(run[:directory])).to be(false)
    end

    it 'writes the source to a file for each language' do
      sources = []
      sandbox = FakeSandbox.new do |run|
        sources << File.read(run[:command].last) if run[:command].last.to_s.include?('main.')
        FakeSandbox.result
      end
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      chat.with_code_execution(languages: %i[ruby python shell])

      chat.tools[:run_code].call(language: 'python', code: 'print(1)')
      chat.tools[:run_code].call(language: 'shell', code: 'echo 1')

      expect(sandbox.code_runs.map { |run| run[:command].first }).to eq(%w[python3 sh])
      expect(sandbox.code_runs.map { |run| File.basename(run[:command].last) }).to eq(%w[main.py main.sh])
      expect(sources).to eq(['print(1)', 'echo 1'])
    end

    it 'stops runs after two minutes when the sandbox sets no timeout' do
      chat.with_code_execution
      run_code('puts 1')

      expect(sandbox.code_runs.last[:timeout]).to eq(120)
    end

    it 'reports a run whose sandbox result names no blocked hosts' do
      plain = Struct.new(:stdout, :stderr, :exit_code) { def timed_out? = false }
      sandbox = FakeSandbox.new { plain.new('hi', '', 0) }
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)

      report = JSON.parse(chat.with_code_execution.tools[:run_code].call(language: 'shell', code: 'echo hi'))

      expect(report).to eq('exit_code' => 0, 'stdout' => 'hi', 'stderr' => '')
    end

    it 'emits code_execution.ruby_llm for each run' do
      events = []
      instrumenter = Object.new
      instrumenter.define_singleton_method(:instrument) do |name, payload, &block|
        result = block&.call(payload)
        events << [name, payload.dup]
        result
      end
      sandbox = FakeSandbox.new do |run|
        File.write(File.join(run[:directory], 'out.txt'), 'x')
        FakeSandbox.result(exit_code: 3, blocked: ['evil.example:443'])
      end
      chat = RubyLLM.context do |config|
        config.sandbox = sandbox
        config.instrumenter = instrumenter
      end.chat(model: model_for(:openai), provider: :openai)
      chat.with_code_execution.tools[:run_code].call(language: 'shell', code: 'exit 3')

      name, payload = events.find { |event| event.first == 'code_execution.ruby_llm' }
      expect(name).to eq('code_execution.ruby_llm')
      expect(payload).to include(chat:, tool_name: 'run_code', language: :shell, sandbox: nil, timeout: 120,
                                 network: false,
                                 exit_code: 3, timed_out: false, blocked_hosts: ['evil.example:443'],
                                 files: ['out.txt'])
      expect(payload[:duration]).to be_a(Float)
    end

    it 'names the tool call a run answers in code_execution.ruby_llm' do
      payloads = []
      instrumenter = Object.new
      instrumenter.define_singleton_method(:instrument) do |name, payload, &block|
        result = block&.call(payload)
        payloads << payload.dup if name == 'code_execution.ruby_llm'
        result
      end
      chat = RubyLLM.context do |config|
        config.sandbox = FakeSandbox.new { FakeSandbox.result }
        config.instrumenter = instrumenter
      end.chat(model: model_for(:openai), provider: :openai)
      tool_call = RubyLLM::ToolCall.new(id: 'call_42', name: 'run_code', arguments: {})

      chat.with_code_execution.tools[:run_code].call(language: 'shell', code: 'true', tool_call:)

      expect(payloads.sole).to include(tool_call_id: 'call_42')
    end

    it 'links mounted directories at fixed paths in the working directory' do
      Dir.mktmpdir do |skill|
        seen = nil
        sandbox = FakeSandbox.new do |run|
          link = File.join(run[:directory], 'skills', 'reports')
          seen = [File.symlink?(link), File.readlink(link), run[:readable].include?(skill)]
          FakeSandbox.result
        end
        tool = RubyLLM::CodeExecution.new(sandbox:, skills: -> { { 'skills/reports' => skill } })

        _, *files = Array(tool.call(language: 'ruby', code: 'x'))

        expect(seen).to eq([true, skill, true])
        expect(files).to be_empty
      end
    end

    it 'mounts directories read-only at the paths it is given' do
      Dir.mktmpdir do |templates|
        seen = nil
        sandbox = FakeSandbox.new do |run|
          link = File.join(run[:directory], 'templates', 'office')
          seen = [File.readlink(link), run[:readable].include?(File.realpath(templates)),
                  run[:writable].include?(File.realpath(templates))]
          FakeSandbox.result
        end
        chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
        chat.with_code_execution(mounts: { 'templates/office' => Pathname(templates) })

        _, *files = Array(chat.tools[:run_code].call(language: 'ruby', code: 'x'))

        expect(seen).to eq([File.realpath(templates), true, false])
        expect(files).to be_empty
        expect(chat.tools[:run_code].description)
          .to include('These folders are available read-only: ./templates/office.')
      end
    end

    it 'resolves a mounts Proc before each run' do
      Dir.mktmpdir do |first|
        Dir.mktmpdir do |second|
          current = first
          links = []
          sandbox = FakeSandbox.new do |run|
            links << File.readlink(File.join(run[:directory], 'templates'))
            FakeSandbox.result
          end
          chat = RubyLLM.context { |config| config.sandbox = sandbox }
                        .chat(model: model_for(:openai), provider: :openai)
          chat.with_code_execution(mounts: -> { { 'templates' => current } })

          chat.tools[:run_code].call(language: 'ruby', code: 'x')
          current = second
          chat.tools[:run_code].call(language: 'ruby', code: 'x')

          expect(links).to eq([File.realpath(first), File.realpath(second)])
        end
      end
    end

    it 'leaves mounts out of the description when there are none' do
      chat.with_code_execution(mounts: -> { {} })

      expect(chat.tools[:run_code].description).not_to include('read-only:')
    end

    it 'refuses mounts that are not directories or that take a reserved path' do
      expect { chat.with_code_execution(mounts: ['templates']) }.to raise_error(ArgumentError, /Hash or a Proc/)
      expect { chat.with_code_execution(mounts: { '/abs' => Dir.pwd }) }.to raise_error(ArgumentError, /not a path/)
      expect { chat.with_code_execution(mounts: { 'a/../b' => Dir.pwd }) }.to raise_error(ArgumentError, /not a path/)
      expect { chat.with_code_execution(mounts: { 'attachments' => Dir.pwd }) }
        .to raise_error(ArgumentError, /not a path/)
      expect { chat.with_code_execution(mounts: { 'skills/x' => Dir.pwd }) }.to raise_error(ArgumentError, /reserved/)

      chat.with_code_execution(mounts: -> { { 'templates' => File.join(Dir.pwd, 'missing') } })
      expect { run_code('puts 1') }.to raise_error(ArgumentError, /is not a directory/)
    end

    it 'refuses mounts outside the working directory' do
      tool = RubyLLM::CodeExecution.new(sandbox:, mounts: -> { { '../escape' => Dir.pwd } })

      expect { tool.call(language: 'ruby', code: 'x') }.to raise_error(ArgumentError, /not a path inside/)
    end

    it 'refuses mounts that share a path or sit inside one another, before linking any' do
      Dir.mktmpdir do |outer|
        Dir.mktmpdir do |inner|
          [{ 'docs' => outer, 'docs/api' => inner }, { 'docs/api' => inner, 'docs' => outer },
           { 'docs' => outer, 'docs/' => inner }].each do |mounts|
            expect { chat.with_code_execution(mounts:) }.to raise_error(ArgumentError, /overlap/)
          end

          chat.with_code_execution(mounts: -> { { 'docs' => outer, 'docs/api' => inner } })
          expect { run_code('puts 1') }.to raise_error(ArgumentError, %r{"docs" and "docs/api" overlap})
          expect(Dir.children(outer)).to be_empty
        end
      end
    end

    it 'mounts sibling paths that only share a folder or a prefix' do
      Dir.mktmpdir do |first|
        Dir.mktmpdir do |second|
          names = ['docs', 'docs_v2', "docs\n2026", 'shared/a', 'shared/b']
          directories = [first, second, first, first, second]
          links = nil
          sandbox = FakeSandbox.new do |run|
            links = names.map { |path| File.readlink(File.join(run[:directory], path)) }
            FakeSandbox.result
          end
          mounts = names.zip(directories).to_h
          expect { chat.with_code_execution(mounts:) }.not_to raise_error

          RubyLLM::CodeExecution.new(sandbox:, mounts:).call(language: 'ruby', code: 'x')

          expect(links).to eq(directories.map { |path| File.realpath(path) })
        end
      end
    end

    it 'runs JavaScript with node and finds the npm packages next to the script' do
      Dir.mktmpdir do |project|
        node_modules = File.join(project, 'node_modules')
        FileUtils.mkdir_p(node_modules)
        seen = nil
        sandbox = FakeSandbox.new do |run|
          script = run[:command].last
          seen = [run[:command].first, File.basename(script),
                  File.readlink(File.join(File.dirname(script), 'node_modules')), run[:readable].include?(node_modules)]
          FakeSandbox.result
        end
        chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
        tool = chat.with_code_execution(node_modules:).tools[:run_code]

        tool.call(language: 'javascript', code: 'console.log(1)')

        expect(seen).to eq(['node', 'main.js', node_modules, true])
        expect(tool.parameters_schema.dig('properties', 'language', 'enum')).to eq(%w[ruby javascript shell])
      end
    end

    it 'takes only the program when one language is allowed, and runs it in that language' do
      sandbox = FakeSandbox.new
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      tool = chat.with_code_execution(languages: [:shell]).tools[:run_code]

      tool.call(code: 'echo hi')

      expect(tool.parameters_schema['properties'].keys).to eq(%w[code])
      expect(tool.parameters_schema['required']).to eq(%w[code])
      expect(File.basename(sandbox.code_runs.last[:command].last)).to eq('main.sh')
    end

    it 'asks for the language when several are allowed and the call names none' do
      chat.with_code_execution(languages: %i[ruby shell])

      expect(chat.tools[:run_code].call(code: 'puts 1')).to eq(error: 'Say which language the code is in: ruby, shell')
      expect(chat.tools[:run_code].parameters_schema['required']).to include('language', 'code')
    end

    it 'refuses a language it was not given' do
      chat.with_code_execution(languages: [:ruby])

      expect(run_code('echo hi', language: 'shell')).to eq(error: 'Unsupported language shell. Use one of: ruby')
    end

    it 'returns the files the code writes as attachments' do
      png = File.binread(fixture_png)
      chat = RubyLLM.context { |config| config.sandbox = writing('chart.png' => png, 'data/out.csv' => "a,b\n1,2\n") }
                    .chat(model: model_for(:openai), provider: :openai).with_code_execution
      text, *files = chat.tools[:run_code].call(language: 'ruby', code: 'plot')

      expect(JSON.parse(text)['files']).to eq(%w[chart.png data/out.csv])
      expect(files.map(&:filename)).to eq(%w[chart.png data/out.csv])
      expect(files.first.mime_type).to eq('image/png')
      expect(files.first.content).to eq(png)
      expect(files.last.content).to eq("a,b\n1,2\n")
    end

    it 'returns only the report when the code writes no files' do
      chat.with_code_execution

      expect(run_code('puts 1')).to be_a(String)
    end

    it 'keeps returned files in tempfiles, not in memory, once the run ends' do
      chat = RubyLLM.context { |config| config.sandbox = writing('a.bin' => 'first', 'b.bin' => 'second') }
                    .chat(model: model_for(:openai), provider: :openai).with_code_execution
      _, *files = chat.tools[:run_code].call(language: 'ruby', code: 'write')

      expect(files.map(&:source)).to all(be_a(Tempfile))
      expect(files.map { |file| File.basename(file.source.path) }).to all(start_with('ruby_llm-output-'))
      expect(files.map(&:mime_type)).to all(eq('application/octet-stream'))
      expect(files.map { |file| file.instance_variable_get(:@content) }).to all(be_nil)
      expect(files.map(&:content)).to eq(%w[first second])
    end

    it 'leaves out symlinks, hidden files, and caches' do
      sandbox = FakeSandbox.new do |run|
        File.symlink('/etc/hostname', File.join(run[:directory], 'leak.txt'))
        FileUtils.mkdir_p(File.join(run[:directory], '__pycache__'))
        File.write(File.join(run[:directory], '__pycache__', 'x.pyc'), 'x')
        File.write(File.join(run[:directory], '.secret'), 'x')
        File.write(File.join(run[:directory], 'kept.txt'), 'kept')
        FakeSandbox.result
      end
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      _, *files = chat.with_code_execution.tools[:run_code].call(language: 'ruby', code: 'x')

      expect(files.map(&:filename)).to eq(['kept.txt'])
    end

    it 'skips what it cannot read and still removes the run directory' do
      skip 'root reads and removes files whatever their permissions' if Process.uid.zero?

      directory = nil
      sandbox = FakeSandbox.new do |run|
        directory = run[:directory]
        %w[locked sealed].each { |name| FileUtils.mkdir_p(File.join(directory, name)) }
        %w[locked/kept.txt sealed/lost.txt secret.txt].each { |name| File.write(File.join(directory, name), 'x') }
        { 'secret.txt' => 0o000, 'locked' => 0o555, 'sealed' => 0o000 }.each do |name, mode|
          File.chmod(mode, File.join(directory, name))
        end
        FakeSandbox.result
      end
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      text, *files = chat.with_code_execution.tools[:run_code].call(language: 'ruby', code: 'x')

      expect(files.map(&:filename)).to eq(['locked/kept.txt'])
      expect(JSON.parse(text)['skipped_files']).to eq(['sealed (unreadable)', 'secret.txt (unreadable)'])
      expect(File.exist?(File.dirname(directory))).to be(false)
    end

    it 'caps the number and size of returned files' do
      stub_const('RubyLLM::CodeExecution::MAX_FILES', 2)
      files = { 'a.txt' => 'a', 'b.txt' => 'b', 'big.txt' => 'x' * 11, 'c.txt' => 'c' }
      chat = RubyLLM.context do |config|
        config.sandbox = writing(files)
        config.code_execution_max_file_size = 10
      end.chat(model: model_for(:openai), provider: :openai).with_code_execution
      text, *returned = chat.tools[:run_code].call(language: 'ruby', code: 'x')

      expect(returned.map(&:filename)).to eq(%w[a.txt b.txt])
      expect(JSON.parse(text)['skipped_files']).to eq(['big.txt (larger than 10 bytes)', 'c.txt (more than 2 files)'])
    end

    it 'names 50 of the files it leaves out and counts the rest' do
      files = (10...82).to_h { |number| ["#{number}.txt", 'x'] }
      chat = RubyLLM.context { |config| config.sandbox = writing(files) }.chat(model: model_for(:openai),
                                                                               provider: :openai)
      text, = chat.with_code_execution.tools[:run_code].call(language: 'ruby', code: 'x')

      expect(JSON.parse(text)['skipped_files']).to have_attributes(size: 51, first: '20.txt (more than 10 files)',
                                                                   last: '12 more files')
    end

    it 'copies the conversation files in read-only' do
      seen = nil
      sandbox = FakeSandbox.new do |run|
        inputs = File.join(run[:directory], 'attachments')
        seen = Dir.children(inputs).sort.to_h { |name| [name, File.binread(File.join(inputs, name))] }
        expect(run[:readable]).to include(File.readlink(inputs))
        FakeSandbox.result
      end
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      chat.with_code_execution
      chat.add_message(role: :user, content: 'Look', attachments: [fixture_png])
      chat.add_message(role: :user, content: 'Data',
                       attachments: [RubyLLM::Attachment.new(StringIO.new('1,2'), filename: '../../data.csv')])

      chat.tools[:run_code].call(language: 'ruby', code: 'x')

      expect(seen.keys).to eq(%w[data.csv ruby.png])
      expect(seen['data.csv']).to eq('1,2')
    end

    it 'copies in a page attached by its root URL' do
      stub_request(:get, 'https://example.com/').to_return(body: '<html>', headers: { 'Content-Type' => 'text/html' })
      seen = nil
      sandbox = FakeSandbox.new do |run|
        seen = File.read(File.join(run[:directory], 'attachments', 'file'))
        FakeSandbox.result
      end
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      chat.with_code_execution.add_message(role: :user, content: 'Read it',
                                           attachments: [RubyLLM::Attachment.new('https://example.com/')])

      chat.tools[:run_code].call(language: 'ruby', code: 'x')

      expect(seen).to eq('<html>')
    end

    it 'copies returned files in at the paths they were written to' do
      seen = nil
      sandbox = FakeSandbox.new do |run|
        inputs = File.join(run[:directory], 'attachments')
        seen = Dir.glob('**/*', base: inputs).select { |name| File.file?(File.join(inputs, name)) }
                  .sort.to_h { |name| [name, File.read(File.join(inputs, name))] }
        FakeSandbox.result
      end
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      chat.with_code_execution
      returned = { 'out/a.txt' => 'first', 'other/a.txt' => 'second', 'report.zip' => 'PK' }.map do |name, content|
        RubyLLM::Attachment.new(StringIO.new(content), filename: name)
      end
      chat.add_message(role: :tool, content: '{}', attachments: returned, tool_call_id: 'call_1')

      chat.tools[:run_code].call(language: 'ruby', code: 'x')

      expect(seen).to eq('other/a.txt' => 'second', 'out/a.txt' => 'first', 'report.zip' => 'PK')
      expect(RubyLLM::CodeExecution.describe(returned.first).content).to include('read it at attachments/out/a.txt.')
    end

    it 'lets a later returned file replace a file or directory in its way' do
      seen = nil
      sandbox = FakeSandbox.new do |run|
        inputs = File.join(run[:directory], 'attachments')
        seen = Dir.glob('**/*', base: inputs).select { |name| File.file?(File.join(inputs, name)) }.sort
        FakeSandbox.result
      end
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      chat.with_code_execution
      %w[out out/a.txt data/b.txt data].each_with_index do |name, index|
        chat.add_message(role: :tool, content: '{}', tool_call_id: "call_#{index}",
                         attachments: [RubyLLM::Attachment.new(StringIO.new('x'), filename: name)])
      end

      chat.tools[:run_code].call(language: 'ruby', code: 'x')

      expect(seen).to eq(%w[data out/a.txt])
    end

    it 'reports a timeout' do
      sandbox = FakeSandbox.new { FakeSandbox.result(exit_code: nil, timed_out: true, stdout: 'partial') }
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      result = chat.with_code_execution.tools[:run_code].call(language: 'ruby', code: 'sleep')

      expect(report(result)).to eq('stdout' => 'partial', 'stderr' => '',
                                   'error' => 'The code ran past its time limit and was stopped')
    end

    it 'reports a limit the code used up, and the CPU time it used' do
      events = []
      instrumenter = Object.new
      instrumenter.define_singleton_method(:instrument) do |name, payload, &block|
        result = block&.call(payload)
        events << payload.dup if name == 'code_execution.ruby_llm'
        result
      end
      sandbox = FakeSandbox.new { FakeSandbox.result(exit_code: nil, cpu_time: 2.01, limit_exceeded: :cpu_time) }
      chat = RubyLLM.context do |config|
        config.sandbox = sandbox
        config.instrumenter = instrumenter
      end.chat(model: model_for(:openai), provider: :openai)
      result = chat.with_code_execution.tools[:run_code].call(language: 'ruby', code: 'loop {}')

      expect(report(result)['error']).to eq('The code used up its CPU time and was stopped')
      expect(events.sole).to include(cpu_time: 2.01, limit_exceeded: :cpu_time)
    end

    it "describes the sandbox's resource limits" do
      limited = FakeSandbox.new(limits: { cpu_time: 120, memory: 2 * (1024**3) })
      tool = chat.with_code_execution(sandbox: limited).tools[:run_code]

      expect(tool.description).to include('Each process may use 120 seconds of CPU time and 2048 MB of memory.')
    end

    it 'describes a limit of one second and of processes' do
      limited = FakeSandbox.new(limits: { cpu_time: 1, processes: 4 })
      tool = chat.with_code_execution(sandbox: limited).tools[:run_code]

      expect(tool.description).to include('Each process may use 1 second of CPU time and 4 processes at once.')
    end

    it 'runs code without a chat calling it' do
      expect(chat.with_code_execution.tools[:run_code].execute(code: '1', language: 'ruby')).not_to be_nil
    end

    it 'reports blocked hosts' do
      sandbox = FakeSandbox.new { FakeSandbox.result(exit_code: 1, blocked: ['evil.example:443']) }
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      result = chat.with_code_execution.tools[:run_code].call(language: 'ruby', code: 'x')

      expect(report(result)['blocked_hosts']).to eq(['evil.example:443'])
    end

    it 'keeps the start and end of long output' do
      stub_const('RubyLLM::CodeExecution::MAX_OUTPUT', 10)
      sandbox = FakeSandbox.new { FakeSandbox.result(stdout: "abcde#{'x' * 100}vwxyz", stderr: "\xFF".b) }
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      output = report(chat.with_code_execution.tools[:run_code].call(language: 'ruby', code: 'x'))

      expect(output['stdout']).to eq("abcde\n[100 characters omitted]\nvwxyz")
      expect(output['stderr']).to eq([0xFFFD].pack('U'))
    end

    it 'keeps &, < and > in the output as the code printed them' do
      sandbox = FakeSandbox.new { FakeSandbox.result(stdout: '<b>Tom & Jerry</b>') }
      chat = RubyLLM.context { |config| config.sandbox = sandbox }.chat(model: model_for(:openai), provider: :openai)
      result = chat.with_code_execution.tools[:run_code].call(language: 'ruby', code: 'x')

      expect(Array(result).first).to include('"stdout":"<b>Tom & Jerry</b>"')
    end
  end

  describe 'the conversation loop' do
    it 'attaches the files to the tool result and shows the model only what it can read' do
      png = File.binread(fixture_png)
      chat = RubyLLM.context { |config| config.sandbox = writing('chart.png' => png, 'report.zip' => 'PK') }
                    .chat(model: model_for(:anthropic), provider: :anthropic).with_code_execution
      call = tool_call(code: 'plot')
      allow(chat.provider).to receive(:complete).and_return(
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call }),
        RubyLLM::Message.new(role: :assistant, content: 'Here is your chart.')
      )

      chat.ask('Plot it')
      result = chat.messages.find(&:tool_result?)
      rendered = chat.render[:messages].find { |message| message[:content].to_json.include?('tool_result') }

      expect(result.attachments.map(&:filename)).to eq(%w[chart.png report.zip])
      expect(rendered[:content].first[:content].map { |block| block[:type] }).to eq(%w[text image text])
      expect(rendered.to_json).to include('report.zip (application/zip, 2 bytes) is not shown here')
      expect(rendered.to_json).to include('attachments/report.zip')
    end

    it 'describes large text files instead of sending them to the model' do
      stub_const('RubyLLM::CodeExecution::MAX_MODEL_TEXT', 4)
      chat = RubyLLM.context { |config| config.sandbox = writing('rows.csv' => "a,b\n1,2\n") }
                    .chat(model: model_for(:anthropic), provider: :anthropic).with_code_execution
      call = tool_call(code: 'x')
      chat.add_message(role: :user, content: 'Go')
      chat.add_message(role: :assistant, content: '', tool_calls: { call.id => call })
      text, *files = chat.tools[:run_code].call(language: 'ruby', code: 'x')
      chat.add_message(role: :tool, content: text, attachments: files, tool_call_id: call.id)

      expect(chat.render.to_json).to include('rows.csv (text/csv, 8 bytes) is not shown here')
      expect(chat.render.to_json).not_to include('1,2')
    end

    it 'describes uploads the provider cannot read so code can open them' do
      chat.with_code_execution
      chat.add_message(role: :user, content: 'Unzip this',
                       attachments: [RubyLLM::Attachment.new(StringIO.new('PK'), filename: 'archive.zip')])

      expect(chat.render.to_json).to include('archive.zip (application/zip, 2 bytes) is not shown here')
    end

    it 'keeps the unsupported attachment error without code execution' do
      chat.add_message(role: :user, content: 'Unzip this',
                       attachments: [RubyLLM::Attachment.new(StringIO.new('PK'), filename: 'archive.zip')])

      expect { chat.render }.to raise_error(RubyLLM::UnsupportedAttachmentError)
    end
  end

  describe 'running code locally', :live do
    %i[openai anthropic].each do |provider|
      model = model_for(provider)

      it "#{provider}/#{model} runs code and returns the file it writes" do
        skip 'mxc cannot start a sandbox on this machine' unless SandboxBackend.supported?

        chat = RubyLLM.context { |config| config.sandbox = MXC::Sandbox }
                      .chat(model:, provider:).with_code_execution(languages: [:ruby])
        response = chat.ask 'Use run_code once to compute the sum of the squares of 1 to 100, and write ' \
                            'squares.csv with the columns n and square for n from 1 to 10. Then tell me the sum.'
        result = chat.messages.find(&:tool_result?)

        expect(response.content).to include('338350').or include('338,350')
        expect(result.attachments.map(&:filename)).to include('squares.csv')
        expect(result.attachments.find { |file| file.filename == 'squares.csv' }.content).to include('10,100')
      end
    end
  end
end
