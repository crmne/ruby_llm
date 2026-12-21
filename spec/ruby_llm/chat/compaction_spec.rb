# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat::Compaction do
  include_context 'with configured RubyLLM'

  let(:model) { RubyLLM.models.find(model_for(:openai), provider: :openai) }

  def message(role, content = "#{role} text", **)
    RubyLLM::Message.new(role:, content:, **)
  end

  def summary(kept:, left_out: 0)
    message(:assistant, 'Earlier summary.',
            raw_content: { RubyLLM::Message::COMPACTION => { 'kept' => kept, 'left_out' => left_out } })
  end

  describe '#threshold' do
    def model_with(window, long_context_threshold: nil)
      text_tokens = { standard: { input_per_million: 1.0 } }
      if long_context_threshold
        text_tokens[:long_context] = { input_per_million: 2.0 }
        text_tokens[:long_context_threshold] = long_context_threshold
      end
      RubyLLM::Model.new(id: 'test-model', provider: 'openai', context_window: window,
                         pricing: { text_tokens: })
    end

    it 'is a share of the context window without at:' do
      expect(described_class.new({}, model_with(200_000)).threshold).to eq(120_000)
    end

    it 'stays under the price tier for long prompts' do
      expect(described_class.new({}, model_with(1_000_000, long_context_threshold: 200_000)).threshold)
        .to eq(200_000)
    end

    it 'is at most 400,000 tokens on a large window' do
      expect(described_class.new({}, model_with(2_000_000)).threshold).to eq(400_000)
    end

    it 'takes at: over every default' do
      expect(described_class.new({ at: 900_000 }, model_with(2_000_000)).threshold).to eq(900_000)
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

    it 'keeps whole turns, newest first, while they fit a share of the threshold' do
      list = 6.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, "A#{turn}")] }

      plan = described_class.new({ at: 60 }, model).plan(list)

      expect(plan.covered.map(&:content)).to eq(%w[Q0 A0 Q1 A1])
      expect(plan.kept).to eq(8)
    end

    it 'keeps more than four turns when they fit' do
      list = 6.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, "A#{turn}")] }

      expect(described_class.new({ at: 1_000 }, model).plan(list)).to be_nil
    end

    it 'keeps at least the latest turn, however long' do
      list = 6.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, "A#{turn}")] }
      list[-1] = message(:assistant, 'a' * 1_000)

      plan = described_class.new({ at: 1_000 }, model).plan(list)

      expect(plan.covered.map(&:content)).to eq(%w[Q0 A0 Q1 A1 Q2 A2 Q3 A3 Q4 A4])
      expect(plan.kept).to eq(2)
    end

    it 'folds no kept turn into the summary when the turns kept already fit' do
      list = 6.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, 'a' * 4_000)] }
      list[-1] = message(:assistant, 'a' * 4_000, input_tokens: 100)

      plan = described_class.new({ at: 40_000 }, model).plan(list)

      expect(plan.covered.length).to eq(8)
      expect(plan.kept).to eq(4)
    end

    describe 'leaving results out first, as between tool rounds' do
      def call(id, **)
        message(:assistant, '', tool_calls: { id => RubyLLM::ToolCall.new(id:, name: 'lookup', arguments: {}) }, **)
      end

      def running_turn
        [message(:user, 'Q'), call('call_1'), message(:tool, 'x' * 30_000, tool_call_id: 'call_1'),
         call('call_2', input_tokens: 100), message(:tool, 'x' * 1_000, tool_call_id: 'call_2')]
      end

      let(:compaction) { described_class.new({ at: 40_000 }, model) }

      it 'does not mark short tool results as left out when the prompt alone exceeds the budget' do
        list = [message(:user, 'q' * 50_000), call('call_1'), message(:tool, 'ok', tool_call_id: 'call_1'),
                call('call_2', input_tokens: 45_000), message(:tool, 'ok', tool_call_id: 'call_2')]

        expect(compaction.plan(list, mask_first: true)).to be_nil
      end

      it 'stops the marker at the last result it could leave out' do
        list = [message(:user, 'q' * 50_000), *running_turn.drop(1).take(3),
                message(:tool, 'ok', tool_call_id: 'call_2'), call('call_3', input_tokens: 45_000),
                message(:tool, 'ok', tool_call_id: 'call_3')]

        expect(compaction.plan(list, mask_first: true)).to have_attributes(left_out: 3)
      end

      it 'only leaves results out when that alone fits' do
        plan = compaction.plan(running_turn, mask_first: true)

        expect(plan.covered).to be_empty
        expect(plan).to have_attributes(kept: 5, left_out: 3)
      end

      it 'changes nothing when the latest summary already leaves as much out' do
        marker = compaction.leaving_out(running_turn, compaction.plan(running_turn, mask_first: true))
        list = [*running_turn, marker]

        expect(described_class.view(list).map(&:content)[2]).to eq(RubyLLM::Chat::ContextBudget::LEFT_OUT)
        expect(compaction.plan(list, mask_first: true)).to be_nil
      end

      it 'carries the latest summary into what it records' do
        list = [message(:user, 'Earlier'), message(:assistant, 'Done'), summary(kept: 0), *running_turn]

        marker = compaction.leaving_out(list, compaction.plan(list, mask_first: true))

        expect(marker.content).to eq('Earlier summary.')
        expect(RubyLLM::Message.compaction?(marker.raw_content)).to be(true)
      end

      it 'plans as usual with nothing measured yet' do
        list = 6.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, "A#{turn}")] }

        expect(described_class.new({ at: 60 }, model).plan(list, mask_first: true).covered.map(&:content))
          .to eq(%w[Q0 A0 Q1 A1])
      end
    end

    it 'keeps only the latest turn when compact asks' do
      list = 6.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, "A#{turn}")] }

      expect(described_class.new({ at: 1_000 }, model).plan(list, latest_only: true).kept).to eq(2)
    end

    it 'keeps the turn of a call that still runs in the background' do
      list = 6.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, "A#{turn}")] }

      plan = described_class.new({ at: 1_000 }, model, keep: [list[5]]).plan(list, latest_only: true)

      expect(plan.covered.map(&:content)).to eq(%w[Q0 A0 Q1 A1])
    end

    it 'folds no turn of a call still running in the background into the summary' do
      list = 6.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, 'a' * 4_000)] }
      list[-1] = message(:assistant, 'a' * 4_000, input_tokens: 9_000)

      expect(described_class.new({ at: 10_000 }, model).plan(list).covered.length).to eq(10)
      expect(described_class.new({ at: 10_000 }, model, keep: [list[5]]).plan(list).covered.length).to eq(4)
    end

    it 'keeps a call with the result that follows it in a later turn' do
      call = message(:assistant, '', tool_calls: { 'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'run_tests') })
      list = [message(:user, 'Q0'), message(:assistant, 'A0'),
              message(:user, 'Q1'), call,
              message(:tool, 'Started.', tool_call_id: 'call_1', finish_reason: :background), message(:assistant, 'A1'),
              message(:user, 'Q2'), message(:tool, '227 passed', tool_call_id: 'call_1'), message(:assistant, 'A2')]

      plan = described_class.new({ at: 1_000 }, model).plan(list, latest_only: true)

      expect(plan.covered.map(&:content)).to eq(%w[Q0 A0])
    end

    it 'covers a call once the result that follows it is covered too' do
      call = message(:assistant, '', tool_calls: { 'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'run_tests') })
      list = [message(:user, 'Q0'), call,
              message(:tool, 'Started.', tool_call_id: 'call_1', finish_reason: :background), message(:assistant, 'A0'),
              message(:user, 'Q1'), message(:tool, '227 passed', tool_call_id: 'call_1'), message(:assistant, 'A1'),
              message(:user, 'Q2'), message(:assistant, 'A2')]

      plan = described_class.new({ at: 1_000 }, model).plan(list, latest_only: true)

      expect(plan.covered.length).to eq(7)
    end

    it 'keeps every turn when each holds the result of a call from the turn before' do
      list = 4.times.flat_map do |turn|
        id = "call_#{turn}"
        [message(:user, "Q#{turn}"), *(message(:tool, 'Done.', tool_call_id: "call_#{turn - 1}") if turn.positive?),
         message(:assistant, '', tool_calls: { id => RubyLLM::ToolCall.new(id:, name: 'run_tests') }),
         message(:tool, 'Started.', tool_call_id: id, finish_reason: :background), message(:assistant, "A#{turn}")]
      end

      expect(described_class.new({ at: 1_000 }, model).plan(list, latest_only: true)).to be_nil
    end

    it 'starts where the latest summary stops covering' do
      earlier = 3.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, "A#{turn}")] }
      later = 4.times.flat_map { |turn| [message(:user, "R#{turn}"), message(:assistant, "B#{turn}")] }
      list = [*earlier, summary(kept: 2), *later]

      plan = described_class.new({ at: 60 }, model).plan(list)

      expect(plan.covered.map(&:content)).to eq(%w[Q2 A2])
    end
  end

  describe '#summary' do
    it 'refuses a reply that calls a tool, even one that says it stopped' do
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'lookup', arguments: {})
      reply = message(:assistant, 'Let me look.', tool_calls: { call.id => call }, finish_reason: :stop)
      plan = described_class::Plan.new(covered: [], kept: 0, left_out: 0, from: 0)

      expect { described_class.new({}, model).summary(reply, 'openai', plan) }
        .to raise_error(RubyLLM::Error, /tool_calls/)
    end
  end

  describe '#request' do
    it 'asks for a summary in fixed sections that updates the earlier one' do
      covered = [message(:user, 'Look'), message(:assistant, 'Found it')]

      system, ask = described_class.new({}, model).request([summary(kept: 0), *covered], covered)

      expect(system.content).to start_with('Write a summary of the conversation for an assistant that will continue')
      expect(system.content).to include('If an earlier summary is given, update it', '## Goal', '## User instructions',
                                        '## Findings and decisions', '## References', '## Progress',
                                        '## Open questions')
      expect(ask.content).to start_with("#{described_class::EARLIER_SUMMARY}\nEarlier summary.\n\n<conversation>")
    end

    it 'refuses a transcript left with nothing but results cut to none of their text' do
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'lookup', arguments: {})
      covered = [message(:user, 'q' * 2_000), message(:assistant, '', tool_calls: { call.id => call }),
                 message(:tool, 'x' * 101, tool_call_id: 'call_1')]

      expect { described_class.new({ instructions: 'Short.' }, model).request(covered, covered, window: 260) }
        .to raise_error(RubyLLM::ContextLengthExceededError)
    end

    it 'refuses a transcript left with nothing but notes of what was left out' do
      covered = [message(:user, 'q' * 20_000), message(:tool, 'x' * 20_000, tool_call_id: 'call_1')]

      expect { described_class.new({}, model).request(covered, covered, window: 8_192) }
        .to raise_error(RubyLLM::ContextLengthExceededError)
    end

    it 'names where the assistant can find each attachment again' do
      uploaded = RubyLLM::UploadedFile.new(id: 'file-abc123', filename: 'report.pdf', provider: 'openai')
      covered = [message(:user, 'Look', attachments: [File.expand_path('../../fixtures/ruby.png', __dir__),
                                                      'https://example.com/plan.pdf', uploaded])]
      compaction = described_class.new({}, model, stored_path: ->(attachment) { "uploads/#{attachment.filename}" })

      _, ask = compaction.request(covered, covered)

      expect(ask.content).to include('ruby.png (uploads/ruby.png in this chat',
                                     'plan.pdf (https://example.com/plan.pdf)',
                                     'report.pdf (provider file file-abc123)')
    end

    it 'names files and tool calls, and carries the previous summary' do
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'lookup', arguments: { q: 'x' })
      covered = [message(:user, 'Look', attachments: [File.expand_path('../../fixtures/ruby.png', __dir__)]),
                 message(:assistant, '', tool_calls: { call.id => call })]

      system, ask = described_class.new({ instructions: 'Keep names.' }, model)
                                   .request([summary(kept: 0), *covered], covered)

      expect(system.content).to eq('Keep names.')
      expect(ask.content).to start_with("#{described_class::EARLIER_SUMMARY}\nEarlier summary.")
      expect(ask.content).to include('Attached: ruby.png', 'Called lookup (call_1) with {"q":"x"}')
      expect(ask.attachments).to be_empty
    end
  end

  describe '#request with the summary model window' do
    let(:window) { 20_000 }
    let(:limit) { (window - described_class.new({}, model).output_room(window)) * 2 }

    it 'cuts each tool result, then leaves out the oldest results, then the oldest messages' do
      covered = 4.times.flat_map do |turn|
        [message(:user, 'u' * 2_000), message(:tool, 'x' * 30_000, tool_call_id: "call_#{turn}"),
         message(:assistant, "Answer #{turn}")]
      end

      request = described_class.new({}, model).request(covered, covered, window:)

      expect(request.sum { |part| part.content.length }).to be <= limit
      expect(request.last.content).to include(RubyLLM::Chat::ContextBudget::LEFT_OUT, 'Answer 3')
    end

    it 'leaves the oldest messages out with a note when results alone do not make room' do
      covered = 6.times.flat_map { |turn| [message(:user, 'u' * 6_000), message(:assistant, "Answer #{turn}")] }

      request = described_class.new({}, model).request(covered, covered, window:)

      expect(request.sum { |part| part.content.length }).to be <= limit
      expect(request.last.content).to include(described_class::EARLIER_LEFT_OUT, 'Answer 5')
    end
  end

  describe '#request with a small summary model window' do
    it 'leaves the summary a share of the window and sends what fits in the rest' do
      covered = 3.times.flat_map { |turn| [message(:user, "Question #{turn}"), message(:assistant, "Answer #{turn}")] }
      compaction = described_class.new({}, model)

      request = compaction.request(covered, covered, window: 8_192)

      expect(compaction.output_room(8_192)).to eq(2_048)
      expect(compaction.output_room(nil)).to eq(described_class::SUMMARY_ROOM)
      expect(request.last.content).to include('Question 0', 'Answer 2')
      expect(request.last.content).not_to include(described_class::EARLIER_LEFT_OUT)
    end

    it 'refuses a transcript that had to be left out entirely' do
      covered = [message(:user, 'u' * 100_000), message(:assistant, 'a' * 100_000)]

      expect { described_class.new({}, model).request(covered, covered, window: 8_192) }
        .to raise_error(RubyLLM::ContextLengthExceededError)
    end
  end

  describe '.view' do
    let(:abandoned) { message(:assistant, '', raw_content: { RubyLLM::Message::COMPACTION => {} }) }

    it 'counts neither a summary row that was never stored nor one after the summary' do
      list = [message(:user, 'Q1'), message(:assistant, 'A1'), message(:user, 'Q2'), abandoned,
              message(:assistant, 'A2'), summary(kept: 2), abandoned, message(:user, 'Next')]

      expect(described_class.view(list).map(&:content))
        .to eq(["#{described_class::STANDS_IN}\nEarlier summary.", described_class::ACKNOWLEDGED, 'Q2', 'A2', 'Next'])
      expect(described_class.summary?(abandoned)).to be(false)
    end

    it 'keeps a provider compaction among the turns a summary keeps' do
      provider = message(:assistant, '', raw_content: { 'output' => [], RubyLLM::Message::COMPACTION => {} })
      list = [message(:user, 'Q1'), message(:assistant, 'A1'), provider, message(:user, 'Q2'),
              message(:assistant, 'A2'), summary(kept: 3)]

      expect(described_class.view(list).drop(2)).to eq([provider, list[3], list[4]])
    end

    it 'covers from where the latest summary stops, past a summary row that was never stored' do
      earlier = 2.times.flat_map { |turn| [message(:user, "Q#{turn}"), message(:assistant, "A#{turn}")] }
      later = 5.times.flat_map { |turn| [message(:user, "R#{turn}"), message(:assistant, "B#{turn}")] }
      list = [*earlier, abandoned, summary(kept: 2), *later]

      plan = described_class.new({ at: 60 }, model).plan(list)

      expect(plan.covered.map(&:content)).to eq(%w[Q1 A1 R0 B0])
    end

    it 'replaces the results the summary leaves out with a note, and nothing else' do
      list = [message(:user, 'Q'), message(:tool, 'x' * 500, tool_call_id: 'call_1'), message(:assistant, 'A'),
              summary(kept: 3, left_out: 2), message(:user, 'Next')]

      view = described_class.view(list)

      expect(view.map(&:role).first(2)).to eq(%i[user assistant])
      expect(view.map(&:content)).to eq(["#{described_class::STANDS_IN}\nEarlier summary.",
                                         described_class::ACKNOWLEDGED, 'Q',
                                         RubyLLM::Chat::ContextBudget::LEFT_OUT, 'A', 'Next'])
    end
  end
end
