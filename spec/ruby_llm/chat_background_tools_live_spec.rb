# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat, :live do
  include_context 'with configured RubyLLM'

  let(:builds) { {} }
  let(:requests) { [] }

  let(:run_tests) do
    finished = builds
    Class.new(RubyLLM::Tool) do
      background
      description 'Runs the test suite of one package. A run takes minutes.'
      parameter :package, description: 'The package to test'

      def self.tool_name = 'run_tests'

      def execute(package:)
        RubyLLM::Task.new(status_message: "Started build 12 for #{package}. The tests are still running.",
                          data: { 'build_id' => 12 })
      end

      define_method(:resume) { |task, **| finished.fetch(task.data['build_id'], task) }
    end
  end

  TEST_MODELS.fetch(:background_tools).each do |row|
    provider = row.fetch(:provider)
    model = row.fetch(:model)

    it "#{provider}/#{model} answers while a call runs and reads its result once it finishes" do
      chat = RubyLLM.chat(model:, provider:).with_tools(run_tests)
      chat.before_request { |payload| requests << JSON.parse(JSON.generate(payload)) }

      chat.ask('Run the tests of the api package. While they run, tell me in one sentence what a flaky test is.')

      running = chat.messages.find(&:tool_result?)
      expect(running.finish_reason).to eq(:running)
      expect(chat.pending_tasks.map { |task| task.tool_call.name }).to include('run_tests')

      builds[12] = '227 passed, 1 failed: test_login'
      answer = chat.complete

      expect(answer.content).to include('test_login')
      finished = chat.messages.select(&:tool_result?).find { |message| message.content.include?('227 passed') }
      expect(finished.finish_reason).not_to eq(:running)
      expect(chat.pending_tasks).to be_empty
      expect(requests.last.to_json).to include(provider == :openai ? '"async":true' : '"status":"running"')
    end
  end
end
