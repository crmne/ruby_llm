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
