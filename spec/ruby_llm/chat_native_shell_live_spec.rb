# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat, :live do
  include_context 'with configured RubyLLM'

  let(:requests) { [] }

  # Answers in place of the sandbox, with the report the code execution
  # tool writes, so the recording does not depend on the machine.
  before do
    stub_const('ShellRunner', Class.new(RubyLLM::Tool) do
      description 'Runs code'
      parameter :code
      parameter :language

      def self.tool_name = RubyLLM::CodeExecution.tool_name

      def execute(code:, language:)
        JSON.generate(exit_code: 0, stdout: "notes.txt\nreport.pdf\n", stderr: '', language:, code:)
      end
    end)
  end

  def record_requests(chat)
    chat.before_request { |payload| requests << JSON.parse(JSON.generate(payload)) }
  end

  it 'runs an OpenAI local shell call and returns its output' do
    chat = RubyLLM.chat(model: model_for(:openai, :native_shell), provider: :openai)
                  .with_provider_tools({ type: 'shell', environment: { type: 'local' } })
                  .with_tools(ShellRunner)
    record_requests(chat)

    response = chat.ask('Use the shell to list the files in the current directory, then tell me their names.')

    call = chat.messages.find(&:tool_call?).tool_calls.values.first
    expect(call).to have_attributes(name: 'run_code', remote?: false)
    expect(call.arguments).to include('language' => 'shell')
    output = requests.last['input'].find { |item| item['type'] == 'shell_call_output' }
    expect(output['output'].first).to include('outcome' => { 'type' => 'exit', 'exit_code' => 0 })
    expect(response.content).to include('report.pdf')
  end

  it 'runs an Anthropic bash call and returns its output' do
    chat = RubyLLM.chat(model: model_for(:anthropic, :native_shell), provider: :anthropic)
                  .with_provider_tools({ type: 'bash_20250124', name: 'bash' })
                  .with_tools(ShellRunner)
    record_requests(chat)

    response = chat.ask('Use bash to list the files in the current directory, then tell me their names.')

    call = chat.messages.find(&:tool_call?).tool_calls.values.first
    expect(call).to have_attributes(name: 'run_code', remote?: false)
    replayed = requests.last['messages'].flat_map { |message| Array(message['content']) }
    expect(replayed).to include(a_hash_including('type' => 'tool_use', 'name' => 'bash'))
    expect(response.content).to include('report.pdf')
  end
end
