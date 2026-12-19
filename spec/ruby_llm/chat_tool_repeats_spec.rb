# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:runs) { [] }
  let(:chat) { described_class.new(model: model_for(:anthropic)).with_tools(lookup, counter) }

  let(:lookup) do
    ran = runs
    Class.new(RubyLLM::Tool) do
      define_singleton_method(:tool_name) { 'lookup' }
      define_method(:execute) do |query:, page: 1|
        ran << [:lookup, query, page]
        "No results for #{query}"
      end
    end
  end

  let(:counter) do
    ran = runs
    Class.new(RubyLLM::Tool) do
      define_singleton_method(:tool_name) { 'counter' }
      define_method(:execute) do
        ran << [:counter]
        "Count: #{ran.count([:counter])}"
      end
    end
  end

  let(:charge) do
    ran = runs
    Class.new(RubyLLM::Tool) do
      define_singleton_method(:tool_name) { 'charge' }
      requires_approval
      define_method(:execute) do
        ran << [:charge]
        'Declined by the bank'
      end
    end
  end

  def calls(name = 'lookup', **arguments)
    id = "call_#{SecureRandom.hex(4)}"
    arguments = { 'query' => 'ruby' } if name == 'lookup' && arguments.empty?
    RubyLLM::Message.new(role: :assistant, content: '',
                         tool_calls: { id => RubyLLM::ToolCall.new(id:, name:, arguments:) })
  end

  def answer
    RubyLLM::Message.new(role: :assistant, content: 'done', input_tokens: 1, output_tokens: 1)
  end

  def replying(*replies)
    allow(chat.provider).to receive(:complete).and_return(*replies)
  end

  def results
    chat.messages.select(&:tool_result?).map(&:content)
  end

  def repeated(name, times)
    { error: "This call didn't run: #{name} returned the same result for these arguments the last #{times} " \
             "#{times == 1 ? 'time' : 'times'}. Use that result, change the arguments, or answer." }.to_json
  end

  describe 'with_tool_options(repeats:)' do
    it 'is off by default and keeps the limit beside the other options' do
      expect(chat.tool_options[:repeats]).to be_nil
      expect(chat.with_tool_options(repeats: 3, rounds: 25)).to be(chat)
      expect(chat.tool_options).to include(repeats: 3, rounds: 25)
    end

    it 'carries over to a copy and resets with nil' do
      expect(chat.with_tool_options(repeats: 3).dup.tool_options[:repeats]).to eq(3)
      expect(chat.with_tool_options(repeats: nil).tool_options[:repeats]).to be_nil
    end

    [0, -1, 1.5, '3', true].each do |value|
      it "refuses #{value.inspect}" do
        expect { chat.with_tool_options(repeats: value) }
          .to raise_error(ArgumentError, "Invalid repeats value: #{value.inspect}. Valid values are positive integers")
      end
    end

    it 'lets the model repeat a call without a limit' do
      replying(calls, calls, calls, calls, answer)

      chat.ask('Find it')

      expect(runs.size).to eq(4)
    end
  end

  describe 'a repeated call' do
    before { chat.with_tool_options(repeats: 2) }

    it 'gets an error result instead of running once it returned the same result that many times' do
      replying(calls, calls, calls, answer)

      expect(chat.ask('Find it').content).to eq('done')
      expect(runs).to eq([[:lookup, 'ruby', 1], [:lookup, 'ruby', 1]])
      expect(results).to eq(['No results for ruby', 'No results for ruby', repeated('lookup', 2)])
    end

    it 'stops every repeat that follows' do
      replying(calls, calls, calls, calls, answer)

      chat.ask('Find it')

      expect(runs.size).to eq(2)
      expect(results.last(2)).to eq([repeated('lookup', 2)] * 2)
    end

    it 'says time for a limit of one' do
      replying(calls, calls, answer)

      chat.with_tool_options(repeats: 1).ask('Find it')

      expect(results.last).to eq(repeated('lookup', 1))
    end

    it 'runs while the results change' do
      replying(calls('counter'), calls('counter'), calls('counter'), answer)

      chat.ask('Count')

      expect(results).to eq(['Count: 1', 'Count: 2', 'Count: 3'])
    end

    it 'runs with other arguments' do
      replying(calls, calls, calls(query: 'ruby', page: 2), answer)

      chat.ask('Find it')

      expect(runs.last).to eq([:lookup, 'ruby', 2])
    end

    it 'matches arguments whatever their key order' do
      replying(calls(query: 'ruby', page: 1), calls(page: 1, query: 'ruby'), calls(query: 'ruby', page: 1), answer)

      chat.ask('Find it')

      expect(runs.size).to eq(2)
    end

    it 'matches arguments that hold lists and nested objects' do
      filters = { 'tags' => %w[gem rails], 'range' => { 'to' => 2, 'from' => 1 } }
      replying(calls(query: 'ruby', page: filters), calls(page: filters.reverse_each.to_h, query: 'ruby'),
               calls(query: 'ruby', page: filters), answer)

      chat.ask('Find it')

      expect(runs.size).to eq(2)
    end

    it 'starts a new count with a new user message' do
      replying(calls, calls, answer, calls, answer)

      chat.ask('Find it')
      chat.ask('Try once more')

      expect(runs.size).to eq(3)
    end

    it 'does not ask for approval' do
      chat.with_tools(charge)
      replying(calls('charge'), calls('charge'), answer)

      chat.with_tool_options(repeats: 1).ask('Pay')
      expect(chat.pending_questions.size).to eq(1)
      chat.pending_questions.sole.approve
      chat.complete

      expect(chat.pending_questions).to be_empty
      expect(runs).to eq([[:charge]])
      expect(results.last).to eq(repeated('charge', 1))
    end

    it 'asks for approval of a first call' do
      chat.with_tools(charge).with_tool_options(repeats: nil)
      replying(calls('charge'), answer)

      chat.ask('Pay')

      expect(chat.pending_questions.size).to eq(1)
    end

    it 'writes each answer as a message, with its callbacks' do
      replying(calls, calls, calls, answer)
      before = 0
      chat.before_message { before += 1 }

      chat.ask('Find it')

      expect(before).to eq(7)
    end

    it 'stops before answering a repeat once the chat is cancelled' do
      both = RubyLLM::Message.new(role: :assistant, content: '', tool_calls: {
                                    'call_a' => RubyLLM::ToolCall.new(id: 'call_a', name: 'counter', arguments: {}),
                                    'call_b' => RubyLLM::ToolCall.new(id: 'call_b', name: 'lookup',
                                                                      arguments: { 'query' => 'ruby' })
                                  })
      replying(calls, calls, both, answer)
      chat.after_tool_result { |result| chat.cancel if result == 'Count: 1' }

      expect { chat.ask('Find it') }.to raise_error(RubyLLM::CancelledError)
      expect(results).not_to include(repeated('lookup', 2))
    end

    it 'answers the repeat beside the other calls of a response' do
      id = 'call_both'
      both = RubyLLM::Message.new(role: :assistant, content: '', tool_calls: {
                                    "#{id}_1" => RubyLLM::ToolCall.new(id: "#{id}_1", name: 'lookup',
                                                                       arguments: { 'query' => 'ruby' }),
                                    "#{id}_2" => RubyLLM::ToolCall.new(id: "#{id}_2", name: 'counter', arguments: {})
                                  })
      replying(calls, calls, both, answer)

      chat.ask('Find it')

      expect(results.last(2)).to contain_exactly(repeated('lookup', 2), 'Count: 1')
    end
  end

  describe 'what counts as the same call and result' do
    before { chat.with_tool_options(repeats: 2) }

    def tool(name, &action)
      ran = runs
      Class.new(RubyLLM::Tool) do
        define_singleton_method(:tool_name) { name }
        define_method(:execute) { |**| action.call(ran << [name.to_sym]) }
      end
    end

    it 'tells an object from a list in the arguments' do
      replying(calls(query: 'ruby', page: {}), calls(query: 'ruby', page: {}), calls(query: 'ruby', page: []), answer)

      chat.ask('Find it')

      expect(runs.size).to eq(3)
    end

    it 'runs a call whose results carry different files' do
      shot = tool('screenshot') { |ran| RubyLLM::Attachment.new(StringIO.new("png #{ran.size}"), filename: 'shot.png') }
      chat.with_tools(shot)
      replying(calls('screenshot'), calls('screenshot'), calls('screenshot'), answer)

      chat.ask('Watch the screen')

      expect(runs.size).to eq(3)
    end

    it 'compares long results whole, not by the start the model sees' do
      long = tool('report') { |ran| "#{'x' * 100}#{ran.size}" }
      same = tool('status') { 'y' * 100 }
      chat.with_tools(long, same).with_file_store(:memory, inline_limit: 50)
      replying(calls('report'), calls('report'), calls('report'), calls('status'), calls('status'), calls('status'),
               answer)

      chat.ask('Check')

      expect(runs).to eq(([[:report]] * 3) + ([[:status]] * 2))
    end

    [true, false].each do |store|
      it "counts a result naming a saved file it cannot read as new#{' without a file store' unless store}" do
        preview = "x\n\n[This result has 5 characters, so only the start is shown. All of it is in results/gone.txt: " \
                  'read more with read_file, or search it with search_files.]'
        chat.with_tools(tool('report') { preview })
        chat.with_file_store(:memory) if store
        replying(calls('report'), calls('report'), calls('report'), answer)

        chat.ask('Check')

        expect(runs.size).to eq(3)
      end
    end

    it 'leaves out calls the provider ran' do
      chat.add_message(role: :user, content: 'Find it')
      2.times do |index|
        id = "remote_#{index}"
        chat.add_message(role: :assistant, content: '', tool_calls: {
                           id => RubyLLM::ToolCall.new(id:, name: 'lookup', arguments: { 'query' => 'ruby' },
                                                       remote: true)
                         })
        chat.add_message(role: :tool, content: 'Approved', tool_call_id: id)
      end
      replying(calls, answer)

      chat.complete

      expect(runs).to eq([[:lookup, 'ruby', 1]])
    end

    it 'leaves out denied calls, so a later call asks again' do
      chat.with_tools(charge)
      replying(calls('charge'), calls('charge'), calls('charge'), answer)

      chat.ask('Pay')
      2.times do
        chat.pending_questions.sole.decline
        chat.complete
      end

      expect(chat.pending_questions.size).to eq(1)
    end

    it 'keeps leaving out its own answers when the limit changes' do
      replying(calls, calls, calls, calls, calls, calls, answer)
      chat.after_message do
        chat.with_tool_options(repeats: 3) if results.count(repeated('lookup', 2)) == 3
      end

      chat.ask('Find it')

      expect(runs.size).to eq(3)
    end

    def batch(*tool_calls)
      id = SecureRandom.hex(4)
      indexed = tool_calls.each_with_index.to_h do |(name, arguments), index|
        ["#{id}_#{index}", RubyLLM::ToolCall.new(id: "#{id}_#{index}", name:, arguments:)]
      end
      RubyLLM::Message.new(role: :assistant, content: '', tool_calls: indexed)
    end

    it 'keeps its answers out of the chat\'s files, so they never count as results' do
      chat.with_file_store(:memory, inline_limit: 50)
      replying(calls, calls, calls, calls, answer)

      chat.ask('Find it')

      expect(runs.size).to eq(2)
      expect(results.last(2)).to eq([repeated('lookup', 2)] * 2)
    end

    it 'leaves out calls past the cap' do
      chat.with_tool_options(calls: 2)
      over = [['lookup', { 'query' => 'a' }], ['lookup', { 'query' => 'b' }], ['lookup', { 'query' => 'ruby' }]]
      replying(batch(*over), batch(*over), calls, answer)

      chat.ask('Find it')

      expect(runs.count([:lookup, 'ruby', 1])).to eq(1)
    end

    it 'leaves a malformed call to its own error' do
      malformed = RubyLLM::ToolCall.new(id: 'bad', name: 'counter', malformed_arguments: '[1')
      reply = RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { 'bad' => malformed })
      replying(calls('counter'), reply, answer)

      chat.with_tool_options(repeats: 1).ask('Count')

      expect(results.last).to include('Call counter again with a JSON object')
    end

    it 'compares results in the order they were written' do
      chat.add_message(role: :user, content: 'Find it')
      chat.add_message(batch(['lookup', { 'query' => 'ruby' }], ['lookup', { 'query' => 'ruby' }]))
      first, second = chat.messages.last.tool_calls.keys
      chat.add_message(role: :tool, content: 'A', tool_call_id: second)
      chat.add_message(role: :tool, content: 'B', tool_call_id: first)
      chat.add_message(calls)
      chat.add_message(role: :tool, content: 'B', tool_call_id: chat.messages.last.tool_calls.keys.sole)
      replying(calls, answer)

      chat.complete

      expect(runs).to be_empty
      expect(results.last).to eq(repeated('lookup', 2))
    end

    it 'reads no saved result of a call with other arguments' do
      chat.with_tools(tool('report') { 'x' * 100 }).with_file_store(:memory, inline_limit: 50)
      allow(chat.file_store).to receive(:read).and_call_original
      replying(calls('report', n: 1), calls('report', n: 2), calls('report', n: 3), answer)

      chat.ask('Check')

      expect(chat.file_store).not_to have_received(:read)
    end

    it 'tells tools apart by namespace and name, not by the two joined' do
      first = tool('c') { 'OK' }.tap { |tool| tool.namespace('a_b') }
      second = tool('b_c') { 'OK' }.tap { |tool| tool.namespace('a') }
      chat.with_tools(nil).with_tools(first).with_tool_options(repeats: 1)
      chat.after_message { |message| chat.with_tools(nil).with_tools(second) if message.tool_result? }
      replying(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: {
                                      'one' => RubyLLM::ToolCall.new(id: 'one', name: 'c', namespace: 'a_b')
                                    }),
               RubyLLM::Message.new(role: :assistant, content: '', tool_calls: {
                                      'two' => RubyLLM::ToolCall.new(id: 'two', name: 'b_c', namespace: 'a')
                                    }),
               answer)

      chat.ask('Go')

      expect(runs).to eq([[:c], [:b_c]])
    end

    it 'carries on a call that waits on a task when the limit drops' do
      resumed = []
      job = Class.new(RubyLLM::Tool) do
        define_singleton_method(:tool_name) { 'job' }
        define_method(:execute) do
          (@ran = @ran.to_i + 1) == 1 ? 'Queued' : RubyLLM::Task.new(status: :working, data: {})
        end
        define_method(:resume) do |_task, **|
          resumed << :job
          'Queued'
        end
      end
      replying(calls('job'), calls('job'), answer)
      chat.with_tools(job).ask('Run it')

      chat.with_tool_options(repeats: 1).complete

      expect(resumed).to eq([:job])
      expect(results).to eq(%w[Queued Queued])
    end

    it 'decides once for a round, whatever its callbacks change' do
      replying(calls, calls, batch(['counter', {}], ['lookup', { 'query' => 'ruby' }]), answer)
      chat.after_message { |message| chat.with_tool_options(repeats: nil) if message.content == 'Count: 1' }

      chat.ask('Find it')

      expect(runs.count([:lookup, 'ruby', 1])).to eq(2)
      expect(results.last).to eq(repeated('lookup', 2))
    end

    it 'decides again once the transcript is replaced' do
      chat.with_tool_options(repeats: 1).add_message(role: :user, content: 'Find it')
      replying(calls, calls)
      chat.generate
      chat.run_tools
      chat.generate
      chat.pending_questions
      question, _, _, pending = chat.messages
      other = calls(query: 'rails')
      chat.messages = [question, other,
                       RubyLLM::Message.new(role: :tool, content: 'None', tool_call_id: other.tool_calls.keys.sole),
                       pending]

      chat.run_tools

      expect(runs.size).to eq(2)
    end

    it 'counts a batch of calls once' do
      chat.with_tools(charge)
      batch = (1..3).to_h do |index|
        ["call_#{index}", RubyLLM::ToolCall.new(id: "call_#{index}", name: 'charge', arguments: { 'n' => index })]
      end
      replying(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: batch))
      allow(chat).to receive(:turn_tool_results).and_call_original

      chat.ask('Pay')
      chat.pending_questions

      expect(chat).to have_received(:turn_tool_results).once
    end
  end

  describe 'on an agent' do
    it 'takes repeats through the macro' do
      tool = lookup
      model_id = model_for(:anthropic)
      agent = Class.new(RubyLLM::Agent) do
        model model_id
        tools tool
        tool_options repeats: 1
      end.new
      allow(agent.chat.provider).to receive(:complete).and_return(calls, calls, answer)

      agent.ask('Find it')

      expect(agent.tool_options[:repeats]).to eq(1)
      expect(runs.size).to eq(1)
    end
  end
end
