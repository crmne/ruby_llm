# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:chat) { described_class.new(model: model_for(:anthropic)).with_tools(lookup) }

  let(:lookup) do
    Class.new(RubyLLM::Tool) do
      define_singleton_method(:tool_name) { 'lookup' }
      define_method(:execute) { 'found' }
    end
  end

  let(:charge) do
    Class.new(RubyLLM::Tool) do
      define_singleton_method(:tool_name) { 'charge' }
      requires_approval
      define_method(:execute) { 'charged' }
    end
  end

  let(:fallback_replies) { [] }

  before do
    allow(RubyLLM::Provider.resolve!(:openai)).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap do |provider|
        allow(provider).to receive(:complete) { answer.tap { |reply| fallback_replies << reply } }
      end
    end
  end

  def priced(total)
    tokens = RubyLLM::Tokens.new(input: 1, output: 1)
    { input_tokens: 1, output_tokens: 1, cost: RubyLLM::Cost.from_h({ total: }, tokens:) }
  end

  def unpriced
    { input_tokens: 1, output_tokens: 1, cost: RubyLLM::Cost.new(tokens: RubyLLM::Tokens.new(input: 1, output: 1)) }
  end

  def calls(name = 'lookup', spent: priced(0.1))
    id = "call_#{SecureRandom.hex(4)}"
    RubyLLM::Message.new(role: :assistant, content: '',
                         tool_calls: { id => RubyLLM::ToolCall.new(id:, name:, arguments: {}) }, **spent)
  end

  def answer(spent: priced(0.1))
    RubyLLM::Message.new(role: :assistant, content: 'done', **spent)
  end

  def looping(chat, spent: priced(0.1))
    replies = Array.new(12) { calls(spent:) }
    allow(chat.provider).to receive(:complete) { replies.shift || raise('The loop did not stop') }
  end

  def failing(chat, cost:)
    tokens = RubyLLM::Tokens.new(input: 1)
    allow(chat.provider).to receive(:complete) do |_messages, usage_recorder:, **|
      usage_recorder.call(RubyLLM::Accounting::Usage::Entry.new(
                            operation: :chat, provider: 'anthropic', model: chat.model.id, status: :failed,
                            tokens:, cost: RubyLLM::Cost.from_h(cost, tokens:)
                          ))
      raise RubyLLM::RateLimitError, 'busy'
    end
  end

  def fallback_looping
    allow(RubyLLM::Provider.resolve!(:openai)).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap do |provider|
        allow(provider).to receive(:complete) { calls.tap { |reply| fallback_replies << reply } }
      end
    end
  end

  def fallback_requests
    fallback_replies.length
  end

  def requests
    RSpec::Mocks.space.proxy_for(chat.provider).messages_arg_list.count
  end

  describe 'with_tool_options(cost:)' do
    it 'is off by default' do
      expect(chat.tool_options[:cost]).to be_nil
    end

    it 'keeps the limit beside the other options and returns the chat' do
      expect(chat.with_tool_options(cost: 0.5, rounds: 25)).to be(chat)
      expect(chat.tool_options).to include(cost: 0.5, rounds: 25)
    end

    it 'carries over to a copy of the chat' do
      expect(chat.with_tool_options(cost: 0.5).dup.tool_options[:cost]).to eq(0.5)
    end

    it 'takes whole dollars and decimals' do
      expect(chat.with_tool_options(cost: 2).tool_options[:cost]).to eq(2)
      expect(chat.with_tool_options(cost: BigDecimal('0.25')).tool_options[:cost]).to eq(BigDecimal('0.25'))
    end

    it 'resets with nil' do
      chat.with_tool_options(cost: 0.1).with_tool_options(cost: nil)
      allow(chat.provider).to receive(:complete).and_return(calls, calls, answer)

      expect(chat.ask('Go').content).to eq('done')
      expect(chat.tool_options[:cost]).to be_nil
    end

    [0, -1, Float::INFINITY, Float::NAN, Complex(1, 1), '0.5', true].each do |value|
      it "refuses #{value.inspect}" do
        expect { chat.with_tool_options(cost: value) }
          .to raise_error(ArgumentError,
                          "Invalid cost value: #{value.inspect}. Valid values are positive amounts in US dollars")
      end
    end

    it 'stays out of what the provider receives' do
      allow(chat.provider).to receive(:complete).and_return(answer)

      chat.with_tool_options(cost: 1).ask('Go')

      expect(chat.provider).to have_received(:complete)
        .with(anything, hash_including(tool_prefs: { choice: nil, calls: nil }))
    end
  end

  describe 'the limit' do
    it 'stops once the turn has spent it, before the next model call' do
      looping(chat.with_tool_options(cost: 0.25))

      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError)
      expect(requests).to eq(3)
    end

    it 'says the limit, the spend, and how to continue' do
      looping(chat.with_tool_options(cost: 0.25))

      expect { chat.ask('Go') }.to raise_error(
        RubyLLM::CostLimitError,
        'Reached the cost limit ($0.25) after spending $0.3. Every tool call has its result, so call complete ' \
        'to continue, or raise the limit with with_tool_options(cost:).'
      )
    end

    it 'stops when the turn spends exactly the limit' do
      looping(chat.with_tool_options(cost: 0.5), spent: priced(0.25))

      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError)
      expect(requests).to eq(2)
    end

    it 'stops when decimal costs add up to exactly the limit' do
      chat.with_tool_options(cost: 0.07)
      allow(chat.provider).to receive(:complete).and_return(calls(spent: priced(0.01)), calls(spent: priced(0.06)),
                                                            answer)

      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError, /after spending \$0\.07\./)
      expect(requests).to eq(2)
    end

    it 'is not a failed provider request' do
      expect(RubyLLM::CostLimitError.superclass).to eq(StandardError)
    end

    it 'leaves no tool call unanswered' do
      looping(chat.with_tool_options(cost: 0.15))

      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError)
      expect(chat.messages.map(&:role)).to eq(%i[user assistant tool assistant tool])
      expect(chat).not_to be_waiting
    end

    it 'lets the model answer within the limit' do
      allow(chat.with_tool_options(cost: 0.25).provider).to receive(:complete).and_return(calls, answer)

      expect(chat.ask('Go').content).to eq('done')
    end

    it 'does not stop a turn whose answer crosses the limit' do
      allow(chat.with_tool_options(cost: 0.25).provider).to receive(:complete)
        .and_return(calls, answer(spent: priced(1)))

      expect(chat.ask('Go').content).to eq('done')
    end

    it 'counts only the current turn' do
      allow(chat.with_tool_options(cost: 0.25).provider).to receive(:complete)
        .and_return(calls, answer, calls, answer)

      chat.ask('First')

      expect(chat.ask('Second').content).to eq('done')
      expect(chat.cost.total).to be_within(1e-9).of(0.4)
    end

    it 'counts the requests of a steering message that joins the turn' do
      replies = [answer, calls, calls, answer]
      allow(chat.with_tool_options(cost: 0.25).provider).to receive(:complete) do
        chat.queue('Use the EU file') if replies.size == 4
        replies.shift
      end

      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError)
      expect(requests).to eq(3)
    end

    it 'counts a summary written between rounds before the next request' do
      looping(chat.with_tool_options(cost: 0.25))
      summary = RubyLLM::Accounting::Usage::Entry.new(
        operation: :chat, provider: 'anthropic', model: chat.model.id, status: :succeeded,
        tokens: RubyLLM::Tokens.new(input: 1), cost: RubyLLM::Cost.from_h({ total: 0.2 },
                                                                          tokens: RubyLLM::Tokens.new(input: 1))
      )
      allow(chat).to receive(:compact_when_due).and_wrap_original do |original, **options|
        chat.usage_entries << summary if options[:between_rounds] && chat.usage_entries.one?
        original.call(**options)
      end

      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError)
      expect(requests).to eq(1)
    end

    it 'writes no summary between rounds once the limit is spent' do
      looping(chat.with_tool_options(cost: 0.15))
      summaries = 0
      allow(chat).to receive(:compact_when_due).and_wrap_original do |original, **options|
        summaries += 1 if options[:between_rounds]
        original.call(**options)
      end

      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError)
      expect(summaries).to eq(2)
    end

    it 'counts from zero when a new chat goes on with a turn' do
      chat.with_tool_options(cost: 0.15, rounds: 5).add_message(role: :user, content: 'Go')
      allow(chat.provider).to receive(:complete).and_return(calls, answer)

      expect(chat.continue_turn(recount: false).content).to eq('done')
    end

    it 'counts failed attempts the provider billed' do
      chat.with_tool_options(cost: 0.15)
      allow(chat.provider).to receive(:complete).and_return(calls, answer)
      failed = RubyLLM::Accounting::Usage::Entry.new(
        operation: :chat, provider: 'anthropic', model: chat.model.id, status: :failed,
        tokens: RubyLLM::Tokens.new(input: 1), cost: RubyLLM::Cost.from_h({ total: 0.1 },
                                                                          tokens: RubyLLM::Tokens.new(input: 1))
      )
      chat.before_message { chat.usage_entries << failed if chat.usage_entries.one? }

      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError)
    end

    it 'stops before a fallback once a failed attempt spent the limit' do
      failing(chat.with_tool_options(cost: 0.1).with_fallbacks(model_for(:openai)), cost: { total: 0.1 })

      expect { chat.ask('Go') }.to raise_error(
        an_instance_of(RubyLLM::CostLimitError).and(having_attributes(cause: a_kind_of(RubyLLM::RateLimitError)))
      )
      expect(fallback_requests).to eq(0)
    end

    it 'falls back after a failed attempt within the limit' do
      failing(chat.with_tool_options(cost: 0.1).with_fallbacks(model_for(:openai)), cost: { total: 0.05 })

      expect(chat.ask('Go').content).to eq('done')
      expect(fallback_requests).to eq(1)
    end

    it 'falls back after a failed attempt with no known cost' do
      failing(chat.with_tool_options(cost: 0.1).with_fallbacks(model_for(:openai)), cost: {})

      expect(chat.ask('Go').content).to eq('done')
      expect(fallback_requests).to eq(1)
    end

    it 'leaves a failed attempt with no known cost out of the turn' do
      failing(chat.with_tool_options(cost: 0.25).with_fallbacks(model_for(:openai)), cost: {})
      fallback_looping

      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError, /after spending \$0\.3\./)
      expect(fallback_requests).to eq(3)
    end

    it 'counts a failed attempt the provider billed toward a later round' do
      failing(chat.with_tool_options(cost: 0.25).with_fallbacks(model_for(:openai)), cost: { total: 0.05 })
      fallback_looping

      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError, /after spending \$0\.25\./)
      expect(fallback_requests).to eq(2)
    end

    it 'falls back without a limit, whatever the failed attempt cost' do
      failing(chat.with_fallbacks(model_for(:openai)), cost: {})

      expect(chat.ask('Go').content).to eq('done')
    end
  end

  describe 'an unknown cost' do
    it 'stops the turn instead of counting it as free' do
      looping(chat.with_tool_options(cost: 100), spent: unpriced)

      expect { chat.ask('Go') }.to raise_error(
        RubyLLM::CostLimitError,
        "Can't keep the turn within the cost limit ($100): a request's cost is unknown. Give its model a price " \
        'with config.price, or remove the limit with with_tool_options(cost: nil).'
      )
      expect(requests).to eq(1)
    end

    it 'does not matter without a limit' do
      allow(chat.provider).to receive(:complete).and_return(calls(spent: unpriced), answer(spent: unpriced))

      expect(chat.ask('Go').content).to eq('done')
    end

    it 'does not matter for a turn that asks once' do
      allow(chat.with_tool_options(cost: 1).provider).to receive(:complete).and_return(answer(spent: unpriced))

      expect(chat.ask('Go').content).to eq('done')
    end
  end

  describe 'counting' do
    it 'starts again on each complete' do
      looping(chat.with_tool_options(cost: 0.15))
      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError)

      expect { chat.complete }.to raise_error(RubyLLM::CostLimitError)
      expect(requests).to eq(4)
    end

    it 'lets complete keep going to the answer' do
      allow(chat.with_tool_options(cost: 0.1).provider).to receive(:complete).and_return(calls, answer)
      expect { chat.ask('Go') }.to raise_error(RubyLLM::CostLimitError)

      expect(chat.complete.content).to eq('done')
    end

    it 'starts again after a pause for a person' do
      chat.with_tools(charge).with_tool_options(cost: 0.25)
      allow(chat.provider).to receive(:complete).and_return(calls('charge'), calls, calls, calls, answer)

      chat.ask('Go')
      chat.pending_questions.sole.approve

      expect { chat.complete }.to raise_error(RubyLLM::CostLimitError)
      expect(requests).to eq(4)
    end

    it 'does not limit a loop driven with step' do
      looping(chat.with_tool_options(cost: 0.1))
      chat.ask_later('Go')

      6.times { chat.step }

      expect(chat.messages.count(&:tool_result?)).to eq(3)
    end

    it 'does not limit a fallback in a loop driven with step' do
      failing(chat.with_tool_options(cost: 0.1).with_fallbacks(model_for(:openai)), cost: { total: 0.1 })
      chat.ask_later('Go')

      expect(chat.step.content).to eq('done')
      expect(fallback_requests).to eq(1)
    end
  end

  describe 'on an agent' do
    it 'takes cost through the macro' do
      tool = lookup
      model_id = model_for(:anthropic)
      agent = Class.new(RubyLLM::Agent) do
        model model_id
        tools tool
        tool_options cost: 0.15
      end.new
      allow(agent.chat.provider).to receive(:complete) { calls }

      expect(agent.tool_options[:cost]).to eq(0.15)
      expect { agent.ask('Go') }.to raise_error(RubyLLM::CostLimitError)
    end
  end
end
