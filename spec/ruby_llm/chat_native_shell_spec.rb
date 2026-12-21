# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:requests) { [] }
  let(:executed) { [] }

  # Stands in for the code execution tool, which runs its code in a
  # sandbox, under the name and arguments the chat gives that tool.
  def code_runner(reports = {})
    log = executed
    klass = Class.new(RubyLLM::Tool)
    klass.define_singleton_method(:tool_name) { RubyLLM::CodeExecution.tool_name }
    klass.define_method(:execute) do |code:, language:|
      log << [language, code]
      JSON.generate(reports.fetch(code, { exit_code: 0, stdout: "ran #{code}", stderr: '' }))
    end
    klass.new
  end

  def respond(url, body)
    stub_request(:post, url).to_return do |request|
      requests << JSON.parse(request.body)
      next_body = body.shift or raise 'Unexpected request'
      { body: JSON.generate(next_body), headers: { 'Content-Type' => 'application/json' } }
    end
  end

  describe 'on the Responses API' do
    let(:model) { model_for(:openai) }
    let(:chat) do
      RubyLLM.chat(model:, provider: :openai).with_provider_tools({ type: 'shell', environment: { type: 'local' } })
    end
    # The shell_call from OpenAI's shell guide, with a second command.
    let(:shell_call) do
      { type: 'shell_call', call_id: 'call_9d14ac6f2b73485e91c0f4da6e1b27c8',
        action: { commands: ['ls -l', 'sleep 999'], timeout_ms: 120_000, max_output_length: 4096 },
        status: 'in_progress' }
    end

    def turns(*outputs)
      respond('https://api.openai.com/v1/responses', outputs.map do |output|
        { id: 'resp_fixture', object: 'response', status: 'completed', model:, output:,
          usage: { input_tokens: 10, output_tokens: 2 } }
      end)
    end

    def finish
      [{ type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'Done' }] }]
    end

    it 'runs each command of a local shell call and answers it with their outcomes' do
      turns([shell_call], finish)
      timeout = { error: RubyLLM::CodeExecution::TIMEOUT_ERROR, stdout: 'partial', stderr: '' }

      reply = chat.with_tools(code_runner('sleep 999' => timeout)).ask('List the files')

      expect(reply.content).to eq('Done')
      expect(executed).to eq([['shell', 'ls -l'], ['shell', 'sleep 999']])
      expect(requests.last['input'].count { |item| item['type'] == 'shell_call_output' }).to eq(1)
      expect(requests.last['input'].last).to eq(
        'type' => 'shell_call_output', 'call_id' => 'call_9d14ac6f2b73485e91c0f4da6e1b27c8',
        'max_output_length' => 4096,
        'output' => [
          { 'stdout' => 'ran ls -l', 'stderr' => '', 'outcome' => { 'type' => 'exit', 'exit_code' => 0 } },
          { 'stdout' => 'partial', 'stderr' => RubyLLM::CodeExecution::TIMEOUT_ERROR,
            'outcome' => { 'type' => 'timeout' } }
        ]
      )
    end

    it 'answers the commands in their order when their results arrive out of order' do
      call_id = shell_call[:call_id]
      results = [1, 0].map do |index|
        RubyLLM::Message.new(role: :tool, content: JSON.generate(exit_code: index, stdout: "run #{index}"),
                             tool_call_id: "id_#{index}", provider_call_id: "#{call_id}/#{index}")
      end
      assistant = RubyLLM::Message.new(role: :assistant, content: '',
                                       raw_content: [JSON.parse(JSON.generate(shell_call))])

      input = RubyLLM::Protocols::Responses.allocate.send(:render_conversation, [assistant, *results])

      expect(input.last[:output]).to eq(
        [{ stdout: 'run 0', stderr: '', outcome: { type: 'exit', exit_code: 0 } },
         { stdout: 'run 1', stderr: '', outcome: { type: 'exit', exit_code: 1 } }]
      )
    end

    it 'reports a timeout even when the run also has an exit code' do
      turns([shell_call.merge(action: { commands: ['sleep 999'] })], finish)
      timeout = { exit_code: 0, error: RubyLLM::CodeExecution::TIMEOUT_ERROR, stdout: '', stderr: '' }

      chat.with_tools(code_runner('sleep 999' => timeout)).ask('Wait')

      expect(requests.last['input'].last['output'].first['outcome']).to eq('type' => 'timeout')
    end

    it 'sends the files a command left after the shell call output' do
      call_id = shell_call[:call_id]
      chart = RubyLLM::Attachment.new(StringIO.new('synthetic image'), filename: 'chart.png')
      report = JSON.generate(exit_code: 0, stdout: '', files: ['chart.png'], skipped_files: ['big.bin'])
      results = [0, 1].map do |index|
        RubyLLM::Message.new(role: :tool, content: index.zero? ? report : JSON.generate(exit_code: 0),
                             attachments: (chart if index.zero?), tool_call_id: "id_#{index}",
                             provider_call_id: "#{call_id}/#{index}")
      end
      assistant = RubyLLM::Message.new(role: :assistant, content: '',
                                       raw_content: [JSON.parse(JSON.generate(shell_call))])

      input = RubyLLM::Protocols::Responses.allocate.send(:render_conversation, [assistant, *results])

      expect(input[-2]).to include(type: 'shell_call_output')
      expect(input.last[:role]).to eq('user')
      expect(input.last[:content].first[:text])
        .to eq("Files from shell call #{call_id}:\nfiles: chart.png\nskipped_files: big.bin")
      expect(input.last[:content].map { |part| part[:type] }).to eq(%w[input_text input_image])
    end

    it 'sends the notes of a run that left no file' do
      blocked = { exit_code: 6, stdout: '', stderr: '', blocked_hosts: ['example.com'] }
      turns([shell_call.merge(action: { commands: ['curl example.com'] })], finish)

      chat.with_tools(code_runner('curl example.com' => blocked)).ask('Fetch')

      expect(requests.last['input'].last['content'])
        .to eq([{ 'type' => 'input_text',
                  'text' => "Files from shell call #{shell_call[:call_id]}:\nblocked_hosts: example.com" }])
    end

    it 'shows the runs as code execution calls, not server tool steps' do
      turns([shell_call])

      reply = chat.with_tools(code_runner).ask_later('List the files').generate

      expect(reply.server_tool_calls).to be_empty
      expect(reply.finish_reason).to eq(:tool_calls)
      expect(reply.tool_calls.values.map { |call| [call.name, call.arguments, call.remote?] })
        .to eq([['run_code', { 'code' => 'ls -l', 'language' => 'shell' }, false],
                ['run_code', { 'code' => 'sleep 999', 'language' => 'shell' }, false]])
    end

    it 'reports a denied or failed run as a failed command' do
      turns([shell_call.merge(action: { commands: ['rm -rf tmp'] })], finish)

      chat.with_tools(code_runner('rm -rf tmp' => { error: 'The user denied the run_code tool call.' })).ask('Clean')

      expect(requests.last['input'].last['output']).to eq(
        [{ 'stdout' => '', 'stderr' => 'The user denied the run_code tool call.',
           'outcome' => { 'type' => 'exit', 'exit_code' => 1 } }]
      )
      expect(requests.last['input'].last).not_to have_key('max_output_length')
    end

    it 'cuts each output to the length the call asks for' do
      turns([shell_call.merge(action: { commands: ['cat log'], max_output_length: 3 })], finish)

      chat.with_tools(code_runner('cat log' => { exit_code: 0, stdout: 'abcdef', stderr: 'ghijkl' })).ask('Read')

      expect(requests.last['input'].last['output'].first).to include('stdout' => 'abc', 'stderr' => 'ghi')
    end

    ['plain text', '[1,2]'].each do |content|
      it "takes #{content}, which is not a report, as output" do
        runner = code_runner
        runner.define_singleton_method(:execute) { |**| content }
        turns([shell_call.merge(action: { commands: ['echo'] })], finish)

        chat.with_tools(runner).ask('Echo')

        expect(requests.last['input'].last['output'].first['stdout']).to eq(content)
      end
    end

    it 'keeps the exit code of a run whose long report the file store cut' do
      turns([shell_call.merge(action: { commands: ['cat log'] })], finish)
      long = { exit_code: 0, stdout: 'a' * 12_000, stderr: '' }

      chat.with_file_store.with_tools(code_runner('cat log' => long)).ask('Read')

      run = requests.last['input'].find { |item| item['type'] == 'shell_call_output' }['output'].first
      expect(run['outcome']).to eq('type' => 'exit', 'exit_code' => 0)
      expect(run['stdout']).to include('read more with read_file')
    end

    it 'keeps the exit code of a run whose long report the context budget cut' do
      turns([shell_call.merge(action: { commands: ['cat log'] })], finish)
      long = { exit_code: 3, stdout: 'a' * 12_000, stderr: '' }

      chat.with_context_budget(per_result: 0.5, window: 2_000).with_tools(code_runner('cat log' => long)).ask('Read')

      run = requests.last['input'].find { |item| item['type'] == 'shell_call_output' }['output'].first
      expect(run['outcome']).to eq('type' => 'exit', 'exit_code' => 3)
      expect(run['stdout']).to include('Result truncated')
    end

    it 'reports the timeout of a run whose long report the file store cut' do
      turns([shell_call.merge(action: { commands: ['yes'] })], finish)
      long = { exit_code: 0, stdout: 'y' * 12_000, stderr: '', error: RubyLLM::CodeExecution::TIMEOUT_ERROR }

      chat.with_file_store.with_tools(code_runner('yes' => long)).ask('Agree')

      run = requests.last['input'].find { |item| item['type'] == 'shell_call_output' }['output'].first
      expect(run['outcome']).to eq('type' => 'timeout')
      expect(run['stderr']).to include('read more with read_file')
    end

    it 'answers a local shell call as a failed command when the chat has no code execution' do
      turns([shell_call.merge(action: { commands: ['ls -l'] })], finish)

      chat.ask('List the files')

      expect(requests.last['input'].last['output']).to eq(
        [{ 'stdout' => '', 'stderr' => 'There is no tool named `run_code`.',
           'outcome' => { 'type' => 'exit', 'exit_code' => 1 } }]
      )
    end

    it 'leaves a hosted shell call the response answered to the provider' do
      output = { type: 'shell_call_output', call_id: shell_call[:call_id],
                 output: [{ stdout: 'a.txt', stderr: '', outcome: { type: 'exit', exit_code: 0 } }] }
      turns([shell_call, output] + finish)

      reply = chat.with_tools(code_runner).ask('List the files')

      expect(executed).to be_empty
      expect(reply.server_tool_calls.map(&:type)).to eq(%w[shell_call shell_call_output])
    end

    it 'runs local shell calls from a streamed response' do
      events = [{ type: 'response.completed',
                  response: { id: 'resp_fixture', status: 'completed', model:, output: [shell_call],
                              usage: { input_tokens: 10, output_tokens: 2 } } }]
      body = events.map { |event| "event: #{event[:type]}\ndata: #{JSON.generate(event)}\n\n" }.join
      stub_request(:post, 'https://api.openai.com/v1/responses')
        .to_return(body:, headers: { 'Content-Type' => 'text/event-stream' })

      reply = chat.with_tools(code_runner).ask_later('List').generate { nil }

      expect(reply.tool_calls.values.map(&:name)).to eq(%w[run_code run_code])
    end
  end

  describe 'on the Anthropic API' do
    let(:model) { model_for(:anthropic) }
    let(:chat) { RubyLLM.chat(model:, provider: :anthropic).with_provider_tools(bash) }
    let(:bash) { { type: 'bash_20250124', name: 'bash' } }

    # The tool_use from Anthropic's bash tool guide.
    def bash_turn(input = { command: 'ls *.py' })
      { id: 'msg_01XAbCDeFgHiJkLmNoPQrStU', type: 'message', role: 'assistant', model:, stop_reason: 'tool_use',
        content: [{ type: 'text', text: "I'll list all Python files in the current directory for you." },
                  { type: 'tool_use', id: 'toolu_01A09q90qw90lq917835lq9', name: 'bash', input: }],
        usage: { input_tokens: 10, output_tokens: 2 } }
    end

    def done
      { id: 'msg_done', type: 'message', role: 'assistant', model:, stop_reason: 'end_turn',
        content: [{ type: 'text', text: 'Done' }], usage: { input_tokens: 10, output_tokens: 2 } }
    end

    def anthropic_turns(*bodies)
      respond('https://api.anthropic.com/v1/messages', bodies)
    end

    it 'leaves a turn without a bash call as it is' do
      protocol = RubyLLM::Protocols::Anthropic.allocate
      run = RubyLLM::ToolCall.new(id: 'id_1', provider_call_id: 'toolu_1', name: 'run_code',
                                  arguments: { 'language' => 'python', 'code' => 'print(1)' })
      message = RubyLLM::Message.new(role: :assistant, content: '', tool_calls: [run])
      tools = { run_code: code_runner }

      expect(protocol.route_native_tool_calls(message, tools)).to equal(message)
      expect(protocol.route_native_tool_calls(nil, tools)).to be_nil
    end

    it 'runs a bash command through code execution and replays the bash call' do
      anthropic_turns(bash_turn, done)

      chat.with_tools(code_runner).ask('List the Python files')

      expect(executed).to eq([['shell', 'ls *.py']])
      call = chat.messages.find(&:tool_call?).tool_calls.values.first
      expect(call).to have_attributes(name: 'run_code', remote?: false)
      assistant, results = requests.last['messages'].last(2)
      expect(assistant['content'].last)
        .to include('type' => 'tool_use', 'name' => 'bash', 'input' => { 'command' => 'ls *.py' })
      expect(results['content'].first)
        .to include('type' => 'tool_result', 'tool_use_id' => 'toolu_01A09q90qw90lq917835lq9')
      expect(requests.first['tools'].map { |tool| tool['name'] }).to eq(%w[run_code bash])
    end

    it 'replays a namespaced call beside a bash call under its declared name' do
      lookup = Class.new(RubyLLM::Tool) do
        description 'Looks up a customer'
        namespace 'crm'
        parameter :email
        def self.tool_name = 'lookup'
        def execute(email:) = "found #{email}"
      end
      turn = bash_turn
      turn[:content] << { type: 'tool_use', id: 'toolu_01B09q90qw90lq917835lq9', name: 'crm_lookup',
                          input: { email: 'ada@example.com' } }
      anthropic_turns(turn, done)

      chat.with_tools(lookup, code_runner).ask('List the Python files and find Ada')

      calls = chat.messages.find(&:tool_call?).tool_calls.values
      expect(calls.map { |call| [call.namespace, call.name] }).to eq([[nil, 'run_code'], %w[crm lookup]])
      assistant = requests.last['messages'].find { |message| message['role'] == 'assistant' }
      replayed = assistant['content'].select { |block| block['type'] == 'tool_use' }
      expect(replayed.map { |block| block['name'] }).to eq(%w[bash crm_lookup])
      expect(replayed.last).not_to have_key('toolset_name')
      expect(requests.first['tools'].map { |tool| tool['name'] }).to include('crm_lookup')
    end

    it 'answers a restart without running a command' do
      anthropic_turns(bash_turn({ restart: true }), done)

      chat.with_tools(code_runner).ask('Restart the shell')

      expect(executed).to eq([%w[shell true]])
    end

    it "sends a bash call to the application's own bash tool, declared once" do
      own = Class.new(RubyLLM::Tool) do
        description 'Runs a command'
        parameter :command
        def self.tool_name = 'bash'
      end
      log = executed
      own.define_method(:execute) do |command:|
        log << [:own, command]
        'files'
      end
      anthropic_turns(bash_turn, done)

      chat.with_tools(own, code_runner).ask('List the Python files')

      expect(executed).to eq([[:own, 'ls *.py']])
      expect(requests.first['tools'].map { |tool| tool['name'] }).to eq(%w[run_code bash])
      expect(requests.first['tools'].last).to eq('type' => 'bash_20250124', 'name' => 'bash')
    end
  end
end
