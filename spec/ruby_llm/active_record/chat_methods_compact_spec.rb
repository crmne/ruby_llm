# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  let(:agent) do
    klass = Class.new(RubyLLM::Agent) do
      chat_class Chat
    end
    klass.model model_for(:xai, :provider_tools), provider: :xai
    klass
  end
  let(:output) { [{ 'type' => 'compaction', 'id' => 'cmp_1', 'encrypted_content' => 'opaque context' }] }
  let(:body) do
    { 'object' => 'response.compaction', 'output' => output,
      'usage' => { 'input_tokens' => 31, 'output_tokens' => 11 } }
  end

  before do
    RubyLLM.config.xai_api_key = 'test'
    stub_request(:post, 'https://api.x.ai/v1/responses/compact').to_return_json(body:)
  end

  it 'persists compaction and its usage through Agent.find without deleting earlier messages' do
    chat = agent.create!
    chat.with_instructions('Remember Thimble.')
    chat.ask_later('The project language is Ruby.')
    chat.add_message(role: :assistant, content: 'I will remember Ruby.')
    ids = chat.messages_association.pluck(:id)

    result = chat.compact
    restored = agent.find(chat.id)

    expect(result).to be_a(RubyLLM::Message)
    expect(restored.messages_association.pluck(:id)).to include(*ids)
    expect(restored.messages_association.count).to eq(4)
    expect(restored.messages_association.last.to_llm.raw_content).to eq(body.merge(RubyLLM::Message::COMPACTION => {}))
    expect(restored.messages_association.last.compaction?).to be(true)
    expect(restored.tokens).to have_attributes(input: 31, output: 11)
    expect(restored.render[:input]).to eq(output)

    restored.with_instructions('Answer with only the language name.').ask_later('Which language?')
    expect(agent.find(chat.id).render).to include(
      instructions: 'Answer with only the language name.',
      input: output + [{ role: 'user', content: 'Which language?' }]
    )
  end

  it 'keeps the compacted context when the same chat asks another question' do
    answer = { type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'Ruby' }] }
    stub_request(:post, 'https://api.x.ai/v1/responses').to_return_json(body: { output: [answer] })
    chat = agent.create!
    chat.ask_later('The project language is Ruby.')
    chat.compact
    compacted = chat.messages_association.last

    chat.ask('Which language?')

    expect(compacted.reload).to be_compaction
    expect(compacted.ruby_llm_usages).not_to be_empty
    expect(agent.find(chat.id).render[:input].first).to eq(output.first)
  end

  it 'keeps only the last compacted context on the wire after reloading multiple rounds' do
    chat = agent.create!
    chat.ask_later('The project language is Ruby.')
    chat.compact
    restored = agent.find(chat.id)
    restored.ask_later('The project codename is Thimble.')
    second = [{ 'type' => 'compaction', 'id' => 'cmp_2', 'encrypted_content' => 'new context' }]
    stub_request(:post, 'https://api.x.ai/v1/responses/compact').to_return_json(body: body.merge('output' => second))

    restored.compact

    expect(agent.find(chat.id).render[:input]).to eq(second)
    expect(chat.messages_association.reload.count).to eq(4)
    expect(agent.find(chat.id).tokens).to have_attributes(input: 62, output: 22)
  end

  it 'honors cancellation written by another process before compaction' do
    chat = agent.create!
    chat.ask_later('Keep this message.')
    restored = agent.find(chat.id)
    Chat.find(chat.id).cancel

    expect { restored.compact }.to raise_error(RubyLLM::CancelledError)
    expect(chat.messages_association.reload.count).to eq(1)
    expect(a_request(:post, 'https://api.x.ai/v1/responses/compact')).not_to have_been_made
  end

  describe 'a summary RubyLLM writes' do
    let(:summarizing) do
      klass = Class.new(RubyLLM::Agent) do
        chat_class Chat
        compaction at: 1_000
      end
      klass.model model_for(:openai), provider: :openai, protocol: :chat_completions
      klass
    end

    def completion(content, input:)
      { id: 'chatcmpl-1', object: 'chat.completion', model: model_for(:openai),
        choices: [{ index: 0, message: { role: 'assistant', content: }, finish_reason: 'stop' }],
        usage: { prompt_tokens: input, completion_tokens: 5 } }
    end

    def streamed(content, input:)
      chunks = [{ choices: [{ index: 0, delta: { role: 'assistant', content: }, finish_reason: 'stop' }] },
                { choices: [], usage: { prompt_tokens: input, completion_tokens: 5 } }]
      chunks.map { |chunk| "data: #{chunk.merge(id: 'chatcmpl-2', object: 'chat.completion.chunk').to_json}\n\n" }
            .push("data: [DONE]\n\n").join
    end

    before do
      RubyLLM.config.openai_api_key = 'test'
      stub_request(:post, 'https://api.openai.com/v1/chat/completions')
        .to_return({ status: 200, body: completion('Answer 3', input: 1_200).to_json,
                     headers: { 'Content-Type' => 'application/json' } },
                   { status: 200, body: streamed('The summary.', input: 9),
                     headers: { 'Content-Type' => 'text/event-stream' } })
    end

    it 'persists it beside every earlier message and sends it after Agent.find' do
      chat = summarizing.create!
      3.times do |turn|
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: "Answer #{turn}")
      end

      chat.ask('Question 3')
      restored = summarizing.find(chat.id)

      expect(restored.messages_association.count).to eq(9)
      expect(restored.messages_association.last.compaction?).to be(true)
      expect(restored.render[:messages].map { |message| message[:content] })
        .to eq(["#{RubyLLM::Chat::Compaction::STANDS_IN}\nThe summary.", RubyLLM::Chat::Compaction::ACKNOWLEDGED,
                'Question 3', 'Answer 3'])
      expect(restored.tokens.input).to eq(1_209)
    end

    it 'keeps an answer the provider paused, with its continuation, when compacting on request' do
      stub_request(:post, 'https://api.openai.com/v1/chat/completions')
        .to_return(status: 200, body: streamed('The summary.', input: 9),
                   headers: { 'Content-Type' => 'text/event-stream' })
      chat = summarizing.create!
      3.times do |turn|
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: "Answer #{turn}")
      end
      chat.add_message(role: :user, content: 'Question 3')
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: 'Part', continuation: 'resume-1'))
      part = chat.messages_association.order(:id).last

      chat.compact(instructions: 'Keep names.')

      expect(part.reload).to have_attributes(content: 'Part', continuation: 'resume-1')
      expect(chat.messages_association.order(:id).last).to have_attributes(content: 'The summary.')
    end

    it 'returns the summary of a turn that pauses with pause_after, without answering' do
      pausing = Class.new(RubyLLM::Agent) do
        chat_class Chat
        compaction at: 1_000, pause_after: true
      end
      pausing.model model_for(:openai), provider: :openai, protocol: :chat_completions
      failure = { status: 400, body: { error: { message: 'Bad request' } }.to_json }
      stub_request(:post, 'https://api.openai.com/v1/chat/completions')
        .to_return({ status: 200, body: completion('Answer 4', input: 1_200).to_json,
                     headers: { 'Content-Type' => 'application/json' } }, failure, failure,
                   { status: 200, body: streamed('The summary.', input: 9),
                     headers: { 'Content-Type' => 'text/event-stream' } },
                   { status: 200, body: completion('Answer 5', input: 20).to_json,
                     headers: { 'Content-Type' => 'application/json' } })
      allow(RubyLLM.logger).to receive(:warn)
      chat = pausing.create!
      4.times do |turn|
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: "Answer #{turn}")
      end
      chat.ask('Question 4')

      paused = pausing.find(chat.id).ask('Question 5')

      expect(paused.compaction?).to be(true)
      expect(chat.messages_association.order(:id).last).to have_attributes(content: 'The summary.')
      expect(a_request(:post, 'https://api.openai.com/v1/chat/completions')).to have_been_made.times(4)

      Chat.find(chat.id).cancel

      expect(Chat.find(chat.id)[:cancelled]).to be(true)
    end

    it 'compacts and answers once more when the provider refuses a request as too long' do
      refusal = { error: { message: "This model's maximum context length is 128000 tokens.",
                           code: 'context_length_exceeded' } }
      stub_request(:post, 'https://api.openai.com/v1/chat/completions')
        .to_return({ status: 400, body: refusal.to_json, headers: { 'Content-Type' => 'application/json' } },
                   { status: 200, body: streamed('The summary.', input: 9),
                     headers: { 'Content-Type' => 'text/event-stream' } },
                   { status: 200, body: completion('Answer 3', input: 20).to_json,
                     headers: { 'Content-Type' => 'application/json' } })
      chat = summarizing.create!
      3.times do |turn|
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: "Answer #{turn}")
      end

      chat.ask('Question 3')

      records = chat.messages_association.order(:id).to_a
      expect(records.last(3).map { |record| [record.role, record.content, record.compaction?] })
        .to eq([['user', 'Question 3', false], ['assistant', 'The summary.', true], ['assistant', 'Answer 3', false]])
    end

    it 'removes a summary row its process left behind and answers the question after it' do
      stub_request(:post, 'https://api.openai.com/v1/chat/completions')
        .to_return(status: 200, body: completion('Answer 1', input: 9).to_json,
                   headers: { 'Content-Type' => 'application/json' })
      chat = summarizing.create!
      chat.add_message(role: :user, content: 'Question 0')
      chat.add_message(role: :assistant, content: 'Answer 0')
      chat.add_message(role: :user, content: 'Question 1')
      abandoned = chat.messages_association.create!(role: :assistant, content: '',
                                                    raw_content: { RubyLLM::Message::COMPACTION => {} })

      summarizing.find(chat.id).complete

      expect(chat.messages_association.exists?(abandoned.id)).to be(false)
      expect(chat.messages_association.order(:id).pluck(:role, :content).last(2))
        .to eq([['user', 'Question 1'], ['assistant', 'Answer 1']])
    end

    it 'stops the turn when another process cancels it during the summary before the answer' do
      cancelling = []
      stub_request(:post, 'https://api.openai.com/v1/chat/completions')
        .with do |request|
          Chat.where(id: cancelling).update_all(cancelled: true) if JSON.parse(request.body)['stream']
          true
        end
        .to_return({ status: 200, body: completion('Answer 4', input: 1_200).to_json,
                     headers: { 'Content-Type' => 'application/json' } },
                   { status: 500, body: { error: { message: 'Boom' } }.to_json },
                   { status: 500, body: { error: { message: 'Boom' } }.to_json },
                   { status: 200, body: streamed('The summary.', input: 9),
                     headers: { 'Content-Type' => 'text/event-stream' } })
      allow(RubyLLM.logger).to receive(:warn)
      chat = summarizing.create!
      4.times do |turn|
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: "Answer #{turn}")
      end
      chat.ask('Question 4')
      cancelling << chat.id
      restored = summarizing.find(chat.id)

      expect { restored.ask('Question 5') }.to raise_error(RubyLLM::CancelledError)

      records = chat.messages_association.order(:id)
      expect(records.last).to have_attributes(role: 'user', content: 'Question 5')
      expect(records.select(&:compaction?)).to be_empty
      expect(Chat.find(chat.id)).to have_attributes(cancelled: false)
      expect(Chat.find(chat.id)).not_to be_running
    end
  end
end
