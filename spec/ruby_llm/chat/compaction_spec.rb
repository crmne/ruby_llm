# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat::Compaction do
  include_context 'with configured RubyLLM'

  let(:model) { RubyLLM.models.find(model_for(:openai), provider: :openai) }

  def message(role, content = "#{role} text", **)
    RubyLLM::Message.new(role:, content:, **)
  end

  def summary(kept:, left_out: 0)
    message(:assistant, 'Earlier summary.', raw_content: { 'object' => described_class::OBJECT,
                                                           'kept' => kept, 'left_out' => left_out })
  end

  describe '#threshold' do
    it 'is a share of the context window without at:' do
      expect(described_class.new({}, model).threshold).to eq((model.context_window * 0.6).to_i)
    end

    it 'is unknown for a model without a context window, so compaction is never due' do
      compaction = described_class.new({}, nil)

      expect(compaction.threshold).to be_nil
      expect(compaction.due?([message(:user), message(:assistant, 'Hi', input_tokens: 10**9)])).to be(false)
    end
  end

  describe '#plan' do
    it 'has nothing to summarize before the first question' do
      expect(described_class.new({ at: 10 }, model).plan([message(:system)])).to be_nil
    end

    it 'keeps the latest turns whole without a measured response to size them' do
      list = 6.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, "A#{turn}")] }

      plan = described_class.new({ at: 10 }, model).plan(list)

      expect(plan.covered.map(&:content)).to eq(%w[Q0 A0 Q1 A1])
      expect(plan.kept).to eq(8)
    end

    it 'starts where the latest summary stops covering' do
      earlier = 3.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, "A#{turn}")] }
      later = 4.times.flat_map { |turn| [message(:user, "R#{turn}"), message(:assistant, "B#{turn}")] }
      list = [*earlier, summary(kept: 2), *later]

      plan = described_class.new({ at: 10 }, model).plan(list)

      expect(plan.covered.map(&:content)).to eq(%w[Q2 A2])
    end
  end

  describe '#request' do
    it 'names files and tool calls, and carries the previous summary' do
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'lookup', arguments: { q: 'x' })
      covered = [message(:user, 'Look', attachments: [File.expand_path('../../fixtures/ruby.png', __dir__)]),
                 message(:assistant, '', tool_calls: { call.id => call })]

      system, ask = described_class.new({ instructions: 'Keep names.' }, model)
                                   .request([summary(kept: 0), *covered], covered)

      expect(system.content).to eq("Keep names.\n\n#{described_class::EARLIER_SUMMARY}\nEarlier summary.")
      expect(ask.content).to include('Attached: ruby.png', 'Called lookup (call_1) with {"q":"x"}')
      expect(ask.attachments).to be_empty
    end
  end

  describe '.view' do
    it 'replaces the results the summary leaves out with a note, and nothing else' do
      list = [message(:user, 'Q'), message(:tool, 'x' * 500, tool_call_id: 'call_1'), message(:assistant, 'A'),
              summary(kept: 3, left_out: 2), message(:user, 'Next')]

      view = described_class.view(list)

      expect(view.map(&:content)).to eq(["#{described_class::STANDS_IN}\nEarlier summary.", 'Q',
                                         RubyLLM::Chat::ContextBudget::LEFT_OUT, 'A', 'Next'])
    end
  end
end
