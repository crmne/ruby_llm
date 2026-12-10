# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Evaluation::Evidence do
  include_context 'with configured RubyLLM'

  let(:chat) do
    RubyLLM.chat(model: model_for(:openai)).tap do |conversation|
      conversation.with_instructions('Verify before refunding.')
      conversation.add_message(role: :user, content: 'Refund order 42')
      conversation.add_message(role: :assistant, content: '', tool_calls: { call.id => call })
      conversation.add_message(role: :tool, content: 'Order verified', tool_call_id: call.id)
      conversation.add_message(role: :assistant, content: +'Your refund is approved.', finish_reason: :stop)
    end
  end
  let(:call) { RubyLLM::ToolCall.new(id: 'call-1', name: 'lookup_order', arguments: { order_id: 42 }) }

  it 'keeps a BigDecimal or Rational output as a number' do
    expect(described_class.new(BigDecimal('12.5')).data).to eq(12.5)
    expect(described_class.new(Rational(1, 2)).data).to eq(0.5)
  end

  it 'lets an adapter decide how a BigDecimal is sent' do
    evidence = described_class.new(BigDecimal('12.5'), adapters: { BigDecimal => ->(value) { value.to_s('F') } })

    expect(evidence.data).to eq('12.5')
  end

  it 'preserves the conversation and tool results without raw provider payloads' do
    evidence = described_class.new(chat)

    expect(evidence.output).to eq('Your refund is approved.')
    expect(evidence.messages.map(&:role)).to eq(%i[system user assistant tool assistant])
    expect(evidence.tool_calls).to eq([call])
    expect(evidence.data[:messages][3]).to include(content: 'Order verified', tool_call_id: 'call-1')
    expect(evidence.data[:complete]).to be(true)
    expect(evidence.data[:messages].last).not_to have_key(:raw_reasoning)
  end

  it 'normalizes an Agent through its existing chat' do
    agent = RubyLLM::Agent.new(chat:)
    expect(described_class.new(agent).data).to eq(described_class.new(chat).data)
  end

  it 'includes only supplied evidence for a standalone Message' do
    evidence = described_class.new(chat.messages.last)

    expect(evidence.messages.size).to eq(1)
    expect(evidence.data[:content]).to eq('Your refund is approved.')
  end

  it 'exposes earlier tool calls for a returned Agent but not for its final Message' do
    expect(described_class.new(RubyLLM::Agent.new(chat:)).tool_calls).to eq([call])
    expect(described_class.new(chat.messages.last).tool_calls).to be_empty
  end

  it 'evaluates requested tool calls without executing them' do
    evidence = described_class.new(call)

    expect(evidence.tool_calls).to eq([call])
    expect(evidence.data).to include(name: 'lookup_order', arguments: { order_id: 42 })
    expect(evidence.data).not_to have_key(:thought_signature)
  end

  it 'recursively handles structured values and typed results' do
    evidence = described_class.new([false, 0, nil, { call:, verdict: RubyLLM::Probability.new(probability: 0.8) }])

    expect(evidence.data.last[:verdict]).to eq(type: 'probability', probability: 0.8)
    expect(evidence.data.first(3)).to eq([false, 0, nil])
    expect(evidence.data).to be_frozen
  end

  it 'does not reinterpret an ordinary string as a file or URL' do
    evidence = described_class.new('https://example.com/private')

    expect(evidence.data).to eq('https://example.com/private')
    expect(evidence.attachments).to be_empty
  end

  it 'preserves attachments separately from textual evidence' do
    attachment = RubyLLM::Attachment.new('https://example.com/receipt.png')
    message = RubyLLM::Message.new(role: :assistant, content: 'Receipt', attachments: [attachment])
    evidence = described_class.new(message)

    expect(evidence.attachments).to eq([attachment])
    expect(evidence.data[:attachments]).to eq([{ attachment: 1, filename: 'receipt.png', content_type: 'image/png' }])
  end

  it 'requires explicit conversion for unsupported objects and detects cycles' do
    object = Object.new
    expect { described_class.new(object) }.to raise_error(ArgumentError, /adapt/)
    evidence = described_class.new(object, adapters: { Object => ->(_value) { 'Converted' } })
    expect(evidence.data).to eq('Converted')
    cycle = []
    cycle << cycle
    expect { described_class.new(cycle) }.to raise_error(ArgumentError, /cycle/)
  end

  it 'snapshots text and evidence before the returned chat changes' do
    evidence = described_class.new(chat)
    chat.messages.last.content.replace('Changed later')
    chat.add_message(role: :user, content: 'Another question')

    expect(evidence.data[:messages].last[:content]).to eq('Your refund is approved.')
    expect(evidence.messages.size).to eq(5)
  end

  it 'preserves incomplete conversation state instead of inventing a final answer' do
    chat.messages.pop
    evidence = described_class.new(chat)

    expect(evidence.data[:complete]).to be(false)
    expect(evidence.data[:messages].last[:role]).to eq('tool')
  end

  it 'takes the result a tool halted the last turn with as the output' do
    chat.messages.pop(2)
    chat.add_message(role: :tool, content: 'Refund queued', tool_call_id: call.id, finish_reason: :halted)
    halted = described_class.new(chat)
    chat.add_message(role: :user, content: 'Is it done?')
    chat.add_message(role: :assistant, content: 'It is.')
    answered = described_class.new(chat)

    expect([halted.output, halted.data[:output]]).to eq(['Refund queued', 'Refund queued'])
    expect([answered.output, answered.data[:output]]).to eq(['It is.', 'It is.'])
  end

  it 'waits for every result of a round before taking a halted one as the output' do
    round = %w[call-2 call-3].to_h { |id| [id, RubyLLM::ToolCall.new(id:, name: 'issue_refund', arguments: {})] }
    chat.messages.pop(2)
    chat.add_message(role: :assistant, content: 'Working on it', tool_calls: round)
    chat.add_message(role: :tool, content: 'Refund queued', tool_call_id: 'call-2', finish_reason: :halted)
    pending = described_class.new(chat)
    chat.add_message(role: :tool, content: 'Refunded', tool_call_id: 'call-3')
    finished = described_class.new(chat)

    expect([pending.output, pending.data[:output]]).to eq(['Working on it', 'Working on it'])
    expect([finished.output, finished.data[:output]]).to eq(['Refund queued', 'Refund queued'])
  end

  describe 'after compaction' do
    let(:url) { 'https://api.openai.com/v1/chat/completions' }

    def completion(content, input:, output: 5)
      { id: 'chatcmpl-1', object: 'chat.completion', model: model_for(:openai),
        choices: [{ index: 0, message: { role: 'assistant', content: }, finish_reason: 'stop' }],
        usage: { prompt_tokens: input, completion_tokens: output } }
    end

    def summary_stream(content)
      reply = completion(content, input: 300, output: 40)
      [{ choices: [{ index: 0, delta: reply[:choices].first[:message], finish_reason: nil }] },
       { choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] },
       { choices: [], usage: reply[:usage] }]
        .map { |event| "data: #{event.merge(id: reply[:id], model: reply[:model]).to_json}\n\n" }
        .push("data: [DONE]\n\n").join
    end

    def summarized_chat
      stub_request(:post, url).to_return(
        { status: 200, body: completion('Answer 6', input: 1_200).to_json,
          headers: { 'Content-Type' => 'application/json' } },
        { status: 200, body: summary_stream('The summary.'), headers: { 'Content-Type' => 'text/event-stream' } }
      )
      summarized = RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol: :chat_completions)
                          .with_compaction(at: 1_000)
      6.times do |turn|
        summarized.add_message(role: :user, content: "Question #{turn}")
        summarized.add_message(role: :assistant, content: "Answer #{turn} #{'detail ' * 20}", input_tokens: 100)
      end
      summarized.ask('Question 6')
      summarized
    end

    def summary
      RubyLLM::Message.new(role: :assistant, content: 'The summary.',
                           raw_content: { RubyLLM::Message::COMPACTION => { 'kept' => 1, 'left_out' => 0 } })
    end

    it 'takes the answer instead of the summary written after it' do
      summarized = summarized_chat
      evidence = described_class.new(summarized)

      expect(summarized.messages.last).to have_attributes(content: 'The summary.', role: :assistant)
      expect([evidence.output, evidence.data[:output]]).to eq(['Answer 6', 'Answer 6'])
      expect(described_class.new(RubyLLM::Agent.new(chat: summarized)).output).to eq('Answer 6')
      expect(evidence.messages.last.content).to eq('The summary.')
    end

    it 'takes a halted result before a summary as the output' do
      chat.messages.pop(2)
      chat.add_message(role: :tool, content: 'Refund queued', tool_call_id: call.id, finish_reason: :halted)
      chat.add_message(summary)
      evidence = described_class.new(chat)

      expect([evidence.output, evidence.data[:output]]).to eq(['Refund queued', 'Refund queued'])
    end

    it 'takes an answer given after the summary' do
      chat.add_message(summary)
      chat.add_message(role: :user, content: 'And now?')
      chat.add_message(role: :assistant, content: 'Still approved.')

      expect(described_class.new(chat).output).to eq('Still approved.')
    end

    it "takes the answer instead of the provider's compacted context or a summary that never arrived" do
      compacted = { 'object' => 'response.compaction', 'output' => [], RubyLLM::Message::COMPACTION => {} }
      chat.add_message(role: :assistant, content: '', raw_content: compacted)
      chat.add_message(role: :assistant, content: '', raw_content: { RubyLLM::Message::COMPACTION => {} })
      evidence = described_class.new(chat)

      expect([evidence.output, evidence.data[:output]]).to eq(['Your refund is approved.'] * 2)
    end

    it 'keeps a summary evaluated on its own as the output' do
      expect(described_class.new(summary).output).to eq('The summary.')
    end
  end

  it 'has no output for a chat without an assistant message' do
    evidence = described_class.new(RubyLLM.chat(model: model_for(:openai)))

    expect([evidence.output, evidence.data[:output]]).to eq([nil, nil])
  end

  it 'distinguishes a change waiting for approval from an executed tool' do
    tool = Class.new(RubyLLM::Tool) do
      requires_approval

      def name
        'lookup_order'
      end

      def execute
        raise 'This tool must not run while collecting evidence'
      end
    end
    chat.with_tools(tool.new)
    chat.messages.pop(2)
    evidence = described_class.new(chat)

    expect(evidence.data).to include(complete: false, waiting: true, pending_questions: ['call-1'])
    expect(evidence.data[:messages].last[:role]).to eq('assistant')
    expect(evidence.data[:messages].none? { |message| message[:role] == 'tool' }).to be(true)
  end

  it 'lists every question the chat waits on, not only approvals' do
    asked = RubyLLM::Question.asked(0, 'Which order?')
    allow(chat).to receive(:pending_questions).and_return([asked])

    expect(described_class.new(chat).data[:pending_questions]).to eq([asked.id])
  end

  it 'keeps transcripts of nested agents distinct' do
    evidence = described_class.new([RubyLLM::Agent.new(chat:), { second: chat }])

    expect(evidence.data.first[:output]).to eq('Your refund is approved.')
    expect(evidence.data.last[:second][:output]).to eq('Your refund is approved.')
  end

  it 'adapts public operation results without provider payloads' do
    transcription = RubyLLM::Transcription.new(text: 'Good morning', model: model_for(:openai, :transcription))
    embedding = RubyLLM::Embedding.new(vectors: [0.25, -0.5], model: model_for(:openai, :embedding))
    moderation = RubyLLM::Moderation::Result.new(flagged: false, categories: [], category_scores: {})

    expect(described_class.new(transcription).data).to include('text' => 'Good morning')
    expect(described_class.new(embedding).data).to include('vectors' => [0.25, -0.5])
    expect(described_class.new(moderation).data).to include('flagged' => false)
  end

  it 'carries media bytes as attachments instead of putting binary data in the prompt' do
    image = RubyLLM::Image.new(data: 'aGVsbG8=', mime_type: 'image/png')
    speech = RubyLLM::Speech.new(data: 'hello', model: model_for(:openai, :speech), mime_type: 'audio/mpeg')

    expect(described_class.new(image).attachments).to eq(['data:image/png;base64,aGVsbG8='])
    expect(described_class.new(speech).attachments).to eq(['data:audio/mpeg;base64,aGVsbG8='])
    expect(described_class.new(speech).data).not_to have_key(:data)
  end

  it 'rejects non-finite numbers and conflicting JSON keys' do
    expect { described_class.new(Float::NAN) }.to raise_error(ArgumentError, /finite/)
    expect { described_class.new({ value: 1, 'value' => 2 }) }.to raise_error(ArgumentError, /Duplicate/)
  end

  it 'preserves native score distributions with integer level indexes' do
    score = RubyLLM::Score.new(score: 0.8, levels: %w[Bad Good], probabilities: { 0 => 0.2, 1 => 0.8 }, confidence: 0.6)
    evidence = described_class.new(score)

    expect(evidence.data[:probabilities]).to eq('0' => 0.2, '1' => 0.8)
    expect { described_class.new({ 0 => 'First', '0' => 'Second' }) }.to raise_error(ArgumentError, /Duplicate/)
  end
end
