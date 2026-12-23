# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:builds) { {} }
  let(:resumes) { [] }

  let(:run_tests) do
    finished = builds
    calls = resumes
    Class.new(RubyLLM::Tool) do
      background
      description 'Runs the test suite'
      define_method(:name) { 'run_tests' }
      define_method(:execute) do
        RubyLLM::Task.new(status_message: 'Build 12 started. The tests are still running.', data: { build_id: 12 })
      end
      define_method(:resume) do |task, **|
        calls << task.data
        finished.fetch(task.data['build_id'], task)
      end
    end
  end

  def call_message(id, name, arguments = {})
    RubyLLM::Message.new(role: :assistant, content: '',
                         tool_calls: { id => RubyLLM::ToolCall.new(id:, name:, arguments:) })
  end

  def reply(text)
    RubyLLM::Message.new(role: :assistant, content: text, finish_reason: :stop)
  end

  def chat_with(*responses, background: true, tools: [])
    chat = RubyLLM.chat(model: 'claude-haiku-5-5', provider: :anthropic).with_tools(run_tests, *tools)
    allow(chat.provider).to receive(:background_tool_calls?).and_return(background)
    requests = []
    allow(chat.provider).to receive(:complete) do |messages, **options|
      requests << [messages.map(&:dup), options[:tools].keys]
      responses.shift
    end
    [chat, requests]
  end

  def run_tests_class = run_tests

  it 'declares the tool as running in the background' do
    expect(run_tests.background?).to be(true)
    expect(run_tests.new.background?).to be(true)
    expect(Class.new(RubyLLM::Tool).new.background?).to be(false)
    expect(Class.new(run_tests).background?).to be(true)
  end

  it 'tells the model the call is running and goes on while it runs' do
    chat, requests = chat_with(call_message('call_1', 'run_tests'), reply('The tests are running.'))

    expect(chat.ask('Run the tests').content).to eq('The tests are running.')

    first = chat.messages.find(&:tool_result?)
    expect(first).to have_attributes(background?: true, finish_reason: :background,
                                     content: 'Build 12 started. The tests are still running.')
    expect(requests.last.first.last).to be_background
    expect(chat).to be_waiting
    expect(chat).not_to be_complete
    expect(chat.pending_tasks.sole).to have_attributes(status: :working, data: { 'build_id' => 12 },
                                                       tool_call: have_attributes(name: 'run_tests'))
  end

  it 'gives the model the result once the call finishes, in a later round' do
    chat, requests = chat_with(call_message('call_1', 'run_tests'), reply('The tests are running.'),
                               reply('One test failed: test_login.'))
    chat.ask('Run the tests')
    expect(resumes).to be_empty

    chat.complete
    expect(chat).to be_waiting
    expect(requests.size).to eq(2)

    builds[12] = '227 passed, 1 failed: test_login'
    added = []
    chat.before_message { added << chat.messages.size }
    expect(chat.complete.content).to eq('One test failed: test_login.')
    expect(added).to eq([4, 5])
    expect(requests.last.first.select(&:tool_result?).map(&:background?)).to eq([true, false])

    results = chat.messages.select(&:tool_result?)
    expect(results.map { |message| [message.provider_call_id, message.background?] })
      .to eq([['call_1', true], ['call_1', false]])
    expect(results.last.content).to eq('227 passed, 1 failed: test_login')
    expect(chat.messages.map(&:role)).to eq(%i[user assistant tool assistant tool assistant])
    expect(chat).not_to be_waiting
    expect(chat).to be_complete
    expect(chat.pending_tasks).to be_empty
    expect(resumes.size).to eq(2)
  end

  it 'polls once for a direct follow-up after an assistant reply while the task still runs' do
    chat, requests = chat_with(call_message('call_1', 'run_tests'), reply('Running.'), reply('Still running.'))
    chat.ask('Run the tests')

    expect(chat.ask('How did the tests go?').content).to eq('Still running.')
    expect(resumes.size).to eq(1)
    expect(requests.size).to eq(3)
    expect(chat).to be_waiting
  end

  it 'keeps a call approved with changed arguments in the background, and notes the arguments on both results' do
    resumed = []
    test_branch = Class.new(RubyLLM::Tool) do
      background
      requires_approval
      description 'Runs the test suite of a branch'
      parameter :branch
      define_method(:name) { 'test_branch' }
      define_method(:execute) { |branch:| RubyLLM::Task.new(status_message: "Testing #{branch}.", data: { branch: }) }
      define_method(:resume) do |task, branch:|
        resumed << branch
        "#{task.data['branch']} is green"
      end
    end
    chat, = chat_with(call_message('call_1', 'test_branch', { 'branch' => 'main' }), reply('The tests are running.'),
                      reply('The branch is green.'), tools: [test_branch])
    chat.ask('Test main')
    note = 'The user approved this call with changed arguments: {"branch":"release"}'

    chat.approve(chat.pending_questions.first.id, arguments: { branch: 'release' }).complete

    expect(chat.messages.find(&:tool_result?)).to have_attributes(background?: true,
                                                                  content: "Testing release.\n\n#{note}")
    expect(chat).to be_waiting
    expect(chat.complete.content).to eq('The branch is green.')
    expect(chat.messages.reverse.find(&:tool_result?)).to have_attributes(background?: false,
                                                                          content: "release is green\n\n#{note}")
    expect(resumed).to eq(['release'])
  end

  it 'resumes the call each round while the model works, once a response came since its last result' do
    lookup = Class.new(RubyLLM::Tool) do
      define_method(:name) { 'lookup' }
      define_method(:execute) { 'found' }
    end
    chat, = chat_with(call_message('call_1', 'run_tests'), call_message('call_2', 'lookup'), reply('Both done.'),
                      tools: [lookup])
    builds[12] = 'all green'

    expect(chat.ask('Run the tests and look it up').content).to eq('Both done.')
    expect(chat.messages.map { |message| [message.role, message.background?] }).to eq(
      [[:user, false], [:assistant, false], [:tool, true], [:assistant, false], [:tool, false], [:tool, false],
       [:assistant, false]]
    )
    expect(resumes.size).to eq(1)
  end

  it 'offers a wait tool that pauses the chat until a result arrives' do
    chat, requests = chat_with(call_message('call_1', 'run_tests'), call_message('call_2', 'wait'),
                               reply('One test failed.'))

    chat.ask('Run the tests')
    expect(requests.first.last).to include(:wait)
    expect(chat).to be_waiting
    expect(chat.pending_tasks.map { |task| task.tool_call.name }).to contain_exactly('wait', 'run_tests')

    builds[12] = '227 passed, 1 failed'
    expect(chat.complete.content).to eq('One test failed.')
    answers = chat.messages.select(&:tool_result?).drop(1)
                  .to_h { |message| [message.provider_call_id, message.content] }
    expect(answers).to eq('call_1' => '227 passed, 1 failed', 'call_2' => 'A result arrived.')
  end

  it 'answers a wait at once when no call is running' do
    chat, = chat_with(call_message('call_2', 'wait'), reply('Nothing to wait for.'))

    chat.ask('Wait')

    expect(chat.messages.find(&:tool_result?).content).to eq('No call is running.')
  end

  it 'ends the wait when the person sends a message, so the model answers it' do
    chat, = chat_with(call_message('call_1', 'run_tests'), call_message('call_2', 'wait'), reply('Still running.'))
    chat.ask('Run the tests')

    added = []
    chat.before_message { added << chat.messages.size }

    expect(chat.ask('How long will it take?').content).to eq('Still running.')
    wait_index = chat.messages.index { |message| message.tool_result? && message.provider_call_id == 'call_2' }
    expect(added.first).to eq(wait_index)
    expect(chat.pending_tasks.map { |task| task.tool_call.name }).to eq(['run_tests'])
    wait_answer = chat.messages.find { |message| message.provider_call_id == 'call_2' }
    expect(wait_answer.content).to start_with('No news.')
    expect(chat.messages.last(2).first).to have_attributes(role: :user, content: 'How long will it take?')
  end

  it 'pauses the call as any task on a provider that cannot take its result later' do
    chat, requests = chat_with(call_message('call_1', 'run_tests'), reply('Done'), background: false)

    chat.ask('Run the tests')

    expect(chat).to be_waiting
    expect(chat.messages.none?(&:tool_result?)).to be(true)
    expect(requests.first.last).not_to include(:wait)
  end

  it 'sends a provider that takes one result per call the final result in place of the first' do
    chat, requests = chat_with(call_message('call_1', 'run_tests'), reply('Running.'), reply('Green.'),
                               reply('Anything else?'))
    chat.ask('Run the tests')
    builds[12] = 'all green'
    chat.complete
    allow(chat.provider).to receive(:background_tool_calls?).and_return(false)

    chat.ask('Thanks')

    sent = requests.last.first
    expect(sent.select(&:tool_result?).map(&:content)).to eq(['all green'])
    expect(sent.map(&:role)).to eq(%i[user assistant tool assistant assistant user])
  end

  it 'leaves a background result alone once its call has no task on record' do
    chat, = chat_with(reply('Noted.'))
    chat.add_message(call_message('call_1', 'run_tests'))
    chat.add_message(role: :tool, content: 'Started.', tool_call_id: 'call_1', finish_reason: :background)
    chat.add_message(reply('The tests are running.'))

    expect(chat).not_to be_waiting
    expect(chat.pending_tasks).to be_empty
  end

  it 'delivers a finished result in a later round when saving it failed' do
    chat, = chat_with(call_message('call_1', 'run_tests'), reply('The tests are running.'), reply('Green.'))
    chat.ask('Run the tests')
    builds[12] = 'all green'
    allow(chat).to receive(:add_tool_result_message).and_call_original
    allow(chat).to receive(:add_tool_result_message).with(anything, 'all green').and_raise(IOError, 'disk full')

    expect { chat.complete }.to raise_error(IOError, 'disk full')

    allow(chat).to receive(:add_tool_result_message).and_call_original
    expect(chat.complete.content).to eq('Green.')
    expect(chat.messages.select(&:tool_result?).map(&:content).last).to eq('all green')
    expect(chat.pending_tasks).to be_empty
  end

  it 'lets the chat go on after a cancel stops a delivery' do
    chat, = chat_with(call_message('call_1', 'run_tests'), reply('The tests are running.'), reply('Green.'))
    chat.ask('Run the tests')
    builds[12] = 'all green'

    chat.cancel
    expect { chat.complete }.to raise_error(RubyLLM::CancelledError)

    expect(chat.complete.content).to eq('Green.')
  end

  it 'asks the person a question from resume, and resumes the call once they answer' do
    asked = Class.new(RubyLLM::Tool) do
      background
      define_method(:name) { 'deploy' }
      define_method(:execute) { RubyLLM::Task.new(status_message: 'Deploy 7 queued', data: { 'deploy' => 7 }) }
      define_method(:resume) do |_task, **|
        region = ask('Which region?', choices: %w[eu us])
        "Deployed to #{region}"
      end
    end
    chat, = chat_with(call_message('call_1', 'deploy'), reply('Deploying.'), reply('Deployed.'), tools: [asked])
    chat.ask('Deploy')

    chat.complete
    question = chat.pending_questions.sole
    expect(question.tool_call.name).to eq('deploy')
    expect(chat).to be_waiting
    chat.complete
    expect(chat.pending_questions.sole.id).to eq(question.id)

    chat.answer(question, 'eu')
    expect(chat.complete.content).to eq('Deployed.')
    expect(chat.messages.select(&:tool_result?).map(&:content).last).to eq('Deployed to eu')
  end

  it 'lists the question of a background call before the approval of a call the model made later' do
    asked = Class.new(RubyLLM::Tool) do
      background
      define_method(:name) { 'deploy' }
      define_method(:execute) { RubyLLM::Task.new(status_message: 'Deploy 7 queued', data: { 'deploy' => 7 }) }
      define_method(:resume) { |_task, **| "Deployed to #{ask('Which region?', choices: %w[eu us])}" }
    end
    wipe = Class.new(RubyLLM::Tool) do
      requires_approval
      define_method(:name) { 'wipe' }
      define_method(:execute) { 'wiped' }
    end
    chat, = chat_with(call_message('call_1', 'deploy'), call_message('call_2', 'wipe'), tools: [asked, wipe])
    chat.ask('Deploy, then wipe the cache')
    chat.complete

    expect(chat.pending_questions.map { |question| question.tool_call.name }).to eq(%w[deploy wipe])
  end

  it 'waits for a response from the model before a result follows the one that said the call runs' do
    lookup = Class.new(RubyLLM::Tool) do
      define_method(:name) { 'lookup' }
      define_method(:execute) { 'found' }
    end
    both = RubyLLM::Message.new(role: :assistant, content: '', tool_calls: {
                                  'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'run_tests', arguments: {}),
                                  'call_2' => RubyLLM::ToolCall.new(id: 'call_2', name: 'lookup', arguments: {})
                                })
    chat, = chat_with(both, reply('Looked it up.'), tools: [lookup])
    builds[12] = 'all green'
    tool_results = []
    chat.after_tool_result { |result| tool_results << result }

    chat.ask('Run the tests and look it up')

    expect(chat.messages.map { |message| [message.role, message.background?] })
      .to eq([[:user, false], [:assistant, false], [:tool, true], [:tool, false], [:assistant, false]])
    expect(tool_results).to eq(['Build 12 started. The tests are still running.', 'found'])
  end

  context 'when the round that started a background call ends the turn' do
    let(:file_ticket) do
      Class.new(RubyLLM::Tool) do
        define_method(:name) { 'file_ticket' }
        define_method(:execute) { halt 'Filed.' }
      end
    end

    def round(*names)
      calls = names.each_with_index.to_h do |name, index|
        ["call_#{index}", RubyLLM::ToolCall.new(id: "call_#{index}", name:, arguments: {})]
      end
      RubyLLM::Message.new(role: :assistant, content: '', tool_calls: calls)
    end

    def cancelled_chat
      file_ticket.requires_approval
      chat, requests = chat_with(round('run_tests', 'file_ticket'), reply('Green.'), tools: [file_ticket])
      chat.ask('Run the tests and file a ticket')
      chat.cancel
      expect { chat.complete }.to raise_error(RubyLLM::CancelledError)
      [chat, requests]
    end

    it 'keeps polling after a halt and sends just the final results with the next question' do
      calls = round('run_tests', 'file_ticket', 'run_tests')
      chat, requests = chat_with(calls, reply('Green.'), tools: [file_ticket])
      chat.ask('Run the tests and file a ticket')

      chat.complete
      expect(chat).to be_waiting
      builds[12] = 'all green'
      expect(chat.complete).to be_halted
      expect(resumes.size).to eq(4)
      expect(chat.pending_tasks).to be_empty
      expect(requests.size).to eq(1)

      chat.ask('How did the tests go?')
      expect(requests.last.first.select(&:tool_result?).map(&:content)).to eq(['all green', 'Filed.', 'all green'])
    end

    it 'gives a direct follow-up the finished result after a halt' do
      chat, requests = chat_with(round('file_ticket', 'run_tests'), reply('Green.'), tools: [file_ticket])
      chat.ask('File a ticket and run the tests')
      builds[12] = 'all green'

      expect(chat.ask('How did the tests go?').content).to eq('Green.')
      expect(requests.size).to eq(2)
      expect(requests.last.first.select(&:tool_result?).map(&:content)).to eq(['Filed.', 'all green'])
      expect(requests.last.first.last).to have_attributes(role: :user, content: 'How did the tests go?')
      expect(resumes.size).to eq(1)
      expect(chat).to be_complete
    end

    it 'gives a direct follow-up the finished result after cancellation' do
      chat, requests = cancelled_chat
      builds[12] = 'all green'

      expect(chat.ask('How did the tests go?').content).to eq('Green.')
      expect(requests.size).to eq(2)
      expect(requests.last.first.select(&:tool_result?).map(&:content)).to match(['all green', /did not finish/])
      expect(resumes.size).to eq(1)
      expect(chat).to be_complete
    end

    it 'polls only once for a direct follow-up while the task is still running' do
      chat, requests = cancelled_chat
      chat.ask_later('How did the tests go?')
      expect(resumes).to be_empty

      chat.complete

      expect(resumes.size).to eq(1)
      expect(requests.size).to eq(2)
      expect(requests.last.first.count(&:background?)).to eq(1)
      expect(chat).to be_waiting
    end

    it 'gives a provider taking one result per call the finished result with the follow-up' do
      chat, requests = cancelled_chat
      builds[12] = 'all green'
      allow(chat.provider).to receive(:background_tool_calls?).and_return(false)
      chat.queue('Include the numbers', steer: false)

      expect(chat.ask('How did the tests go?').content).to eq('Green.')
      expect(requests.size).to eq(2)
      expect(requests.last.first.select(&:tool_result?).map(&:content)).to match(['all green', /did not finish/])
      expect(requests.last.first.last(2).map(&:content)).to eq(['Include the numbers', 'How did the tests go?'])
      expect(chat.queued_messages).to be_empty
    end

    it 'polls before an in-place summary of a direct follow-up after a halt' do
      calls = round('run_tests', 'file_ticket')
      chat, requests = chat_with(calls, reply('Earlier turns.'), reply('Green.'), tools: [file_ticket])
      chat.add_message(role: :user, content: 'Remember the branch name')
      chat.add_message(role: :assistant, content: 'Noted.', input_tokens: 200)
      chat.ask('Run the tests and file a ticket')
      builds[12] = 'all green'
      chat.with_compaction(at: 10, model: chat.model)

      expect(chat.ask('How did the tests go?').content).to eq('Green.')
      expect(requests.size).to eq(3)
      expect(requests[1].first.select(&:tool_result?).map(&:content)).to eq(['all green', 'Filed.'])
      expect(requests.last.first.select(&:tool_result?).map(&:content)).to eq(['all green', 'Filed.'])
      expect(resumes.size).to eq(1)
    end

    it 'checks again on a single step after a poll left the cancelled turn stopped' do
      chat, requests = cancelled_chat
      chat.complete
      builds[12] = 'all green'

      chat.ask_later('How did the tests go?')
      expect(chat.step.content).to eq('Green.')
      expect(requests.last.first.select(&:tool_result?).map(&:content)).to match(['all green', /did not finish/])
      expect(resumes.size).to eq(2)
    end

    it 'checks again in a copy made while the turn compacts' do
      chat, requests = chat_with(round('run_tests', 'file_ticket'), reply('Earlier turns.'), reply('Green.'),
                                 reply('Green.'), tools: [file_ticket])
      chat.add_message(role: :user, content: 'Remember the branch name')
      chat.add_message(role: :assistant, content: 'Noted.', input_tokens: 200)
      chat.ask('Run the tests and file a ticket')
      copy = nil
      chat.with_compaction(at: 10, model: chat.model)
      chat.after_message { |message| copy ||= chat.dup if message.compaction? }
      chat.ask('How did the tests go?')
      builds[12] = 'all green'

      expect { copy.with_compaction(false).step }.to change { copy.pending_tasks.size }.from(1).to(0)
      expect(requests.last.first.select(&:tool_result?).map(&:content)).to eq(['all green', 'Filed.'])
    end

    it 'collects the result without restarting a cancelled turn' do
      chat, requests = cancelled_chat
      builds[12] = 'all green'

      chat.complete

      expect(chat.pending_tasks).to be_empty
      expect(chat).to be_complete
      expect(requests.size).to eq(1)
      expect(chat.messages.select(&:tool_result?).map(&:background?)).to eq([true, false, false])
    end

    it 'keeps a cancelled turn stopped when its instructions change' do
      chat, requests = cancelled_chat
      builds[12] = 'all green'
      chat.with_instructions('Be brief.')
      chat.complete

      expect(chat.pending_tasks).to be_empty
      expect(requests.size).to eq(1)
    end

    it 'keeps a turn cancelled in the middle of a reply stopped when the result arrives' do
      partial = RubyLLM::Message.new(role: :assistant, content: 'They are', finish_reason: :cancelled)
      chat, requests = chat_with(round('run_tests'), partial, reply('Green.'))
      chat.ask('Run the tests')
      builds[12] = 'all green'
      chat.complete

      expect(chat.pending_tasks).to be_empty
      expect(chat).to be_complete
      expect(requests.size).to eq(2)

      expect(chat.ask('How did the tests go?').content).to eq('Green.')
      expect(requests.last.first.select(&:tool_result?).map(&:content)).to include('all green')
    end

    it 'answers a queued message with the result after cancellation' do
      chat, requests = cancelled_chat
      builds[12] = 'all green'
      chat.queue('How did the tests go?')

      expect(chat.complete.content).to eq('Green.')
      expect(chat.queued_messages).to be_empty
      expect(requests.last.first.select(&:tool_result?).map(&:content)).to match(['all green', /did not finish/])
    end
  end

  it 'offers no wait tool without a background tool or a running call' do
    lookup = Class.new(RubyLLM::Tool) do
      define_method(:name) { 'lookup' }
      define_method(:execute) { 'found' }
    end
    chat = RubyLLM.chat(model: 'claude-haiku-5-5', provider: :anthropic).with_tools(lookup)
    allow(chat.provider).to receive(:background_tool_calls?).and_return(true)

    expect(chat.tools.keys).to eq([:lookup])
  end

  it 'answers a wait the model calls with the call it starts, and waits once the model heard of it' do
    both = RubyLLM::Message.new(role: :assistant, content: '', tool_calls: {
                                  'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'run_tests', arguments: {}),
                                  'call_2' => RubyLLM::ToolCall.new(id: 'call_2', name: 'wait', arguments: {})
                                })
    chat, = chat_with(both, call_message('call_3', 'wait'), reply('Green.'))

    chat.ask('Run the tests and wait')

    expect(chat.messages.find { |message| message.provider_call_id == 'call_2' && message.tool_result? }.content)
      .to eq(RubyLLM::Tools::Wait::STARTED)
    expect(chat).to be_waiting
    expect(chat.pending_tasks.map { |task| task.tool_call.name }).to contain_exactly('wait', 'run_tests')

    builds[12] = 'all green'
    expect(chat.complete.content).to eq('Green.')
  end

  it 'keeps waiting after an earlier result, until another arrives' do
    chat, = chat_with(call_message('call_1', 'run_tests'), call_message('call_3', 'run_tests'),
                      call_message('call_2', 'wait'), reply('Done.'))
    builds[12] = 'all green'

    chat.ask('Run the tests twice')

    expect(chat.messages.select(&:tool_result?).map { |message| [message.provider_call_id, message.background?] })
      .to eq([['call_1', true], ['call_3', true], ['call_1', false]])
    expect(chat).to be_waiting
  end

  it 'pauses a person behind a paused task that is not a wait' do
    approve = Class.new(RubyLLM::Tool) do
      define_method(:name) { 'approve' }
      define_method(:execute) { RubyLLM::Task.new(status_message: 'Waiting for a reviewer') }
    end
    chat, = chat_with(call_message('call_1', 'approve'), tools: [approve])
    chat.ask('Ship it')

    expect { chat.ask('Any news?') }.to raise_error(RubyLLM::PendingToolCallsError)
    expect(chat.messages.none?(&:tool_result?)).to be(true)
  end

  it 'leaves other tool results in place for a provider that takes one result per call' do
    lookup = Class.new(RubyLLM::Tool) do
      define_method(:name) { 'lookup' }
      define_method(:execute) { 'found' }
    end
    chat, requests = chat_with(call_message('call_1', 'run_tests'), call_message('call_2', 'lookup'),
                               reply('Looked it up.'), reply('Anything else?'), tools: [lookup])
    chat.ask('Run the tests and look it up')
    allow(chat.provider).to receive(:background_tool_calls?).and_return(false)

    chat.ask('Thanks')

    expect(requests.last.first.select(&:tool_result?).map(&:content))
      .to eq(['Build 12 started. The tests are still running.', 'found'])
  end
end
