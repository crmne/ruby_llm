# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:url) { 'https://api.openai.com/v1/chat/completions' }
  let(:instrumenter) { CaptureInstrumenter.new }
  let(:requests) { [] }

  around do |example|
    previous = RubyLLM.config.instrumenter
    RubyLLM.config.instrumenter = instrumenter
    example.run
  ensure
    RubyLLM.config.instrumenter = previous
  end

  def completion(content, input: 10, output: 5)
    { id: 'chatcmpl-1', object: 'chat.completion', model: model_for(:openai),
      choices: [{ index: 0, message: { role: 'assistant', content: }, finish_reason: 'stop' }],
      usage: { prompt_tokens: input, completion_tokens: output } }
  end

  def stub_replies(*replies)
    stub_request(:post, url).with { |request| requests << JSON.parse(request.body) }
                            .to_return(*replies.map do |reply|
                              { status: reply[:status] || 200, body: reply.except(:status).to_json,
                                headers: { 'Content-Type' => 'application/json' } }
                            end)
  end

  def chat_with(at: 1_000, **options)
    RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol: :chat_completions)
           .with_compaction(at:, **options)
  end

  def turns(chat, count, input: 100)
    count.times do |turn|
      chat.add_message(role: :user, content: "Question #{turn}")
      chat.add_message(role: :assistant, content: "Answer #{turn} #{'detail ' * 20}", input_tokens: input)
    end
    chat
  end

  def summaries(chat)
    chat.messages.select(&:compaction?)
  end

  def events(name)
    instrumenter.events.filter_map { |event, payload| payload if event == name }
  end

  def sent(request)
    request['messages'].map { |message| [message['role'], message['content']] }
  end

  it 'summarizes after an answer that measured the threshold, keeping the latest turns' do
    stub_replies(completion('Answer 6', input: 1_200), completion('The summary.', input: 300, output: 40))
    chat = turns(chat_with, 6)

    answer = chat.ask('Question 6')

    expect(answer.content).to eq('Answer 6')
    expect(summaries(chat).size).to eq(1)
    expect(chat.messages.last).to have_attributes(content: 'The summary.', role: :assistant)
    expect(requests.last['messages'].first['content']).to include('Summarize the conversation')
    expect(requests.last['messages'].last['content']).to include('Question 0', 'Write the summary now')
    expect(requests.last['messages'].last['content']).not_to include('Question 6')
    expect(requests.last).not_to have_key('tools')
  end

  it 'sends the summary in place of the turns it covers, after the instructions' do
    stub_replies(completion('Answer 6', input: 1_200), completion('The summary.'), completion('Answer 7'))
    chat = turns(chat_with.with_instructions('Be brief.'), 6)
    chat.ask('Question 6')

    chat.ask('Question 7')

    messages = sent(requests.last)
    expect(messages.first(2)).to eq([['developer', 'Be brief.'],
                                     ['developer', "#{RubyLLM::Chat::Compaction::STANDS_IN}\nThe summary."]])
    expect(messages.map(&:last).join).not_to include('Question 0')
    expect(messages.last).to eq(['user', 'Question 7'])
    expect(chat.messages.map(&:content)).to include('Question 0')
  end

  it 'keeps what it sends before the latest turn the same from one request to the next' do
    stub_replies(completion('Answer 6', input: 1_200), completion('The summary.'),
                 completion('Answer 7', input: 600), completion('Answer 8', input: 650))
    chat = turns(chat_with, 6)
    chat.ask('Question 6')

    chat.ask('Question 7')
    chat.ask('Question 8')

    earlier, later = requests.last(2).map { |request| request['messages'].map(&:to_json) }
    expect(later.first(earlier.size)).to eq(earlier)
  end

  it 'waits until the conversation grows by a quarter of the threshold before summarizing again' do
    stub_replies(completion('Answer 6', input: 1_200), completion('The summary.'),
                 completion('Answer 7', input: 1_050), completion('Answer 8', input: 1_300), completion('Again.'))
    chat = turns(chat_with, 6)
    chat.ask('Question 6')

    chat.ask('Question 7')
    expect(summaries(chat).size).to eq(1)

    chat.ask('Question 8')
    expect(summaries(chat).size).to eq(2)
  end

  it 'leaves out tool results the model already answered from before folding whole turns' do
    stub_replies(completion('Answer', input: 50_000), completion('The summary.'))
    chat = chat_with(at: 40_000)
    5.times do |turn|
      call = RubyLLM::ToolCall.new(id: "call_#{turn}", name: 'lookup', arguments: {})
      chat.add_message(role: :user, content: "Question #{turn}")
      chat.add_message(role: :assistant, content: '', tool_calls: { call.id => call })
      chat.add_message(role: :tool, content: 'x' * 20_000, tool_call_id: call.id)
      chat.add_message(role: :assistant, content: "Answer #{turn}", input_tokens: 100)
    end

    chat.ask('Question 5')

    view = RubyLLM::Chat::Compaction.view(chat.messages)
    expect(view.select(&:tool_result?).map(&:content))
      .to eq([RubyLLM::Chat::ContextBudget::LEFT_OUT, RubyLLM::Chat::ContextBudget::LEFT_OUT, 'x' * 20_000])
    expect(view.each_cons(2).select { |first, _| first.tool_call? }.map { |_, after| after.role }).to all(eq(:tool))
  end

  it 'records the summary in the usage ledger under the owner and instruments the compaction' do
    stub_replies(completion('Answer 6', input: 1_200), completion('The summary.', input: 300, output: 40))
    chat = turns(chat_with, 6).with_owner('account-1')

    chat.ask('Question 6')

    expect(chat.usage_entries.size).to eq(2)
    expect(chat.usage_entries.last).to have_attributes(owner: 'account-1', status: :succeeded)
    expect(chat.messages.last.tokens).to have_attributes(input: 300, output: 40)
    expect(events('usage.ruby_llm').size).to eq(2)
    expect(events('compaction.ruby_llm').size).to eq(1)
  end

  it 'logs a summary that fails and keeps the answer' do
    stub_replies(completion('Answer 6', input: 1_200), { status: 500, error: { message: 'Boom' } })
    chat = turns(chat_with, 6)
    allow(RubyLLM.logger).to receive(:warn)

    expect(chat.ask('Question 6').content).to eq('Answer 6')
    expect(summaries(chat)).to be_empty
    expect(RubyLLM.logger).to have_received(:warn).with(/could not compact the conversation/).at_least(:once)
  end

  it 'leaves a turn waiting on tool calls alone' do
    chat = turns(chat_with, 6, input: 1_200)
    call = RubyLLM::ToolCall.new(id: 'call_1', name: 'lookup', arguments: {})
    chat.add_message(role: :assistant, content: '', tool_calls: { call.id => call }, input_tokens: 1_200)

    expect { chat.compact }.to raise_error(RubyLLM::PendingToolCallsError)
    expect(summaries(chat)).to be_empty
  end

  it 'never compacts inside a turn, between its tool round and its answer' do
    stub_replies(completion('Answer 6', input: 1_300), completion('The summary.'))
    chat = turns(chat_with, 6, input: 1_200)
    call = RubyLLM::ToolCall.new(id: 'call_1', name: 'lookup', arguments: {})
    chat.add_message(role: :user, content: 'Question 6')
    chat.add_message(role: :assistant, content: '', tool_calls: { call.id => call }, input_tokens: 1_250)
    chat.add_message(role: :tool, content: 'found', tool_call_id: call.id)

    chat.complete

    expect(sent(requests.first).last).to eq(%w[tool found])
    expect(chat.messages.last(2).map(&:content)).to eq(['Answer 6', 'The summary.'])
  end

  it 'compacts before the answer of a turn that starts above the threshold, and pauses with pause_after' do
    stub_replies(completion('The summary.'), completion('Answer 6'))
    chat = turns(chat_with(pause_after: true), 6, input: 1_200)

    paused = chat.ask('Question 6')

    expect(paused).to have_attributes(content: 'The summary.', role: :assistant)
    expect(chat.messages.last).to be(paused)
    expect(chat.complete.content).to eq('Answer 6')
    expect(sent(requests.last).last).to eq(['user', 'Question 6'])
  end

  it 'writes the summary on another registry model, at that model’s price' do
    anthropic = 'https://api.anthropic.com/v1/messages'
    stub_request(:post, anthropic).to_return_json(body: {
                                                    id: 'msg_1', type: 'message', role: 'assistant',
                                                    model: model_for(:anthropic), stop_reason: 'end_turn',
                                                    content: [{ type: 'text', text: 'The summary.' }],
                                                    usage: { input_tokens: 300, output_tokens: 40 }
                                                  })
    stub_replies(completion('Answer 6', input: 1_200))
    chat = turns(chat_with(model: model_for(:anthropic)), 6)

    chat.ask('Question 6')

    expect(chat.messages.last).to have_attributes(content: 'The summary.', provider: 'anthropic')
    expect(chat.usage_entries.last).to have_attributes(provider: 'anthropic', model: model_for(:anthropic))
    expect(chat.usage_entries.last.cost.total).to be_positive
  end

  it 'takes the summary model as a Model from the registry' do
    claude = RubyLLM.models.find(model_for(:anthropic), provider: :anthropic)

    expect(chat_with(model: claude).compaction[:model]).to be(claude)
  end

  it 'refuses a summary model the registry does not have' do
    expect { chat_with(model: 'no-such-model') }.to raise_error(RubyLLM::ModelNotFoundError)
  end

  it 'compacts on request below the threshold where the provider has no compaction endpoint' do
    stub_replies(completion('The summary.'))
    chat = turns(chat_with(at: 100_000), 6)

    summary = chat.compact

    expect(summary.compaction?).to be(true)
    expect(events('compaction.ruby_llm').size).to eq(1)
  end

  it 'has nothing to compact on request before the latest turn' do
    chat = turns(chat_with, 1)

    expect(chat.compact).to be_nil
    expect(summaries(chat)).to be_empty
  end

  it 'leaves a cancelled summary out and keeps the answer' do
    chat = turns(chat_with, 6)
    stub_request(:post, url).to_return(
      { body: completion('Answer 6', input: 1_200).to_json, headers: { 'Content-Type' => 'application/json' } },
      lambda do |_request|
        chat.cancel
        { body: completion('The summary.').to_json, headers: { 'Content-Type' => 'application/json' } }
      end
    )

    expect(chat.ask('Question 6').content).to eq('Answer 6')
    expect(summaries(chat)).to be_empty
  end
end
