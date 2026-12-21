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

  def completion(content, input: 10, output: 5, finish_reason: 'stop')
    { id: 'chatcmpl-1', object: 'chat.completion', model: model_for(:openai),
      choices: [{ index: 0, message: { role: 'assistant', content: }, finish_reason: }],
      usage: { prompt_tokens: input, completion_tokens: output } }
  end

  def stub_replies(*replies)
    stub_request(:post, url).with { |request| requests << JSON.parse(request.body) }
                            .to_return(*replies.map { |reply| response_for(reply) })
  end

  # Summaries stream, so their replies go back as events.
  def summary_reply(content, **)
    completion(content, **).merge(streamed: true)
  end

  def response_for(reply)
    return { status: reply[:status], body: reply.except(:status).to_json } if reply[:status]
    return { status: 200, body: reply.to_json, headers: { 'Content-Type' => 'application/json' } } unless
      reply[:streamed]

    { status: 200, body: stream(reply), headers: { 'Content-Type' => 'text/event-stream' } }
  end

  def stream(reply)
    choice = reply[:choices].first
    [{ id: reply[:id], object: 'chat.completion.chunk', model: reply[:model],
       choices: [{ index: 0, delta: choice[:message], finish_reason: nil }] },
     { id: reply[:id], object: 'chat.completion.chunk', model: reply[:model],
       choices: [{ index: 0, delta: {}, finish_reason: choice[:finish_reason] }] },
     { id: reply[:id], object: 'chat.completion.chunk', model: reply[:model], choices: [], usage: reply[:usage] }]
      .map { |event| "data: #{event.to_json}\n\n" }.push("data: [DONE]\n\n").join
  end

  # The summary from a transcript, as for a summary model of its own,
  # without a second provider to stub.
  def from_transcript(chat)
    allow(chat).to receive(:summarized_in_place).and_return(nil)
    chat
  end

  def chat_with_image
    chat = from_transcript(chat_with(at: 100_000))
    image = File.expand_path('../fixtures/ruby.png', __dir__)
    chat.add_message(role: :user, content: 'Question 0', attachments: [image])
    chat.add_message(role: :assistant, content: 'Answer 0')
    turns(chat, 1)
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

  def sent_view(chat)
    RubyLLM::Chat::Compaction.view(chat.messages).map(&:content).first(3)
  end

  def sent(request)
    request['messages'].map { |message| [message['role'], message['content']] }
  end

  it 'summarizes after an answer that measured the threshold, keeping the latest turns' do
    stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.', input: 300, output: 40))
    chat = turns(chat_with, 6)

    answer = chat.ask('Question 6')

    expect(answer.content).to eq('Answer 6')
    expect(summaries(chat).size).to eq(1)
    expect(chat.messages.last).to have_attributes(content: 'The summary.', role: :assistant)
    expect(sent(requests.last)[0...-1]).to eq(sent(requests.first) + [['assistant', 'Answer 6']])
    expect(requests.last['messages'].last['content'])
      .to start_with('Write a summary of the conversation')
      .and include('Summarize only the conversation before the last 1 user messages', 'Do not call tools.')
    expect(requests.last).to include('stream' => true)
  end

  describe 'a summary written in place' do
    let(:lookup) do
      Class.new(RubyLLM::Tool) do
        description 'Looks something up'
        define_method(:name) { 'lookup' }
        define_method(:execute) { 'never run' }
      end
    end

    def tool_call_reply
      reply = summary_reply('')
      reply[:choices][0][:message][:tool_calls] =
        [{ index: 0, id: 'call_9', type: 'function', function: { name: 'lookup', arguments: '{}' } }]
      reply[:choices][0][:finish_reason] = 'tool_calls'
      reply
    end

    it 'sends the chat its own tools, so the request reads the prompt cache' do
      stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.'))
      chat = turns(chat_with.with_tools(lookup).with_instructions('Be brief.'), 6)

      chat.ask('Question 6')

      expect(requests.last['tools']).to eq(requests.first['tools'])
      expect(requests.last['messages'].first).to eq(requests.first['messages'].first)
      expect(summaries(chat).map(&:content)).to eq(['The summary.'])
    end

    it 'is written from a transcript instead when the model calls a tool' do
      stub_replies(completion('Answer 6', input: 1_200), tool_call_reply, summary_reply('The summary.'))
      chat = turns(chat_with.with_tools(lookup), 6)

      chat.ask('Question 6')

      expect(summaries(chat).map(&:content)).to eq(['The summary.'])
      expect(chat.messages.select(&:tool_result?)).to be_empty
      expect(requests.uniq.size).to eq(3)
      expect(requests.last).not_to have_key('tools')
      expect(requests.last['messages'].first['content']).to include('Write a summary of the conversation')
    end

    it 'is written in place when the summary model named is the chat own' do
      stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.'))
      chat = turns(chat_with(model: RubyLLM.models.find(model_for(:openai), provider: :openai)), 6)

      chat.ask('Question 6')

      expect(requests.last['messages'].last['content']).to include('Do not call tools.')
    end

    it 'does not count a model the chat provider does not know as the chat own' do
      chat = RubyLLM.chat(model: model_for(:openai), provider: :openai)
      unknown = RubyLLM::Model.new(id: 'no-such-model', provider: 'openai')

      expect(chat.send(:own_model?, unknown, chat.provider)).to be(false)
    end

    it 'is written from a transcript when a tool choice is forced' do
      stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.'))
      chat = turns(chat_with.with_tools(lookup).with_tool_options(choice: :required), 6)

      chat.ask('Question 6')

      expect(summaries(chat).map(&:content)).to eq(['The summary.'])
      expect(requests.uniq.last).not_to have_key('tools')
    end

    it 'counts a model named by an alias as the chat own' do
      chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
      model, provider = RubyLLM::Models.resolve(model_for(:anthropic))

      expect(model.id).not_to eq(chat.model.id)
      expect(chat.send(:own_model?, model, provider)).to be(true)
    end

    it 'is written from a transcript instead when the request fails' do
      stub_replies(completion('Answer 6', input: 1_200), { status: 400, error: { message: 'Unsupported' } },
                   summary_reply('The summary.'))
      chat = turns(chat_with, 6)

      chat.ask('Question 6')

      expect(summaries(chat).map(&:content)).to eq(['The summary.'])
      expect(requests.last['messages'].first['content']).to include('Write a summary of the conversation')
    end
  end

  it 'summarizes from a transcript when the summary has a model of its own' do
    stub_replies(completion('Answer 6', input: 1_200))
    stub_anthropic_summary
    chat = turns(chat_with(model: model_for(:anthropic)), 6)

    chat.ask('Question 6')

    expect(summaries(chat).map(&:content)).to eq(['The summary.'])
    expect(a_request(:post, 'https://api.anthropic.com/v1/messages').with do |request|
      body = JSON.parse(request.body)
      body['system'].to_s.include?('Write a summary of the conversation') && !body.key?('tools') &&
        body['messages'].last['content'].to_s.include?('Question 0')
    end).to have_been_made.once
  end

  it 'sends a summary model a transcript of the turns it covers, without tools' do
    stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.', input: 300, output: 40))
    chat = turns(from_transcript(chat_with), 6)

    chat.ask('Question 6')

    expect(summaries(chat).size).to eq(1)
    expect(requests.last['messages'].first['content']).to include('Write a summary of the conversation')
    expect(requests.last['messages'].last['content']).to include('Question 0', 'Write the summary now')
    expect(requests.last['messages'].last['content']).not_to include('Question 6')
    expect(requests.last).not_to have_key('tools')
  end

  it 'sends the summary in place of the turns it covers, after the instructions' do
    stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.'), completion('Answer 7'))
    chat = turns(chat_with.with_instructions('Be brief.'), 6)
    chat.ask('Question 6')

    chat.ask('Question 7')

    messages = sent(requests.last)
    expect(messages.first(3)).to eq([['developer', 'Be brief.'],
                                     ['user', "#{RubyLLM::Chat::Compaction::STANDS_IN}\nThe summary."],
                                     ['assistant', RubyLLM::Chat::Compaction::ACKNOWLEDGED]])
    expect(messages.map(&:last).join).not_to include('Question 0')
    expect(messages.last).to eq(['user', 'Question 7'])
    expect(chat.messages.map(&:content)).to include('Question 0')
  end

  it 'keeps what it sends before the latest turn the same from one request to the next' do
    stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.'),
                 completion('Answer 7', input: 600), completion('Answer 8', input: 650))
    chat = turns(chat_with, 6)
    chat.ask('Question 6')

    chat.ask('Question 7')
    chat.ask('Question 8')

    earlier, later = requests.last(2).map { |request| request['messages'].map(&:to_json) }
    expect(later.first(earlier.size)).to eq(earlier)
  end

  it 'waits until the conversation grows by a quarter of the threshold before summarizing again' do
    stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.'),
                 completion('Answer 7', input: 1_050), completion('Answer 8', input: 1_300), summary_reply('Again.'))
    chat = turns(chat_with, 6)
    chat.ask('Question 6')

    chat.ask('Question 7')
    expect(summaries(chat).size).to eq(1)

    chat.ask('Question 8')
    expect(summaries(chat).size).to eq(2)
  end

  it 'leaves out tool results the model already answered from in the turns it keeps, oldest first' do
    stub_replies(summary_reply('The summary.'))
    chat = chat_with(at: 60_000)
    3.times do |turn|
      chat.add_message(role: :user, content: "Question #{turn}")
      chat.add_message(role: :assistant, content: 'y' * 5_000, input_tokens: 100)
    end
    chat.add_message(role: :user, content: 'Question 3')
    3.times do |round|
      call = RubyLLM::ToolCall.new(id: "call_#{round}", name: 'lookup', arguments: {})
      chat.add_message(role: :assistant, content: '', tool_calls: { call.id => call })
      chat.add_message(role: :tool, content: 'x' * 35_000, tool_call_id: call.id)
    end
    chat.add_message(role: :assistant, content: 'Answer 3', input_tokens: 60_000)

    chat.complete

    view = RubyLLM::Chat::Compaction.view(chat.messages)
    expect(view.select(&:tool_result?).map(&:content))
      .to eq([RubyLLM::Chat::ContextBudget::LEFT_OUT, RubyLLM::Chat::ContextBudget::LEFT_OUT, 'x' * 35_000])
    expect(view.each_cons(2).select { |first, _| first.tool_call? }.map { |_, after| after.role }).to all(eq(:tool))
  end

  it 'records the summary in the usage ledger under the owner and instruments the compaction' do
    stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.', input: 300, output: 40))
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

  it 'compacts between a tool round and the answer once the round measured the threshold' do
    stub_replies(summary_reply('The summary.'), completion('Answer 6', input: 1_300))
    chat = turns(chat_with, 6, input: 1_200)
    call = RubyLLM::ToolCall.new(id: 'call_1', name: 'lookup', arguments: {})
    chat.add_message(role: :user, content: 'Question 6')
    chat.add_message(role: :assistant, content: '', tool_calls: { call.id => call }, input_tokens: 1_250)
    chat.add_message(role: :tool, content: 'found', tool_call_id: call.id)

    chat.complete

    expect(sent(requests.last).last).to eq(%w[tool found])
    expect(chat.messages.last(2).map(&:content)).to eq(['The summary.', 'Answer 6'])
  end

  it 'compacts before the answer of a turn that starts above the threshold, and pauses with pause_after' do
    stub_replies(summary_reply('The summary.'), completion('Answer 6'))
    chat = turns(chat_with(pause_after: true), 6, input: 1_200)

    paused = chat.ask('Question 6')

    expect(paused).to have_attributes(content: 'The summary.', role: :assistant)
    expect(chat.messages.last).to be(paused)
    expect(chat.complete.content).to eq('Answer 6')
    expect(sent(requests.last).last).to eq(['user', 'Question 6'])
  end

  def stub_anthropic_summary
    stub_request(:post, 'https://api.anthropic.com/v1/messages').to_return(anthropic_summary)
  end

  def anthropic_summary
    events = [
      { type: 'message_start',
        message: { id: 'msg_1', type: 'message', role: 'assistant', content: [], model: model_for(:anthropic),
                   usage: { input_tokens: 300, output_tokens: 1 } } },
      { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } },
      { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'The summary.' } },
      { type: 'content_block_stop', index: 0 },
      { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage: { output_tokens: 40 } },
      { type: 'message_stop' }
    ]
    { status: 200, headers: { 'Content-Type' => 'text/event-stream' },
      body: events.map { |event| "event: #{event[:type]}\ndata: #{event.to_json}\n\n" }.join }
  end

  it 'writes the summary on another registry model, at that model’s price' do
    stub_anthropic_summary
    stub_replies(completion('Answer 6', input: 1_200))
    chat = turns(chat_with(model: model_for(:anthropic)), 6)

    chat.ask('Question 6')

    expect(chat.messages.last).to have_attributes(content: 'The summary.', provider: 'anthropic')
    expect(chat.usage_entries.last).to have_attributes(provider: 'anthropic', model: model_for(:anthropic))
    expect(chat.usage_entries.last.cost.total).to be_positive
  end

  it 'names the model that writes the summary in compaction.ruby_llm' do
    stub_anthropic_summary
    stub_replies(completion('Answer 6', input: 1_200))
    chat = turns(chat_with(model: model_for(:anthropic)), 6)

    chat.ask('Question 6')

    expect(events('compaction.ruby_llm').last)
      .to include(provider: 'anthropic', model: model_for(:anthropic),
                  provider_class: 'Anthropic')
    expect(events('compaction.ruby_llm').last[:model_info].id).to eq(model_for(:anthropic))
  end

  it 'takes the summary model as a Model from the registry' do
    claude = RubyLLM.models.find(model_for(:anthropic), provider: :anthropic)

    expect(chat_with(model: claude).compaction[:model]).to be(claude)
  end

  it 'streams the summary and caps its output' do
    stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.'))

    turns(chat_with, 6).ask('Question 6')

    expect(requests.last).to include('stream' => true)
    expect(requests.last.values_at('max_tokens', 'max_completion_tokens').compact)
      .to eq([RubyLLM::Chat::Compaction::SUMMARY_ROOM])
  end

  it 'fits a covered tool result bigger than the summary model window into the summary request' do
    stub_replies(completion('Answer', input: 1_200), summary_reply('The summary.'))
    window = RubyLLM.models.find(model_for(:openai), provider: :openai).context_window
    chat = from_transcript(chat_with)
    call = RubyLLM::ToolCall.new(id: 'call_0', name: 'lookup', arguments: {})
    chat.add_message(role: :user, content: 'Question 0')
    chat.add_message(role: :assistant, content: '', tool_calls: { call.id => call })
    chat.add_message(role: :tool, content: 'x' * (window * 3), tool_call_id: call.id)
    turns(chat, 4)

    chat.ask('Question 5')

    expect(summaries(chat).size).to eq(1)
    expect(requests.last.to_json.length).to be < (window - RubyLLM::Chat::Compaction::SUMMARY_ROOM) * 2
  end

  describe 'with a summary model whose window is small' do
    def small_window(chat)
      allow(chat.model).to receive(:context_window).and_return(8_192)
      chat
    end

    def long_turns(chat, count)
      count.times do |turn|
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: "Answer #{turn} #{'x' * 40_000}", input_tokens: 100)
      end
      chat
    end

    it 'leaves the summary part of the window and sends it the turns it covers' do
      stub_replies(summary_reply('The summary.'))
      chat = turns(small_window(from_transcript(chat_with(at: 100_000))), 6)

      chat.compact

      expect(requests.last.values_at('max_tokens', 'max_completion_tokens').compact).to eq([2_048])
      expect(requests.last['messages'].last['content']).to include('Question 0', 'Question 1')
      expect(requests.last['messages'].last['content']).not_to include(RubyLLM::Chat::Compaction::EARLIER_LEFT_OUT)
    end

    it 'refuses on request to summarize turns that all had to be left out' do
      stub_replies(summary_reply('The summary.'))
      chat = long_turns(small_window(from_transcript(chat_with(at: 100_000))), 6)

      expect { chat.compact }.to raise_error(RubyLLM::ContextLengthExceededError)
      expect(summaries(chat)).to be_empty
      expect(requests).to be_empty
    end

    it 'logs and skips a summary of turns that all had to be left out, keeping the answer' do
      stub_replies(completion('Answer 6', input: 120_000), summary_reply('The summary.'))
      chat = long_turns(small_window(from_transcript(chat_with(at: 100_000))), 6)
      allow(RubyLLM.logger).to receive(:warn)

      expect(chat.ask('Question 6').content).to eq('Answer 6')
      expect(summaries(chat)).to be_empty
      expect(requests.pluck('stream')).not_to include(true)
      expect(RubyLLM.logger).to have_received(:warn).with(/could not compact the conversation/)
    end
  end

  describe 'with a context budget and a summary model of its own' do
    def looked_up(chat, count)
      count.times do |turn|
        id = "call_#{turn}"
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: '', input_tokens: 100,
                         tool_calls: { id => RubyLLM::ToolCall.new(id:, name: 'lookup', arguments: {}) })
        chat.add_message(role: :tool, content: "Result #{turn} #{'x' * 8_000}", tool_call_id: id)
        chat.add_message(role: :assistant, content: "Answer #{turn}", input_tokens: 100)
      end
      chat
    end

    it 'sends the summary model old tool results left out as the budget left them out of the answers' do
      stub_replies(summary_reply('The summary.'))
      chat = from_transcript(chat_with(at: 100_000)).with_context_budget(window: 10_000, per_request: 0.5)
      turns(looked_up(chat, 3), 3)

      chat.compact

      transcript = requests.last['messages'].last['content']
      expect(transcript).to include(RubyLLM::Chat::ContextBudget::LEFT_OUT, 'Result 2 ')
      expect(transcript.scan('x' * 8_000).size).to eq(1)
      expect(transcript.length).to be < 10_000 + 4_000
    end

    it 'leaves out of the transcript what the whole conversation left out, not just the covered turns' do
      stub_replies(summary_reply('The summary.'))
      chat = from_transcript(chat_with(at: 100_000)).with_context_budget(window: 10_000, per_request: 0.5)
      looked_up(chat, 3)
      chat.add_message(role: :user, content: 'Question 3')
      chat.add_message(role: :assistant, content: "Answer 3 #{'y' * 5_000}", input_tokens: 100)

      chat.compact

      transcript = requests.last['messages'].last['content']
      expect(transcript).not_to include('x' * 100)
      expect(transcript.scan(RubyLLM::Chat::ContextBudget::LEFT_OUT).size).to eq(3)
    end

    it 'keeps out of the transcript a result an earlier summary left out of the turns it kept' do
      stub_replies(summary_reply('The summary.'))
      chat = from_transcript(chat_with(at: 100_000)).with_context_budget(window: 10_000, per_request: 0.5)
      looked_up(chat, 1)
      chat.add_message(role: :assistant, content: 'Earlier summary.',
                       raw_content: { RubyLLM::Message::COMPACTION => { 'kept' => 4, 'left_out' => 3, 'from' => 0 } })
      turns(chat, 2)

      chat.compact

      transcript = requests.last['messages'].last['content']
      expect(transcript).to include(RubyLLM::Chat::ContextBudget::LEFT_OUT, 'Answer 0')
      expect(transcript).not_to include('x' * 100)
    end
  end

  describe 'a summary that did not finish' do
    {
      'cut off at its output limit' => { content: 'The summ', finish_reason: 'length' },
      'stopped by a content filter' => { content: 'The', finish_reason: 'content_filter' },
      'empty' => { content: '', finish_reason: 'stop' }
    }.each do |reason, reply|
      it "is never stored when #{reason}, and compact raises" do
        stub_replies(summary_reply(reply[:content], finish_reason: reply[:finish_reason]))
        chat = turns(chat_with(at: 100_000), 6)
        before = chat.messages.dup

        expect { chat.compact }.to raise_error(RubyLLM::Error, /summary/)
        expect(chat.messages).to eq(before)
      end
    end

    it 'leaves history as it was during a turn, so the next turn edge tries again' do
      stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summ', finish_reason: 'length'),
                   summary_reply('The summary.'), completion('Answer 7'))
      chat = turns(from_transcript(chat_with), 6)
      allow(RubyLLM.logger).to receive(:warn)

      expect(chat.ask('Question 6').content).to eq('Answer 6')
      expect(summaries(chat)).to be_empty
      expect(RubyLLM.logger).to have_received(:warn).with(/could not compact the conversation/)

      expect(chat.ask('Question 7').content).to eq('Answer 7')
      expect(summaries(chat).map(&:content)).to eq(['The summary.'])
    end

    it 'keeps the finish reason the summary came back with' do
      stub_replies(summary_reply('The summary.'))

      expect(turns(chat_with(at: 100_000), 6).compact.finish_reason).to eq(:stop)
    end
  end

  it 'warns once and never compacts for a model with no window and no at:' do
    stub_replies(completion('Answer', input: 10**7), completion('Again', input: 10**7))
    allow(RubyLLM.logger).to receive(:warn)
    chat = RubyLLM.chat(model: 'unlisted-model', provider: :openai, protocol: :chat_completions,
                        assume_model_exists: true).with_compaction
    turns(chat, 6)

    chat.ask('Question 6')
    chat.ask('Question 7')

    expect(summaries(chat)).to be_empty
    expect(RubyLLM.logger).to have_received(:warn).with(/never compacts\. Pass at:/).once
  end

  it 'refuses a summary model the registry does not have' do
    expect { chat_with(model: 'no-such-model') }.to raise_error(RubyLLM::ModelNotFoundError)
  end

  it 'compacts on request below the threshold where the provider has no compaction endpoint' do
    stub_replies(summary_reply('The summary.'))
    chat = turns(chat_with(at: 100_000), 6)

    summary = chat.compact

    expect(summary.compaction?).to be(true)
    expect(events('compaction.ruby_llm').size).to eq(1)
  end

  it 'compacts on request with its own instructions, without turning on automatic compaction' do
    stub_replies(summary_reply('The summary.'), completion('Answer 6', input: 1_000_000))
    chat = turns(RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol: :chat_completions), 6)

    summary = chat.compact(instructions: 'Keep names.')
    chat.ask('Question 6')

    expect(summary.compaction?).to be(true)
    expect(requests.first['messages'].last['content']).to start_with('Keep names.')
    expect(chat.compaction).to be_nil
    expect(summaries(chat)).to eq([summary])
  end

  it 'compacts on request with the instructions it is given, over the ones from with_compaction' do
    stub_replies(summary_reply('The summary.'))
    chat = turns(chat_with(at: 100_000, instructions: 'Keep dates.'), 6)

    chat.compact(instructions: 'Keep names.')

    expect(requests.first['messages'].last['content']).to start_with('Keep names.')
  end

  it 'compacts on request on the model it is given' do
    stub_anthropic_summary
    chat = turns(RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol: :chat_completions), 6)

    summary = chat.compact(model: model_for(:anthropic))

    expect(summary.model_id).to eq(model_for(:anthropic))
    expect(summary.content).to eq('The summary.')
  end

  it 'refuses to compact on request with a model the registry does not have' do
    chat = turns(RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol: :chat_completions), 6)

    expect { chat.compact(model: 'no-such-model') }.to raise_error(RubyLLM::ModelNotFoundError)
  end

  it 'compacts on request everything before the latest turn, however few turns there are' do
    stub_replies(summary_reply('The summary.'))
    chat = turns(from_transcript(chat_with(at: 100_000)), 2)

    summary = chat.compact

    expect(summary.compaction?).to be(true)
    expect(requests.last['messages'].last['content']).to include('Question 0')
    expect(requests.last['messages'].last['content']).not_to include('Question 1')
    expect(sent_view(chat)).to eq(["#{RubyLLM::Chat::Compaction::STANDS_IN}\nThe summary.",
                                   RubyLLM::Chat::Compaction::ACKNOWLEDGED, 'Question 1'])
  end

  it 'answers a steering message queued while the summary after the answer is written' do
    chat = turns(chat_with, 6)
    stub_request(:post, url).with { |request| requests << JSON.parse(request.body) }
                            .to_return(response_for(completion('Answer 6', input: 1_200)),
                                       lambda { |_request|
                                         chat.queue('Also check the dates')
                                         response_for(summary_reply('The summary.'))
                                       },
                                       response_for(completion('Dates checked', input: 600)))

    answer = chat.ask('Question 6')

    expect(answer.content).to eq('Dates checked')
    expect(chat.queued_messages).to be_empty
    expect(chat.messages.last(3).map(&:content)).to eq(['The summary.', 'Also check the dates', 'Dates checked'])
    expect(sent(requests.last).last).to eq(['user', 'Also check the dates'])
  end

  it 'answers a steering message queued while the summary after the answer fails' do
    chat = turns(chat_with, 6)
    allow(RubyLLM.logger).to receive(:warn)
    failure = { status: 400, body: { error: { message: 'Bad request' } }.to_json }
    stub_request(:post, url).to_return(response_for(completion('Answer 6', input: 1_200)),
                                       lambda { |_request|
                                         chat.queue('Also check the dates')
                                         failure
                                       },
                                       failure,
                                       response_for(completion('Dates checked', input: 600)))

    answer = chat.ask('Question 6')

    expect(answer.content).to eq('Dates checked')
    expect(chat.queued_messages).to be_empty
    expect(summaries(chat)).to be_empty
  end

  describe 'naming where an attachment is' do
    it 'names the file alone without a file store' do
      stub_replies(summary_reply('The summary.'))

      chat_with_image.compact

      expect(requests.last['messages'].last['content']).to include("Attached: ruby.png\n")
    end

    it 'names the file alone when the file store fails, and says so in the log' do
      stub_replies(summary_reply('The summary.'))
      chat = chat_with_image.with_file_store(:memory)
      allow(chat.instance_variable_get(:@file_references)).to receive(:store_attachment).and_raise(IOError)
      allow(RubyLLM.logger).to receive(:warn)

      chat.compact

      expect(requests.last['messages'].last['content']).to include("Attached: ruby.png\n")
      expect(RubyLLM.logger).to have_received(:warn).with(/IOError/)
    end
  end

  it 'compacts between rounds of a turn that starts from a queued message' do
    stub_replies(completion('Hello'))
    chat = chat_with
    chat.queue('Hi')

    expect(chat.complete.content).to eq('Hello')
  end

  it 'names where an attachment is in the chat files in the summary request' do
    stub_replies(summary_reply('The summary.'))
    chat = from_transcript(chat_with(at: 100_000)).with_file_store(:memory)
    image = File.expand_path('../fixtures/ruby.png', __dir__)
    chat.add_message(role: :user, content: 'Question 0', attachments: [image])
    chat.add_message(role: :assistant, content: 'Answer 0')
    turns(chat, 1)

    chat.compact

    expect(requests.last['messages'].last['content']).to match(/ruby\.png \(\S*ruby\.png in this chat's files\)/)
  end

  describe 'between the tool rounds of a long turn' do
    let(:lookup) do
      Class.new(RubyLLM::Tool) do
        description 'Looks something up'
        define_method(:name) { 'lookup' }
        define_method(:execute) { 'x' * 15_000 }
      end
    end
    let(:calls) { [] }

    def call_reply(id, input:)
      RubyLLM::Message.new(role: :assistant, content: '', input_tokens: input, output_tokens: 5,
                           finish_reason: :tool_calls,
                           tool_calls: { id => RubyLLM::ToolCall.new(id:, name: 'lookup', arguments: {}) })
    end

    def answer_reply(content, input:)
      RubyLLM::Message.new(role: :assistant, content:, input_tokens: input, output_tokens: 5, finish_reason: :stop)
    end

    def replying(chat, *replies)
      allow(chat.provider).to receive(:complete) do |messages, **, &_block|
        calls << { messages:, summary: messages.last.content.to_s.include?('Write the summary now') }
        replies.shift
      end
      chat
    end

    def results(request)
      request[:messages].select(&:tool_result?).map(&:content)
    end

    it 'leaves out results the model already answered from, then goes on, without a summary' do
      chat = replying(chat_with(at: 20_000).with_tools(lookup),
                      call_reply('call_1', input: 100), call_reply('call_2', input: 20_000),
                      call_reply('call_3', input: 21_000), answer_reply('Done', input: 21_500))

      expect(chat.ask('Look it all up').content).to eq('Done')

      expect(calls.count { |call| call[:summary] }).to eq(0)
      expect(chat.messages.count(&:compaction?)).to eq(1)
      expect(results(calls[2])).to eq([RubyLLM::Chat::ContextBudget::LEFT_OUT, 'x' * 15_000])
      expect(results(calls[3]).first).to eq(RubyLLM::Chat::ContextBudget::LEFT_OUT)
      expect(results(calls[3]).last).to eq('x' * 15_000)
    end

    it 'summarizes the turns before the running one when leaving results out is not enough' do
      chat = chat_with(at: 20_000).with_tools(lookup)
      2.times do |turn|
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: 'y' * 12_000, input_tokens: 100)
      end
      replying(chat, call_reply('call_1', input: 100), call_reply('call_2', input: 20_000),
               answer_reply('The summary.', input: 9_000), answer_reply('Done', input: 9_500))

      expect(chat.ask('Look it all up').content).to eq('Done')

      expect(calls.map { |call| call[:summary] }).to eq([false, false, true, false])
      sent = calls.last[:messages]
      expect(sent.map(&:content).join).not_to include('y' * 100)
      expect(sent.map(&:content)).to include('Look it all up')
      expect(results(calls.last)).to eq([RubyLLM::Chat::ContextBudget::LEFT_OUT, 'x' * 15_000])
      expect(sent.each_cons(2).select { |first, _| first.tool_call? }.map { |_, after| after.role }).to all(eq(:tool))
    end
  end

  describe 'with pause_after between the tool rounds of a long turn' do
    let(:lookup) do
      Class.new(RubyLLM::Tool) do
        description 'Looks something up'
        define_method(:name) { 'lookup' }
        define_method(:execute) { 'x' * 15_000 }
      end
    end

    def call_reply(id, input:)
      RubyLLM::Message.new(role: :assistant, content: '', input_tokens: input, output_tokens: 5,
                           finish_reason: :tool_calls,
                           tool_calls: { id => RubyLLM::ToolCall.new(id:, name: 'lookup', arguments: {}) })
    end

    def answer_reply(content, input:)
      RubyLLM::Message.new(role: :assistant, content:, input_tokens: input, output_tokens: 5, finish_reason: :stop)
    end

    def with_earlier_turns(chat)
      2.times do |turn|
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: 'y' * 12_000, input_tokens: 100)
      end
      chat
    end

    it 'returns the summary written between rounds and goes on when completed' do
      chat = with_earlier_turns(chat_with(at: 20_000, pause_after: true).with_tools(lookup))
      replies = [call_reply('call_1', input: 100), call_reply('call_2', input: 20_000),
                 answer_reply('The summary.', input: 9_000), answer_reply('Done', input: 9_500)]
      allow(chat.provider).to receive(:complete) { replies.shift }

      paused = chat.ask('Look it all up')

      expect(paused).to have_attributes(content: 'The summary.', compaction?: true)
      expect(replies.map(&:content)).to eq(['Done'])
      expect(chat.complete.content).to eq('Done')
    end

    it 'counts the tool rounds of the whole turn across a steering message after the summary' do
      chat = with_earlier_turns(chat_with(at: 20_000).with_tools(lookup).with_tool_options(rounds: 2))
      replies = [call_reply('call_1', input: 100), answer_reply('Found it', input: 20_000),
                 answer_reply('The summary.', input: 9_000), call_reply('call_2', input: 100),
                 call_reply('call_3', input: 100), answer_reply('Done', input: 100)]
      allow(chat.provider).to receive(:complete) do |messages, **|
        chat.queue('Look again') if messages.last.content.to_s.include?('Write the summary now')
        replies.shift
      end

      expect { chat.ask('Look it up') }.to raise_error(RubyLLM::ToolRoundLimitError)
      expect(chat.messages.count(&:tool_result?)).to eq(2)
    end
  end

  describe 'callbacks that raise' do
    it 'raises a callback error after the summary before the answer is stored, without answering' do
      stub_replies(summary_reply('The summary.'), completion('Answer 6'))
      chat = turns(chat_with, 6, input: 1_200)
      chat.after_message { |message| raise RubyLLM::Error, 'Callback failed' if message.compaction? }

      expect { chat.ask('Question 6') }.to raise_error(RubyLLM::Error, 'Callback failed')
      expect(requests.uniq.size).to eq(1)
    end

    it 'raises a too-long error from a callback after the reply is stored, without asking again' do
      stub_replies(completion('Answer 3'), summary_reply('The summary.'), completion('Answer again'))
      chat = turns(chat_with(at: 100_000), 3)
      chat.after_message do |message|
        raise RubyLLM::ContextLengthExceededError, 'Too long for the archive' if message.content == 'Answer 3'
      end

      expect { chat.ask('Question 3') }.to raise_error(RubyLLM::ContextLengthExceededError, /archive/)
      expect(requests.uniq.size).to eq(1)
      expect(summaries(chat)).to be_empty
    end
  end

  describe 'a too-long error the provider never sent' do
    it 'raises one from a before_request hook without compacting' do
      stub_replies(summary_reply('The summary.'), completion('Answer 3'))
      chat = turns(chat_with(at: 100_000), 3)
      raised = false
      chat.before_request do |_payload|
        next if raised

        raised = true
        raise RubyLLM::ContextLengthExceededError, 'Too long for the gateway'
      end

      expect { chat.ask('Question 3') }.to raise_error(RubyLLM::ContextLengthExceededError, /gateway/)
      expect(requests).to be_empty
      expect(summaries(chat)).to be_empty
    end

    it 'raises one from a stream block without asking again' do
      stub_replies(summary_reply('Answer 3'), summary_reply('The summary.'))
      chat = turns(chat_with(at: 100_000), 3)

      expect { chat.ask('Question 3') { |_chunk| raise RubyLLM::ContextLengthExceededError, 'Too long to show' } }
        .to raise_error(RubyLLM::ContextLengthExceededError, /to show/)
      expect(requests.uniq.size).to eq(1)
    end
  end

  it 'keeps the turns it planned to keep when a message lands while the summary is written' do
    chat = turns(chat_with(at: 100_000), 3)
    stub_request(:post, url).to_return(lambda { |_request|
      chat.add_message(role: :user, content: 'Staged')
      response_for(summary_reply('The summary.'))
    })

    chat.compact

    expect(RubyLLM::Chat::Compaction.view(chat.messages).drop(2).map(&:content))
      .to eq(['Question 2', "Answer 2 #{'detail ' * 20}", 'Staged'])
  end

  describe 'headers from with_headers' do
    it 'go to a summary model on the chat own provider' do
      stub_replies(summary_reply('The summary.'))
      chat = turns(chat_with(at: 100_000).with_headers('X-Gateway-Key' => 'gateway-secret'), 3)

      chat.compact

      expect(a_request(:post, url).with(headers: { 'X-Gateway-Key' => 'gateway-secret' })).to have_been_made
    end

    it 'never go to a summary model on another provider' do
      stub_anthropic_summary
      chat = turns(chat_with(at: 100_000).with_headers('X-Gateway-Key' => 'gateway-secret'), 3)

      chat.compact(model: model_for(:anthropic))

      expect(a_request(:post, 'https://api.anthropic.com/v1/messages')).to have_been_made
      expect(a_request(:post, 'https://api.anthropic.com/v1/messages')
               .with(headers: { 'X-Gateway-Key' => 'gateway-secret' })).not_to have_been_made
    end
  end

  describe 'a request the provider refuses as too long' do
    def too_long(limit = 128_000)
      { status: 400, error: { message: "This model's maximum context length is #{limit} tokens.",
                              type: 'invalid_request_error', code: 'context_length_exceeded' } }
    end

    it 'compacts everything before the latest turn and sends it once more' do
      stub_replies(too_long, summary_reply('The summary.'), completion('Answer 3'))
      chat = turns(chat_with(at: 100_000), 3)

      expect(chat.ask('Question 3').content).to eq('Answer 3')
      expect(summaries(chat).size).to eq(1)
      expect(requests.uniq[1]['messages'].first['content']).to include('Write a summary of the conversation')
      expect(sent(requests.last)).to eq([['user', "#{RubyLLM::Chat::Compaction::STANDS_IN}\nThe summary."],
                                         ['assistant', RubyLLM::Chat::Compaction::ACKNOWLEDGED],
                                         ['user', 'Question 3']])
    end

    it 'compacts and sends it once more while streaming' do
      stub_replies(too_long, summary_reply('The summary.'), summary_reply('Answer 3'))
      chunks = []
      chat = turns(chat_with(at: 100_000), 3)

      expect(chat.ask('Question 3') { |chunk| chunks << chunk.content }.content).to eq('Answer 3')
      expect(chunks.join).to eq('Answer 3')
    end

    it 'raises the refusal when there is nothing before the latest turn to compact' do
      stub_replies(too_long, completion('Never sent'))
      chat = chat_with(at: 100_000)

      expect { chat.ask('Question 0') }.to raise_error(RubyLLM::ContextLengthExceededError, /128000/)
      expect(summaries(chat)).to be_empty
    end

    it 'raises the first refusal when the request is still too long after compacting' do
      stub_replies(too_long, summary_reply('The summary.'), too_long(64_000), completion('Never sent'))
      chat = turns(chat_with(at: 100_000), 3)

      expect { chat.ask('Question 3') }.to raise_error(RubyLLM::ContextLengthExceededError, /128000/)
    end

    it 'raises the refusal when the summary fails' do
      stub_replies(too_long, { status: 400, error: { message: 'Bad request' } })
      chat = turns(chat_with(at: 100_000), 3)
      allow(RubyLLM.logger).to receive(:warn)

      expect { chat.ask('Question 3') }.to raise_error(RubyLLM::ContextLengthExceededError, /128000/)
      expect(RubyLLM.logger).to have_received(:warn).with(/refused as too long/)
    end

    it 'raises a callback error once the summary is stored, without sending the request again' do
      stub_replies(too_long, summary_reply('The summary.'), completion('Never sent'))
      chat = turns(chat_with(at: 100_000), 3)
      chat.after_message { |message| raise RubyLLM::Error, 'Callback failed' if message.compaction? }

      expect { chat.ask('Question 3') }.to raise_error(RubyLLM::Error, 'Callback failed')
      expect(requests.uniq.size).to eq(2)
    end

    it 'raises the refusal at once without compaction' do
      stub_replies(too_long, summary_reply('The summary.'))
      chat = turns(RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol: :chat_completions), 3)

      expect { chat.ask('Question 3') }.to raise_error(RubyLLM::ContextLengthExceededError)
      expect(summaries(chat)).to be_empty
    end
  end

  it 'has nothing to compact on request before the latest turn' do
    chat = turns(chat_with, 1)

    expect(chat.compact).to be_nil
    expect(summaries(chat)).to be_empty
  end

  it 'stops the turn when cancelled during the summary before the answer' do
    chat = turns(chat_with, 6, input: 1_200)
    stub_request(:post, url).with { |request| !(JSON.parse(request.body)['stream'] && chat.cancel.nil?) }
                            .to_return(response_for(summary_reply('The summary.')),
                                       response_for(completion('Answer 6')))

    expect { chat.ask('Question 6') }.to raise_error(RubyLLM::CancelledError)
    expect(summaries(chat)).to be_empty
    expect(chat.messages.last).to have_attributes(role: :user, content: 'Question 6')
    expect(chat).not_to be_cancelled
    expect(a_request(:post, url).with { |request| !JSON.parse(request.body)['stream'] }).not_to have_been_made
  end

  describe 'a summary whose model fails' do
    let(:fallbacks_seen) { [] }

    def unavailable
      { status: 503, error: { message: 'Service unavailable', type: 'server_error' } }
    end

    def anthropic_answer(content, input:)
      { status: 200, headers: { 'Content-Type' => 'application/json' },
        body: { id: 'msg_0', type: 'message', role: 'assistant', model: model_for(:anthropic),
                content: [{ type: 'text', text: content }], stop_reason: 'end_turn',
                usage: { input_tokens: input, output_tokens: 5 } }.to_json }
    end

    def anthropic_requests
      WebMock::RequestRegistry.instance.requested_signatures.hash
                              .select { |signature, _| signature.uri.host == 'api.anthropic.com' }.values.sum
    end

    def watching_fallbacks(chat)
      chat.before_fallback { |fallback| fallbacks_seen << [:before, fallback.from.id, fallback.to.id] }
      chat.after_fallback { |fallback| fallbacks_seen << [:after, fallback.to.id, fallback.fallback_error&.class] }
    end

    it 'writes a summary of its own model on the chat’s fallback, from a transcript, at once' do
      stub_anthropic_summary
      stub_replies(completion('Answer 6', input: 1_200), unavailable)
      chat = watching_fallbacks(turns(chat_with, 6).with_owner('account-1').with_fallbacks(model_for(:anthropic)))

      chat.ask('Question 6')

      expect(requests.uniq.size).to eq(2)
      expect(summaries(chat).last).to have_attributes(content: 'The summary.', provider: 'anthropic',
                                                      model_id: model_for(:anthropic))
      expect(summaries(chat).last).to be_stood_in
      expect(chat.usage_entries.last).to have_attributes(provider: 'anthropic', model: model_for(:anthropic),
                                                         owner: 'account-1', status: :succeeded)
      expect(fallbacks_seen).to eq([[:before, model_for(:openai), model_for(:anthropic)],
                                    [:after, model_for(:anthropic), nil]])
    end

    it 'writes a summary of another model on the chat’s fallbacks, in order' do
      stub_request(:post, 'https://api.anthropic.com/v1/messages').to_return(status: 529, body: '{}')
      first = model_for(:openai, :alternate_chat)
      second = model_for(:openai, :temperature)
      stub_replies(completion('Answer 6', input: 1_200), unavailable, summary_reply('The summary.'))
      chat = turns(chat_with(model: model_for(:anthropic)), 6)
             .with_fallbacks(first, RubyLLM::Models.find(second, provider: 'openai'))

      chat.ask('Question 6')

      expect(requests.uniq.pluck('model')).to eq([model_for(:openai), first, second])
      expect(summaries(chat).last).to have_attributes(content: 'The summary.', provider: 'openai')
      expect(chat.usage_entries.last).to have_attributes(provider: 'openai', model: second)
    end

    it 'starts a summary of its own model on the fallback that took over the turn' do
      stub_request(:post, 'https://api.anthropic.com/v1/messages')
        .to_return(anthropic_answer('Answer 6', input: 1_200)).then
        .to_return(anthropic_summary)
      stub_replies(unavailable)
      chat = turns(chat_with, 6).with_fallbacks(model_for(:anthropic))

      chat.ask('Question 6')

      expect(requests.uniq.size).to eq(1)
      expect(anthropic_requests).to eq(2)
      expect(summaries(chat).last).to have_attributes(content: 'The summary.', provider: 'anthropic')
      expect(events('compaction.ruby_llm').last).to include(model: model_for(:anthropic), provider: 'anthropic')
    end

    it 'leaves a summary a fallback wrote when an after_fallback callback raises' do
      stub_anthropic_summary
      stub_replies(unavailable)
      calls = 0
      chat = turns(chat_with, 6).with_fallbacks(model_for(:anthropic), model_for(:openai, :alternate_chat))
      chat.after_fallback { (calls += 1) == 1 && raise(RubyLLM::RateLimitError, 'From the callback') }

      expect { chat.compact }.to raise_error(RubyLLM::RateLimitError, 'From the callback')
      expect(calls).to eq(1)
      expect(anthropic_requests).to eq(1)
      expect(requests.uniq.pluck('model')).to eq([model_for(:openai)])
      expect(summaries(chat).map(&:content)).to eq(['The summary.'])
    end

    it 'finishes the fallback with the stored summary when an after_message callback raises' do
      stub_anthropic_summary
      stub_replies(unavailable)
      chat = watching_fallbacks(turns(chat_with, 6).with_fallbacks(model_for(:anthropic)))
      chat.after_message { |message| raise RubyLLM::Error, 'From the callback' if message.compaction? }

      expect { chat.compact }.to raise_error(RubyLLM::Error, 'From the callback')
      expect(summaries(chat).map(&:content)).to eq(['The summary.'])
      expect(fallbacks_seen).to eq([[:before, model_for(:openai), model_for(:anthropic)],
                                    [:after, model_for(:anthropic), nil]])
      expect(anthropic_requests).to eq(1)
    end

    it 'reports the stored summary and the fallback that wrote it' do
      stub_anthropic_summary
      stub_replies(unavailable)
      finished = nil
      chat = turns(chat_with, 6).with_fallbacks(model_for(:anthropic))
      chat.after_fallback { |fallback| finished = fallback }

      chat.compact

      expect(finished.response).to be(summaries(chat).last)
      expect(finished.response).to be_stood_in
      expect(events('compaction.ruby_llm').last).to include(
        provider: 'anthropic', provider_class: 'Anthropic', model: model_for(:anthropic),
        model_info: have_attributes(id: model_for(:anthropic), provider: 'anthropic')
      )
    end

    it 'raises an error from a fallback callback during a turn instead of logging it' do
      stub_request(:post, 'https://api.anthropic.com/v1/messages').to_return(status: 529, body: '{}')
      stub_replies(completion('Answer 6', input: 1_200), unavailable)
      chat = turns(chat_with, 6).with_fallbacks(model_for(:anthropic))
      chat.after_fallback { raise RubyLLM::Error, 'From the callback' }

      expect { chat.ask('Question 6') }.to raise_error(RubyLLM::Error, 'From the callback')
      expect(summaries(chat)).to be_empty
    end

    it 'raises an error from a fallback callback while recovering from a refusal' do
      stub_request(:post, 'https://api.anthropic.com/v1/messages').to_return(status: 529, body: '{}')
      stub_replies({ status: 400, error: { message: "This model's maximum context length is 128000 tokens.",
                                           type: 'invalid_request_error', code: 'context_length_exceeded' } },
                   unavailable)
      chat = turns(chat_with(at: 100_000), 3).with_fallbacks(model_for(:anthropic))
      chat.before_fallback { |fallback| raise RubyLLM::Error, 'From the callback' if fallback.to }

      expect { chat.ask('Question 3') }.to raise_error(RubyLLM::Error, 'From the callback')
    end

    it 'writes from a transcript on its own model when no fallback can be used' do
      stub_replies(completion('Answer 6', input: 1_200), unavailable, summary_reply('The summary.'))
      chat = turns(chat_with, 6).with_fallbacks('no-such-model')
      allow(RubyLLM.logger).to receive(:info)
      allow(RubyLLM.logger).to receive(:warn)

      chat.ask('Question 6')

      expect(summaries(chat).last).to have_attributes(content: 'The summary.', provider: 'openai')
      expect(summaries(chat).last).not_to be_stood_in
      expect(RubyLLM.logger).to have_received(:info).with(/could not write a summary in place/)
      expect(RubyLLM.logger).to have_received(:warn).with(/skipped fallback no-such-model/).once
    end

    it 'logs and keeps the answer when every fallback fails too, telling each fallback callback' do
      stub_request(:post, 'https://api.anthropic.com/v1/messages').to_return(status: 529, body: '{}')
      stub_replies(completion('Answer 6', input: 1_200), unavailable)
      chat = watching_fallbacks(turns(chat_with, 6).with_fallbacks(model_for(:anthropic)))
      allow(RubyLLM.logger).to receive(:warn)

      expect(chat.ask('Question 6').content).to eq('Answer 6')
      expect(summaries(chat)).to be_empty
      expect(fallbacks_seen.last).to eq([:after, model_for(:anthropic), RubyLLM::OverloadedError])
      expect(RubyLLM.logger).to have_received(:warn).with(/could not compact the conversation \(RubyLLM::OverloadedError\)/)
    end
  end

  describe 'a cancel while a summary is being written' do
    it 'stops the turn from the summary written in place, without a transcript' do
      stub_replies(completion('Answer 6'))
      chat = turns(chat_with, 6, input: 1_200)
      allow(chat).to receive(:in_place_completion).and_raise(RubyLLM::CancelledError)

      expect { chat.ask('Question 6') }.to raise_error(RubyLLM::CancelledError)
      expect(requests).to be_empty
    end

    it 'stops a request refused as too long, without sending it again' do
      stub_replies({ status: 400, error: { message: "This model's maximum context length is 128000 tokens.",
                                           code: 'context_length_exceeded' } })
      chat = turns(chat_with(at: 100_000), 3)
      allow(chat).to receive(:summary_completion).and_raise(RubyLLM::CancelledError)

      expect { chat.ask('Question 3') }.to raise_error(RubyLLM::CancelledError)
      expect(requests.uniq.size).to eq(1)
    end

    it 'stops compact while it names where an attachment is' do
      chat = chat_with_image.with_file_store(:memory)
      allow(chat.instance_variable_get(:@file_references)).to receive(:store_attachment)
        .and_raise(RubyLLM::CancelledError)

      expect { chat.compact }.to raise_error(RubyLLM::CancelledError)
    end
  end

  it 'pauses on the summary after the answer with pause_after, leaving steering for the next call' do
    chat = turns(chat_with(pause_after: true), 6)
    stub_request(:post, url).to_return(response_for(completion('Answer 6', input: 1_200)),
                                       lambda { |_request|
                                         chat.queue('Also check the dates')
                                         response_for(summary_reply('The summary.'))
                                       },
                                       response_for(completion('Dates checked', input: 600)))

    paused = chat.ask('Question 6')

    expect(paused).to have_attributes(content: 'The summary.', compaction?: true)
    expect(chat.queued_messages.map(&:content)).to eq(['Also check the dates'])
    expect(chat.complete.content).to eq('Dates checked')
  end

  it 'leaves steering queued when the summary after the answer is cancelled' do
    chat = turns(chat_with, 6)
    stub_request(:post, url).with { |request| requests << JSON.parse(request.body) }
                            .to_return(response_for(completion('Answer 6', input: 1_200)),
                                       lambda { |_request|
                                         chat.queue('Also check the dates')
                                         chat.cancel
                                         response_for(summary_reply('The summary.'))
                                       },
                                       response_for(completion('Dates checked')))

    expect(chat.ask('Question 6').content).to eq('Answer 6')
    expect(chat.queued_messages.map(&:content)).to eq(['Also check the dates'])
    expect(summaries(chat)).to be_empty
  end

  it 'leaves a cancelled summary out and keeps the answer' do
    chat = turns(chat_with, 6)
    stub_request(:post, url).with { |request| !(JSON.parse(request.body)['stream'] && chat.cancel.nil?) }
                            .to_return(response_for(completion('Answer 6', input: 1_200)),
                                       response_for(summary_reply('The summary.')))

    expect(chat.ask('Question 6').content).to eq('Answer 6')
    expect(summaries(chat)).to be_empty
  end

  describe 'with a cost limit' do
    def spending(chat, total)
      tokens = RubyLLM::Tokens.new(input: 1)
      chat.usage_entries << RubyLLM::Accounting::Usage::Entry.new(
        operation: :chat, provider: 'openai', model: chat.model.id, status: :succeeded,
        tokens:, cost: RubyLLM::Cost.from_h({ total: }, tokens:)
      )
    end

    it 'leaves the summary to the next turn once the answer spent the limit' do
      stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.'))
      chat = turns(chat_with, 6).with_tool_options(cost: 0.000001)

      expect(chat.ask('Question 6').content).to eq('Answer 6')
      expect(summaries(chat)).to be_empty
      expect(requests.uniq.size).to eq(1)
    end

    it 'writes no summary from a transcript once the one in place spent the limit' do
      stub_replies(completion('Answer 6', input: 1_200), summary_reply('The summary.'))
      chat = turns(chat_with, 6).with_tool_options(cost: 0.5)
      allow(chat).to receive(:summarized_in_place) { spending(chat, 1) && nil }

      expect(chat.ask('Question 6').content).to eq('Answer 6')
      expect(chat).to have_received(:summarized_in_place).once
      expect(summaries(chat)).to be_empty
      expect(requests.uniq.size).to eq(1)
    end

    it 'hands the summary to no fallback once its attempt spent the limit' do
      stub_replies(completion('Answer 6', input: 1_200))
      seen = []
      chat = turns(chat_with, 6).with_tool_options(cost: 0.5).with_fallbacks(model_for(:anthropic))
      chat.before_fallback { |fallback| seen << fallback }
      allow(chat).to receive(:write_summary) do
        spending(chat, 1)
        raise RubyLLM::RateLimitError, 'busy'
      end

      expect(chat.ask('Question 6').content).to eq('Answer 6')
      expect(chat).to have_received(:write_summary).once
      expect(seen).to be_empty
    end

    it 'does not limit a summary asked for with compact' do
      stub_replies(completion('Answer 6'), summary_reply('The summary.'))
      chat = turns(chat_with(at: 100_000), 6).with_tool_options(cost: 0.000001)
      allow(chat).to receive(:summarized_in_place) { spending(chat, 1) && nil }
      chat.ask('Question 6')

      expect(chat.compact.content).to eq('The summary.')
    end
  end
end
