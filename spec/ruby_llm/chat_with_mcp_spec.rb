# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:files_class) do
    command = [RbConfig.ruby, File.expand_path('../fixtures/mcp/server.rb', __dir__)]
    Class.new(RubyLLM::MCP) { command(*command) }
  end
  let(:files) { files_class.new }
  let(:chat) { described_class.new(model: model_for(:anthropic)) }

  before { stub_const('Files', files_class) }
  after { files.close }

  def tool_call(name, arguments)
    RubyLLM::Message.new(role: :assistant, content: '',
                         tool_calls: { 'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name:, arguments:) })
  end

  def answer
    RubyLLM::Message.new(role: :assistant, content: 'Done', model: model_for(:anthropic), input_tokens: 1,
                         output_tokens: 1)
  end

  it 'reads connected servers by name' do
    chat.with_mcp(files)

    expect(chat.mcp.files).to be(files)
    expect(chat.mcp[:files]).to be(files)
    expect(chat.mcp.to_a).to eq([files])
  end

  it 'accepts MCP classes' do
    chat.with_mcp(Files)

    expect(chat.mcp.files).to be_a(Files)
  end

  describe 'servers named after their URL or command' do
    it 'refuses two different servers that would take the same name' do
      notes = RubyLLM.mcp(command: %w[node notes/server.js])
      tasks = RubyLLM.mcp(command: %w[node tasks/server.js])

      expect { chat.with_mcp(notes, tasks) }.to raise_error(
        ArgumentError,
        'MCP servers node notes/server.js and node tasks/server.js are both named "node". ' \
        'Pass name: to RubyLLM.mcp to tell them apart'
      )
    end

    it 'refuses them across calls' do
      chat.with_mcp(RubyLLM.mcp(url: 'https://mcp.example.com/notes'))

      expect { chat.with_mcp(RubyLLM.mcp(url: 'https://mcp.example.com/tasks')) }
        .to raise_error(ArgumentError, %r{example\.com/notes and .*example\.com/tasks are both named "example"})
    end

    it 'connects them once one is named' do
      notes = RubyLLM.mcp(command: %w[node notes/server.js])
      tasks = RubyLLM.mcp(command: %w[node tasks/server.js], name: 'tasks')

      chat.with_mcp(notes, tasks)

      expect(chat.mcp.map(&:name)).to eq(%w[node tasks])
    end

    it 'replaces a server connected again' do
      first = RubyLLM.mcp(url: 'https://mcp.example.com/notes')
      second = RubyLLM.mcp(url: 'https://mcp.example.com/notes')

      chat.with_mcp(first).with_mcp(first, second)

      expect(chat.mcp.to_a).to eq([second])
    end

    it 'lets a server named by hand replace another' do
      first = RubyLLM.mcp(command: %w[node notes/server.js], name: 'apps')
      second = RubyLLM.mcp(command: %w[node tasks/server.js], name: 'apps')

      chat.with_mcp(first, second)

      expect(chat.mcp.to_a).to eq([second])
    end
  end

  describe 'disconnecting' do
    it 'closes the servers it built from a class' do
      built = chat.with_mcp(Files).mcp.files
      allow(built).to receive(:close).and_call_original

      chat.with_mcp(nil)

      expect(built).to have_received(:close)
      expect(chat.mcp).to be_empty
    end

    it 'closes a server it built when another takes its name' do
      built = chat.with_mcp(Files).mcp.files
      allow(built).to receive(:close).and_call_original

      chat.with_mcp(Files)

      expect(built).to have_received(:close)
      expect(chat.mcp.files).not_to be(built)
    end

    it 'leaves the instances it was given to their owner' do
      allow(files).to receive(:close).and_call_original

      chat.with_mcp(files).with_mcp(Files).with_mcp(nil)

      expect(files).not_to have_received(:close)
    end

    it 'leaves the servers a copy shares with the chat that built them' do
      built = chat.with_mcp(Files).mcp.files
      allow(built).to receive(:close).and_call_original

      chat.dup.with_mcp(nil)

      expect(built).not_to have_received(:close)
    end
  end

  it 'waits to contact servers until the chat needs their tools' do
    allow(files).to receive(:tools).and_call_original

    chat.with_mcp(files)

    expect(files).not_to have_received(:tools)
    expect(chat.tools.keys).to include(:echo, :add)
  end

  it 'waits to contact servers when the tool choice names no tool' do
    allow(files).to receive(:tools).and_call_original

    chat.with_mcp(files).with_tool_options(choice: :required)

    expect(files).not_to have_received(:tools)
  end

  it 'accepts a server tool as the tool choice' do
    chat.with_mcp(files).with_tool_options(choice: :add)

    expect(chat.tool_options[:choice]).to eq(:add)
  end

  it 'waits to contact servers when the tool choice names a tool' do
    allow(files).to receive(:tools).and_call_original

    chat.with_mcp(files).with_tool_options(choice: :add)

    expect(files).not_to have_received(:tools)
  end

  it 'takes a tool class as the tool choice without contacting servers' do
    allow(files).to receive(:tools).and_call_original
    weather = Class.new(RubyLLM::Tool) do
      def name = 'weather'
      def execute = 'sunny'
    end

    chat.with_tools(weather).with_mcp(files).with_tool_options(choice: weather)

    expect(chat.tool_options[:choice]).to eq(:weather)
    expect(files).not_to have_received(:tools)
  end

  it 'takes a namespaced tool a server adds as the tool choice by its qualified name' do
    stub_const('Clock', Class.new(RubyLLM::Tool) do
      namespace 'office'
      def self.tool_name = 'time'
      def execute = 'noon'
    end)
    local_time = Class.new(RubyLLM::Tool) do
      def self.tool_name = 'time'
      def execute = 'midnight'
    end
    files_class.tool(Clock)
    allow(files).to receive(:tools).and_call_original
    allow(chat.provider).to receive(:complete).and_return(answer)

    chat.with_tools(local_time).with_mcp(files).with_tool_options(choice: Clock)

    expect(chat.tool_options[:choice]).to eq(:office_time)
    expect(files).not_to have_received(:tools)
    expect { chat.ask('What time is it?') }.not_to raise_error
  end

  it 'takes a namespaced tool instance a server adds as the tool choice by its qualified name' do
    clock = Class.new(RubyLLM::Tool) do
      namespace 'office'
      def self.tool_name = 'time'
      def execute = 'noon'
    end

    chat.with_mcp(files).with_tool_options(choice: clock.new)

    expect(chat.tool_options[:choice]).to eq(:office_time)
  end

  it 'names a tool choice class that is not a tool by its class name' do
    stub_const('Plain', Class.new)

    chat.with_mcp(files).with_tool_options(choice: Plain)

    expect(chat.tool_options[:choice]).to eq(:Plain)
  end

  it 'rejects a tool choice no server offers once the chat lists their tools' do
    allow(chat.provider).to receive(:complete).and_return(answer)
    chat.with_mcp(files).with_tool_options(choice: :missing)

    listed = /Invalid tool choice: missing. Valid choices are: auto, none, required, .*echo/
    expect { chat.ask('Hi') }.to raise_error(RubyLLM::InvalidToolChoiceError, listed)
    expect(chat.provider).not_to have_received(:complete)
  end

  it 'lets the model call server tools' do
    allow(chat.provider).to receive(:complete).and_return(tool_call('add', { 'a' => 2, 'b' => 3 }), answer)

    chat.with_mcp(files).ask('What is 2 + 3?')

    expect(chat.messages.find { |message| message.role == :tool }.content).to eq('5')
  end

  describe 'tool results' do
    let(:laptop_transport) do
      Class.new do
        def request(message, **)
          result = case message[:method]
                   when 'server/discover' then { 'supportedVersions' => ['2026-07-28'] }
                   when 'tools/list' then { 'tools' => [{ 'name' => 'read_notes', 'inputSchema' => {} }] }
                   else { 'isError' => true, 'content' => [{ 'type' => 'text', 'text' => 'The laptop is offline' }] }
                   end
          { 'jsonrpc' => '2.0', 'id' => message[:id], 'result' => result }
        end

        def notify(*, **) = nil
        def cancel(*, **) = nil
        def close = nil
      end
    end

    it 'stores and reports a failed call as 2.0 did, through a custom transport' do
      results = []
      laptop = RubyLLM.mcp(transport: laptop_transport.new, name: 'laptop')
      allow(chat.provider).to receive(:complete).and_return(tool_call('read_notes', {}), answer)

      chat.with_mcp(laptop).after_tool_result { |result| results << result }.ask('Read my notes')

      expect(chat.messages.find(&:tool_result?).content).to eq('{"error":"The laptop is offline"}')
      expect(results).to eq([{ error: 'The laptop is offline' }])
    end

    it 'stores a successful result as before' do
      allow(chat.provider).to receive(:complete).and_return(tool_call('picture', {}), answer)

      chat.with_mcp(files).ask('Show me')

      message = chat.messages.find(&:tool_result?)
      expect(message.content).to eq("Here it is\n\npixel.png: file:///pixel.png")
      expect(message.attachments.first).to have_attributes(mime_type: 'image/png')
    end
  end

  it 'pauses server tools that need approval' do
    files_class.requires_approval :add
    allow(chat.provider).to receive(:complete).and_return(tool_call('add', { 'a' => 2, 'b' => 3 }), answer)

    chat.with_mcp(files).ask('What is 2 + 3?')

    expect(chat.waiting? && chat.pending_questions.any?(&:approval?)).to be(true)
    chat.approve(chat.pending_questions.find(&:approval?)).complete
    expect(chat.messages.find { |message| message.role == :tool }.content).to eq('5')
  end

  it 'runs a server tool approved after a decline, without the note' do
    files_class.requires_approval :add
    allow(chat.provider).to receive(:complete).and_return(tool_call('add', { 'a' => 2, 'b' => 3 }), answer)
    chat.with_mcp(files).ask('What is 2 + 3?')
    question = chat.pending_questions.sole

    chat.decline(question, 'Not yet')
    allow(files).to receive(:send_request).and_call_original
    chat.approve(question).complete

    expect(chat.messages.find { |message| message.role == :tool }.content).to eq('5')
    expect(files).to have_received(:send_request).with('tools/call', hash_excluding(:inputResponses))
  end

  it 'asks with a server prompt' do
    allow(chat.provider).to receive(:complete).and_return(answer)

    chat.ask(files.prompt(:code_review, code: 'puts 1'))

    expect(chat.messages.map(&:role)).to eq(%i[user assistant user assistant])
    expect(chat.messages[2].content).to eq('Security.')
  end

  it 'attaches server resources' do
    allow(chat.provider).to receive(:complete).and_return(answer)

    chat.ask('Describe this', with: files.resources.last)

    expect(chat.messages.first.attachments.first).to have_attributes(filename: 'pixel.png', mime_type: 'image/png')
  end

  it 'passes server progress to after_tool_progress' do
    server_reports = []
    files_class.after_progress { |progress| server_reports << progress.value }
    allow(chat.provider).to receive(:complete).and_return(tool_call('slow', {}), answer)
    reports = []

    chat.with_mcp(files).after_tool_progress { |call, progress| reports << [call.name, progress.fraction] }
    chat.ask('Take your time')

    expect(reports).to eq([['slow', 0.5], ['slow', 1.0]])
    expect(server_reports).to eq([1, 2])
    expect(chat.messages.find(&:tool_result?).content).to eq('Finished')
  end

  it 'stops a server tool when the chat is cancelled' do
    allow(chat.provider).to receive(:complete).and_return(tool_call('wait', {}), answer)
    chat.with_mcp(files).before_tool_call do
      Thread.new do
        sleep 0.2
        chat.cancel
      end
    end

    expect { chat.ask('Wait for it') }.to raise_error(RubyLLM::CancelledError)
  end

  it 'stops a server tool past its timeout and tells the server' do
    allow(chat.provider).to receive(:complete).and_return(tool_call('wait', {}), answer)

    chat.with_mcp(files).with_tool_options(timeout: 0.3).ask('Wait for it')

    expect(chat.messages.find(&:tool_result?).content).to start_with('{"error":"The wait call ran past its 0.3-second')
    expect(files.send(:client).request('spec/cancelled')['cancelled'].size).to eq(1)
  end

  it "answers a server tool past its timeout with the server class's handler" do
    files_class.rescue_from(RubyLLM::ToolTimeoutError) { |error| "Too slow: #{error.message[0, 12]}" }
    allow(chat.provider).to receive(:complete).and_return(tool_call('wait', {}), answer)

    chat.with_mcp(files).with_tool_options(timeout: 0.3).ask('Wait for it')

    expect(chat.messages.find(&:tool_result?).content).to eq('Too slow: The wait cal')
  end

  it 'stops every server tool running concurrently when the chat is cancelled' do
    command = files_class.command
    servers = %w[alpha beta].map do |name|
      Class.new(RubyLLM::MCP) do
        command(*command)
        prefix name
        timeout 5
        self.default_name = name
      end.new
    end
    calls = %w[alpha_wait beta_wait].to_h do |name|
      [name, RubyLLM::ToolCall.new(id: name, name:, arguments: {})]
    end
    allow(chat.provider).to receive(:complete)
      .and_return(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: calls), answer)
    running = Queue.new
    chat.with_mcp(*servers).with_tool_options(concurrency: :threads).before_tool_call { running << true }
    cancelled_at = nil
    canceller = Thread.new do
      2.times { running.pop }
      chat.cancel
      cancelled_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    expect { chat.ask('Wait on both') }.to raise_error(RubyLLM::CancelledError)

    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - cancelled_at).to be < 2
    expect(chat).not_to be_cancelled
  ensure
    canceller&.join
    servers&.each(&:close)
  end

  describe 'questions' do
    before { allow(chat.provider).to receive(:complete).and_return(tool_call('deploy', {}), answer) }

    def result = chat.messages.find { |message| message.role == :tool }.content

    it 'pauses the tool call until the person answers the server, as they answer a tool' do
      chat.with_mcp(files).ask('Deploy')

      expect(chat).to be_waiting
      expect(chat.waiting? && (chat.pending_questions.any? || chat.pending_tasks.any?(&:input_required?))).to be(true)
      question = chat.pending_questions.sole
      expect(question).to be_a(RubyLLM::Question)
      expect(question).to have_attributes(message: 'Which environment?', approval?: false,
                                          tool_call: have_attributes(name: 'deploy'))
      expect(question.fields.sole).to have_attributes(name: :environment, choices: %w[staging production])

      question.answer 'production'
      chat.complete

      expect(result).to eq('Deployed to production')
      expect(chat.pending_questions).to be_empty
    end

    it 'answers with the defaults the server gave' do
      chat.with_mcp(files).ask('Deploy')
      chat.pending_questions.sole.answer
      chat.complete

      expect(result).to eq('Deployed to staging')
    end

    it 'resumes a declined question' do
      chat.with_mcp(files).ask('Deploy')
      chat.pending_questions.sole.decline
      chat.complete

      expect(result).to eq('Deploy cancelled')
    end

    it "gives the model the note on a server's question after its result, and the server only the decline" do
      chat.with_mcp(files).ask('Deploy')
      chat.pending_questions.sole.decline('Ship to staging first')
      chat.complete

      expect(result).to eq("Deploy cancelled\n\nThe user declined: Ship to staging first")
    end

    it 'asks the person to visit a page the server names' do
      allow(chat.provider).to receive(:complete).and_return(tool_call('connect', {}), answer)
      chat.with_mcp(files).ask('Connect')

      question = chat.pending_questions.sole
      expect(question).to have_attributes(url?: true, url: 'https://example.com/connect', fields: [])

      chat.answer(question.id).complete

      expect(result).to eq('Connected')
    end

    it 'keeps the names of 2.1' do
      chat.with_mcp(files).ask('Deploy')

      expect(chat.waiting? && chat.pending_questions.reject(&:approval?).any?).to be(true)
      request = chat.pending_questions.reject(&:approval?).sole
      expect(request).to be_a(RubyLLM::MCP::InputRequest)

      chat.answer(request, environment: 'production').complete

      expect(result).to eq('Deployed to production')
      expect(chat.waiting? && chat.pending_questions.reject(&:approval?).any?).to be(false)
    end

    it 'does not pause for questions the MCP does not accept' do
      files_class.input_requests false

      chat.with_mcp(files).ask('Deploy')

      expect(chat.pending_questions).to be_empty
      expect(result).to eq('Deploy cancelled')
    end

    it 'does not pause when a callback answers' do
      files_class.before_input_request { |question| question.answer('staging') }

      chat.with_mcp(files).ask('Deploy')

      expect(result).to eq('Deployed to staging')
    end

    it 'lists approvals and server questions together' do
      files_class.requires_approval :add
      allow(chat.provider).to receive(:complete).and_return(
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: {
                               'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'deploy', arguments: {}),
                               'call_2' => RubyLLM::ToolCall.new(id: 'call_2', name: 'add',
                                                                 arguments: { 'a' => 1, 'b' => 1 })
                             }),
        answer
      )

      chat.with_mcp(files).ask('Deploy and add')

      expect(chat.pending_questions.map { |question| [question.tool_call.name, question.approval?] })
        .to eq([['deploy', false], ['add', true]])
      expect(chat.waiting? && chat.pending_questions.reject(&:approval?).any?).to be(true)
      expect(chat.waiting? && chat.pending_questions.any?(&:approval?)).to be(true)
      expect { chat.ask_later('Next') }.to raise_error(RubyLLM::PendingToolCallsError, /answering their questions/)
    end
  end

  describe 'MCP Apps' do
    before { files_class.extension :apps }

    it 'never offers the model tools that only a UI may call' do
      chat.with_mcp(files)

      expect(chat.tools.keys).to include(:forecast)
      expect(chat.tools.keys).not_to include(:refresh_forecast)
      expect(files.tools.map(&:name)).to include('refresh_forecast')
    end

    it 'keeps those tools from the model when given to the chat directly' do
      chat.with_tools(files.tools.find { |tool| tool.name == 'refresh_forecast' })

      expect(chat.tools).to be_empty
    end

    it 'keeps the result of a tool with a UI on its tool result message' do
      allow(chat.provider).to receive(:complete).and_return(tool_call('forecast', { 'city' => 'Rome' }), answer)

      chat.with_mcp(files).ask('How is the weather in Rome?')

      message = chat.messages.find(&:tool_result?)
      expect(message.content).to eq('Sunny in Rome')
      expect(message.mcp_result).to have_attributes(
        ui_uri: 'ui://spec/forecast', structured: { 'city' => 'Rome', 'temperature' => 24 },
        meta: { 'com.example/station' => 'spec' }
      )
    end

    it 'keeps no result for tools without a UI' do
      allow(chat.provider).to receive(:complete).and_return(tool_call('add', { 'a' => 2, 'b' => 3 }), answer)

      chat.with_mcp(files).ask('What is 2 + 3?')

      expect(chat.messages.find(&:tool_result?).mcp_result).to be_nil
    end

    it 'hands the server result to after_tool_result' do
      results = []
      allow(chat.provider).to receive(:complete).and_return(tool_call('forecast', { 'city' => 'Rome' }), answer)

      chat.with_mcp(files).after_tool_result { |result| results << result }.ask('How is the weather in Rome?')

      expect(results.first).to have_attributes(structured: { 'city' => 'Rome', 'temperature' => 24 })
    end
  end

  describe 'tasks' do
    before { files_class.extension :tasks }

    def server_tasks = files.send(:client).request('spec/tasks')

    def run_task(name)
      allow(chat.provider).to receive(:complete).and_return(tool_call(name, {}), answer)
      chat.with_mcp(files).ask('Run it')
    end

    it 'pauses a tool call that becomes a task, without waiting for it' do
      run_task('report')

      expect(chat.waiting? && chat.pending_tasks.any?).to be(true)
      expect(chat).to be_waiting
      expect(chat).not_to be_complete
      expect(chat.pending_tasks.first).to have_attributes(id: 'task-1', status: :working, poll_interval: 0.01,
                                                          tool_call: have_attributes(name: 'report'))
      expect(server_tasks['polls']).to eq('task-1' => 0)
    end

    it 'checks on each task once every time it completes, and resumes once they finish' do
      run_task('report')

      chat.complete
      expect(chat.waiting? && chat.pending_tasks.any?).to be(true)
      expect(chat.pending_tasks.first).to have_attributes(status: :working, status_message: 'Rendering')

      chat.complete
      expect(chat).to be_complete
      expect(chat.waiting? && chat.pending_tasks.any?).to be(false)
      expect(chat.messages.find(&:tool_result?).content).to eq('Report ready')
      expect(server_tasks['polls']).to eq('task-1' => 2)
    end

    it 'keeps a task paused when checking on it runs past the timeout' do
      run_task('report')
      report = chat.tools.values.find { |tool| tool.name == 'report' }
      allow(report).to receive(:resume_call).and_wrap_original do |original, *arguments, **options|
        sleep 0.5
        original.call(*arguments, **options)
      end

      chat.with_tool_options(timeout: 0.1).complete

      expect(chat.pending_tasks.first).to have_attributes(id: 'task-1', tool_call: have_attributes(name: 'report'))
    end

    it 'checks on a task without resuming the chat' do
      run_task('report')

      task = chat.pending_tasks.first.refresh.refresh

      expect(task).to be_succeeded
      expect(chat.waiting? && chat.pending_tasks.any?).to be(true)
      expect(chat.complete.content).to eq('Done')
    end

    it 'reports what a task is doing to after_tool_progress' do
      reports = []
      run_task('report')

      chat.after_tool_progress { |call, progress| reports << [call.name, progress.message] }.complete

      expect(reports).to eq([%w[report Rendering]])
    end

    it 'pauses on the questions of a task until the person answers' do
      run_task('approve_report')
      chat.complete

      expect(chat.waiting? && (chat.pending_questions.any? || chat.pending_tasks.any?(&:input_required?))).to be(true)
      expect(chat.waiting? && chat.pending_tasks.any?).to be(false)
      question = chat.pending_questions.sole
      expect(question).to have_attributes(message: 'Publish the report?',
                                          tool_call: have_attributes(name: 'approve_report'))

      question.answer 'true'
      chat.complete

      expect(chat).to be_complete
      expect(chat.messages.find(&:tool_result?).content).to eq('Approved: true')
    end

    it 'cancels its tasks when the chat is cancelled' do
      run_task('endless_report')
      task = chat.pending_tasks.first

      chat.cancel
      expect { chat.complete }.to raise_error(RubyLLM::CancelledError)

      expect(server_tasks['cancelled']).to eq([task.id])
      expect(chat.waiting? && chat.pending_tasks.any?).to be(false)
      expect(chat).not_to be_waiting
    end

    it 'raises the error a task failed with' do
      run_task('broken_report')

      expect { chat.complete }.to raise_error(RubyLLM::MCP::Error, 'Renderer crashed')
    end

    it 'gives the model the failure of a task on the next run' do
      run_task('broken_report')
      expect { chat.complete }.to raise_error(RubyLLM::MCP::Error)
      expect(chat.pending_tasks.first).to be_failed

      chat.complete

      expect(chat).to be_complete
      expect(chat.messages.find(&:tool_result?).content).to include('MCP server failed: Renderer crashed')
    end

    it 'gives the model the note on a declined question of a task that then failed' do
      run_task('approve_report')
      chat.complete
      chat.pending_questions.sole.decline('Not before the review')
      expect { chat.complete }.to raise_error(RubyLLM::MCP::Error, 'Publishing declined')

      chat.complete

      expect(chat.messages.find(&:tool_result?).content).to include('The user declined: Not before the review')
    end

    it "lets the server's handler take the failure of a task on the next run" do
      run_task('broken_report')
      expect { chat.complete }.to raise_error(RubyLLM::MCP::Error)
      files_class.rescue_from(RubyLLM::MCP::Error) { |error| raise error }

      expect { chat.complete }.to raise_error(RubyLLM::MCP::Error, 'Renderer crashed')
      expect(chat.pending_tasks.first).to be_failed
    end

    it 'names the status of a task that failed without a message' do
      task = RubyLLM::MCP::Task.new(files, { 'taskId' => 'task-9', 'status' => 'failed' })

      expect(task.error).to have_attributes(message: 'Task task-9 was failed', provider_message: nil)
    end

    it 'pauses nothing for a tool that waits for a task itself' do
      server = files
      stub_const('Report', Class.new(RubyLLM::Tool) { define_method(:execute) { server.call(:broken_report) } })
      allow(chat.provider).to receive(:complete).and_return(tool_call('report', {}), answer)

      expect { chat.with_tools(Report).ask('Run it') }.to raise_error(RubyLLM::MCP::Error, 'Renderer crashed')
      expect(chat.pending_tasks).to be_empty
    end

    it 'refuses a new question while a task runs' do
      run_task('report')

      expect { chat.ask('Anything else?') }.to raise_error(RubyLLM::PendingToolCallsError, /waiting for their tasks/)
    end
  end

  it 'refuses two tools with the same name' do
    echo = Class.new(RubyLLM::Tool) do
      def self.tool_name = 'echo'
      def execute(text:) = text
    end

    chat.with_tools(echo).with_mcp(files)

    expect { chat.tools }.to raise_error(ArgumentError, /Two tools are named echo/)
  end

  describe 'deferred tools' do
    def rendered(chat)
      chat.render[:tools].to_h { |tool| [tool[:name], tool[:defer_loading]] }
    end

    it 'defers every tool of a server connected with defer: true' do
      chat.with_mcp(files, defer: true)

      expect(chat.deferred_tools.keys).to eq(chat.tools.keys)
      expect(rendered(chat)).to include('echo' => true, 'add' => true, 'tool_search_tool_bm25' => nil)
    end

    it 'defers the tools a server class declares' do
      files_class.defer :echo

      expect(chat.with_mcp(files).deferred_tools.keys).to eq([:echo])
    end

    it 'defers a tool class added to a server that defers itself' do
      deferred = Class.new(RubyLLM::Tool) do
        defer
        def self.tool_name = 'lookup'
        def execute = 'found'
      end
      files_class.tool deferred

      expect(chat.with_mcp(files).deferred_tools.keys).to eq([:lookup])
    end

    it 'offers declared tools up front with defer: false' do
      files_class.defer

      expect(chat.with_mcp(files, defer: false).deferred_tools).to be_empty
    end

    it 'forgets deferrals when the servers are disconnected' do
      chat.with_mcp(files, defer: true).with_mcp(nil).with_mcp(files)

      expect(chat.deferred_tools).to be_empty
    end

    it 'connects deferred servers declared on an agent' do
      server = files
      agent = Class.new(RubyLLM::Agent) do
        model model_for(:anthropic)
        mcp server, defer: true
      end

      expect(agent.chat.deferred_tools.keys).to include(:echo, :add)
    end
  end

  it 'disconnects servers with nil' do
    chat.with_mcp(files).with_mcp(nil)

    expect(chat.mcp).to be_empty
    expect(chat.tools).to be_empty
  end

  it 'connects servers declared on an agent' do
    model_id = model_for(:anthropic)
    agent = Class.new(RubyLLM::Agent) do
      model model_id
      inputs :server
      mcp { server }
    end

    expect(agent.chat(server: files).mcp.files).to be(files)
  end
end
