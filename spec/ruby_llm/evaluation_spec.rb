# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Evaluation do
  include_context 'with configured RubyLLM'

  let(:cases) do
    [RubyLLM::Evaluation::Case.new(name: 'greeting', inputs: 'hello', expected_output: 'HELLO')]
  end
  let(:evaluation) do
    Class.new(described_class) do
      evaluator false

      def perform(input)
        input.upcase
      end

      def assertions
        assert_equal expected_output, output
        refute_empty output
      end
    end
  end

  it 'runs ordinary assertions without calling a model' do
    report = evaluation.run(dataset: cases)

    expect(report).to be_passed
    expect(report.first.output).to eq('HELLO')
    expect(report.first.result).to eq('HELLO')
    expect(report.first.assertion_count).to be >= 3
    expect(report.pass_rate).to eq(1.0)
    expect(report.to_s).to include('greeting [1]: passed')
  end

  it 'records failed assertions and continues to later cases' do
    cases << RubyLLM::Evaluation::Case.new(name: 'bad', inputs: 'wrong', expected_output: 'RIGHT')
    report = evaluation.run(dataset: cases)

    expect(report.map(&:status)).to eq(%i[passed failed])
    expect(report.trials.last.assertion_failure).to be_a(Minitest::Assertion)
    expect(report.pass_rate).to eq(0.5)
    expect(report).not_to be_passed
    expect(report.to_s).to include('RIGHT', 'WRONG')
  end

  it 'materializes finite lazy datasets once during discovery' do
    rows = [cases.first, { 'name' => 'second', 'inputs' => 'bye' }]
    visited = []
    evaluation.dataset { rows.lazy.map { |row| row.tap { visited << row } } }

    discovered = evaluation.cases
    expect(discovered.map(&:name)).to eq(%w[greeting second])
    expect(discovered.first).to equal(cases.first)
    expect(visited).to eq(rows)
    expect(evaluation.cases(only: 'second').map(&:name)).to eq(['second'])
  end

  it 'validates empty and duplicate names in finite lazy datasets' do
    expect { evaluation.cases(dataset: [].lazy) }.to raise_error(ArgumentError, /cannot be empty/)
    expect { evaluation.cases(dataset: (cases * 2).lazy) }.to raise_error(ArgumentError, /must be unique/)
  end

  it 'lists and selects named cases without executing the application during discovery' do
    cases << RubyLLM::Evaluation::Case.new(name: 'second', inputs: 'bye', expected_output: 'BYE')
    expect(evaluation.cases(dataset: cases, only: 'second')).to eq([cases.last])
    report = evaluation.run(dataset: cases, only: 'second')

    expect(report.map { |trial| trial.test_case.name }).to eq(['second'])
    expect(report).to be_passed
    expect { evaluation.run(dataset: cases, only: 'typo') }.to raise_error(ArgumentError, /Unknown evaluation cases/)
    expect { evaluation.run(dataset: cases, only: []) }.to raise_error(ArgumentError, /Unknown evaluation cases/)
  end

  it 'isolates input mutations and instance state across cases and repetitions' do
    evaluation = Class.new(described_class) do
      evaluator false

      def perform(input)
        @counter = @counter.to_i + 1
        input << @counter
      end

      def assertions
        assert_equal [1], output
      end
    end
    original = RubyLLM::Evaluation::Case.new(name: 'mutable', inputs: [])
    report = evaluation.run(dataset: [original], repetitions: 3)

    expect(report.map(&:output)).to eq([[1], [1], [1]])
    expect(report.map(&:repetition)).to eq([1, 2, 3])
    expect(original.inputs).to eq([])
  end

  it 'records task errors and runs teardown' do
    cleanups = []
    evaluation.define_method(:perform) { |_input| raise 'task failed' }
    evaluation.define_method(:teardown) { cleanups << true }
    report = evaluation.run(dataset: cases, repetitions: 2)

    expect(report.map(&:status)).to eq(%i[error error])
    expect(report.first.error.message).to eq('task failed')
    expect(cleanups).to eq([true, true])
    expect(report.pass_rate).to eq(0.0)
  end

  it 'records cleanup errors without discarding the trial' do
    evaluation.define_method(:teardown) { raise 'cleanup failed' }
    report = evaluation.run(dataset: cases)

    expect(report.first.status).to eq(:error)
    expect(report.first.error.message).to eq('cleanup failed')
  end

  it 'records teardown assertion failures without aborting later cases' do
    cases << RubyLLM::Evaluation::Case.new(name: 'second', inputs: 'bye', expected_output: 'BYE')
    cleanups = []
    evaluation.define_method(:teardown) do
      cleanups << input
      assert(false, 'cleanup assertion') if input == 'hello'
    end

    report = evaluation.run(dataset: cases)

    expect(report.map(&:status)).to eq(%i[failed passed])
    expect(report.first.assertion_failure).to be_a(Minitest::Assertion)
    expect(report.first.assertion_failure.message).to eq('cleanup assertion')
    expect(report.first.assertion_count).to be >= 4
    expect(cleanups).to eq(%w[hello bye])
  end

  it 'preserves earlier assertion and task failures when teardown asserts' do
    evaluation.define_method(:assertions) { assert(false, 'primary assertion') }
    evaluation.define_method(:teardown) { assert(false, 'cleanup assertion') }
    report = evaluation.run(dataset: cases)

    expect(report.first.status).to eq(:failed)
    expect(report.first.assertion_failure.message).to eq('primary assertion')

    evaluation.define_method(:perform) { |_input| raise 'task failed' }
    error_report = evaluation.run(dataset: cases)

    expect(error_report.first.status).to eq(:error)
    expect(error_report.first.error.message).to eq('task failed')
  end

  it 'lets non-assertion Exception subclasses escape teardown' do
    fatal = Class.new(ScriptError)
    evaluation.define_method(:teardown) { raise fatal, 'stop now' }

    expect { evaluation.run(dataset: cases) }.to raise_error(fatal, 'stop now')
  end

  it 'does not pass a case that assessed nothing' do
    evaluation.define_method(:assertions) { nil }

    expect(evaluation.run(dataset: cases).first.status).to eq(:measured)
  end

  it 'inherits criteria and adapters without modifying the parent' do
    evaluation.evaluation(:correct, 'Correct answer')
    child = Class.new(evaluation)
    child.evaluation(:correct, 'A more specific criterion')
    child.evaluation(:short, 'Short answer')
    child.adapt(Struct, &:to_h)

    expect(evaluation.definitions.keys).to eq([:correct])
    expect(evaluation.definitions[:correct][:instructions]).to eq('Correct answer')
    expect(evaluation.adapters).to be_empty
    expect { child.evaluation(:short, 'Duplicate') }.to raise_error(ArgumentError, /Duplicate/)
  end

  it 'rejects invalid runs and incomplete definitions before executing' do
    expect { evaluation.run(dataset: [], repetitions: 0) }.to raise_error(ArgumentError, /Repetitions/)
    expect { evaluation.run(dataset: []) }.to raise_error(ArgumentError, /empty/)
    expect { evaluation.run(dataset: cases * 2) }.to raise_error(ArgumentError, /unique/)
    evaluation.evaluation(:correct)
    evaluation.evaluator(model: model_for(:openai))
    expect { evaluation.run(dataset: cases) }.to raise_error(ArgumentError, /Missing instructions/)
  end

  it 'discovers YAML by class name under app/evals and rejects ambiguous matches' do
    Dir.mktmpdir do |directory|
      allow(RubyLLM::Prompt).to receive(:root).and_return(Pathname.new(directory).join('app/prompts'))
      root = File.join(directory, 'app/evals')
      FileUtils.mkdir_p(root)
      stub_const('GreetingEvaluation', evaluation)
      File.write(File.join(root, 'greeting_evaluation.yml'), YAML.dump('cases' => cases.map(&:to_h).as_json))

      expect(evaluation.run).to be_passed
      File.write(File.join(root, 'greeting_evaluation.json'), JSON.generate(cases.map(&:to_h)))
      expect { evaluation.run }.to raise_error(ArgumentError, /Ambiguous/)
    end
  end

  it 'discovers namespaced datasets with acronyms in their class names' do
    Dir.mktmpdir do |directory|
      allow(RubyLLM::Prompt).to receive(:root).and_return(Pathname.new(directory).join('app/prompts'))
      root = File.join(directory, 'app/evals/checks')
      FileUtils.mkdir_p(root)
      stub_const('Checks::HTTPResponseEvaluation', evaluation)
      File.write(File.join(root, 'http_response_evaluation.yml'), YAML.dump('cases' => cases.map(&:to_h).as_json))

      expect(evaluation.run).to be_passed
    end
  end

  it "discovers datasets named with the application's acronym inflections" do
    inflections = ActiveSupport::Inflector.inflections.dup
    inflections.acronym('GraphQL')
    allow(ActiveSupport::Inflector).to receive(:inflections).and_return(inflections)

    Dir.mktmpdir do |directory|
      allow(RubyLLM::Prompt).to receive(:root).and_return(Pathname.new(directory).join('app/prompts'))
      root = File.join(directory, 'app/evals')
      FileUtils.mkdir_p(root)
      stub_const('GraphQLEvaluation', evaluation)
      File.write(File.join(root, 'graphql_evaluation.yml'), YAML.dump('cases' => cases.map(&:to_h).as_json))

      expect(evaluation.run).to be_passed
    end
  end

  it 'loads YAML, JSON, and JSONL with the same data and explicit paths' do
    Dir.mktmpdir do |directory|
      files = { 'yml' => YAML.dump('cases' => cases.map(&:to_h).as_json),
                'json' => JSON.generate(cases.map(&:to_h)), 'jsonl' => JSON.generate(cases.first.to_h) }
      files.each do |extension, body|
        path = File.join(directory, "cases.#{extension}")
        File.write(path, body)
        evaluation.dataset(path)
        expect(evaluation.run).to be_passed
      end
    end
  end

  it 'loads UTF-8 JSON and JSONL datasets under an ASCII locale' do
    original_encoding = Encoding.default_external
    Encoding.default_external = Encoding::US_ASCII
    row = { name: 'accueil', inputs: 'café', expected_output: 'CAFÉ' }

    Dir.mktmpdir do |directory|
      { 'json' => JSON.generate([row]), 'jsonl' => JSON.generate(row) }.each do |extension, body|
        path = File.join(directory, "cases.#{extension}")
        File.binwrite(path, body)
        evaluation.dataset(path)
        expect(evaluation.run).to be_passed
      end
    end
  ensure
    Encoding.default_external = original_encoding
  end

  it 'loads a JSONL dataset on a Ruby whose File.foreach takes no keyword options' do
    allow(File).to receive(:foreach).and_raise(TypeError, 'no implicit conversion of Hash into Integer')

    Dir.mktmpdir do |directory|
      path = File.join(directory, 'cases.jsonl')
      File.write(path, cases.map { |row| JSON.generate(row.to_h) }.join("\n\n"))
      evaluation.dataset(path)
      expect(evaluation.run).to be_passed
    end
  end

  it 'loads enumerable cases from a dataset block once per run' do
    runs = 0
    rows = cases
    evaluation.dataset do
      runs += 1
      rows.each
    end

    expect(evaluation.run(repetitions: 2)).to be_passed
    expect(runs).to eq(1)
  end

  it 'rejects unsafe YAML instead of constructing arbitrary objects' do
    Tempfile.create(['evaluation', '.yml']) do |file|
      file.write("--- !ruby/object:Object {}\n")
      file.flush
      expect { evaluation.run(dataset: file.path) }.to raise_error(Psych::DisallowedClass)
    end
  end

  it 'preserves false, zero, and explicit nil reference answers' do
    [false, 0, nil].each do |expected|
      test_case = RubyLLM::Evaluation::Case.new(name: 'value', inputs: expected, expected_output: expected)
      evaluation.define_method(:perform) { |input| input }
      evaluation.define_method(:assertions) do
        expected_output.nil? ? assert_nil(output) : assert_equal(expected_output, output)
      end
      expect(evaluation.run(dataset: [test_case])).to be_passed
      expect(test_case).to be_expected_output
      expect(test_case.to_h).to have_key(:expected_output)
    end
    expect(RubyLLM::Evaluation::Case.new(name: 'no_reference', inputs: nil)).not_to be_expected_output
  end

  it 'saves reports with failed cases and serializable evidence' do
    report = evaluation.run(dataset: cases)
    Tempfile.create(['report', '.json']) do |file|
      expect(report.save(file.path)).to eq(file.path)
      data = JSON.parse(File.read(file.path))
      expect(data.fetch('trials').first).to include('status' => 'passed', 'evidence' => 'HELLO')
      expect(data.fetch('id')).to eq(report.id)
    end
  end

  it 'saves reports under the home directory a path names' do
    report = evaluation.run(dataset: cases)
    Dir.mktmpdir do |home|
      original_home = Dir.home
      ENV['HOME'] = home
      expect(report.save('~/report.json')).to eq('~/report.json')
      expect(JSON.parse(File.read(File.join(home, 'report.json'))).fetch('id')).to eq(report.id)
    ensure
      ENV['HOME'] = original_home
    end
  end

  it 'rejects imported executable evaluators instead of silently ignoring their checks' do
    expect do
      evaluation.run(dataset: { cases:, evaluators: ['EqualsExpected'] })
    end.to raise_error(ArgumentError, /declare evaluators in Ruby/)
  end

  it 'runs teardown when setup fails and keeps the original error' do
    cleanups = []
    evaluation.define_method(:setup) { raise 'setup failed' }
    evaluation.define_method(:teardown) do
      cleanups << true
      raise 'cleanup also failed'
    end
    report = evaluation.run(dataset: cases)

    expect(report.first.error.message).to eq('setup failed')
    expect(cleanups).to eq([true])
  end

  it 'rejects an evaluation without perform before starting cases' do
    expect { Class.new(described_class).run(dataset: cases) }.to raise_error(ArgumentError, /Define perform/)
  end

  it 'rejects conflicting dataset arguments and invalid acceptance thresholds' do
    expect { evaluation.dataset(cases) { cases } }.to raise_error(ArgumentError, /not both/)
    expect { evaluation.evaluation(:correct, 'Correct', minimum: Float::NAN) }.to raise_error(ArgumentError, /finite/)
    expect { evaluation.evaluation('', 'Correct') }.to raise_error(ArgumentError, /empty/)
    expect { evaluation.evaluator(Object.new) }.to raise_error(ArgumentError, /evaluator/)
  end
end
