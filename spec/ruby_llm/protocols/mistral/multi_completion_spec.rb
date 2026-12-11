# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Mistral::MultiCompletion do
  include_context 'with configured RubyLLM'

  let(:chat) { RubyLLM.chat(model: model_for(:mistral), provider: :mistral) }
  let(:protocol) { RubyLLM::Providers::Mistral::ChatCompletions.new(chat.provider, chat.model) }
  let(:call) do
    { 'id' => 'imagecall', 'type' => 'function', 'function' => { 'name' => 'generate_image', 'arguments' => '{}' },
      'metadata' => { 'tool_type' => 'image' } }
  end
  let(:messages) do
    [
      { 'role' => 'assistant', 'content' => '', 'tool_calls' => [call], 'index' => 0 },
      { 'role' => 'tool', 'tool_call_id' => 'imagecall', 'content' => '{"url":"https://example.com/image.jpg"}',
        'index' => 1 },
      { 'role' => 'assistant', 'content' => [
        { 'type' => 'text', 'text' => 'Your image.' },
        { 'type' => 'image_url', 'image_url' => 'https://example.com/image.jpg' }
      ], 'index' => 2 }
    ]
  end

  def body(messages, usage = {})
    { 'model' => chat.model.id, 'choices' => [{ 'messages' => messages, 'finish_reason' => 'stop' }], 'usage' => usage }
  end

  it 'parses completed hosted tools and images without scheduling a local tool' do
    message = protocol.send(:parse_completion_body, body(messages), raw: nil)
    expect(message.content).to eq('Your image.')
    expect(message.attachments.first.source.to_s).to eq('https://example.com/image.jpg')
    expect(message).not_to be_tool_call
    expect(message.server_tool_calls.first).to have_attributes(name: 'generate_image', id: 'imagecall')
    expect(message.raw_content).to eq(messages)
    expect(protocol.send(:render_messages, [message])).to eq(messages.map { |entry| entry.except('index') })
  end

  it 'renders a Conversations turn as a chat message instead of replaying its entries' do
    entries = [{ 'object' => 'entry', 'type' => 'message.output', 'id' => 'msg_test', 'role' => 'assistant',
                 'content' => 'Paris.' }]
    message = RubyLLM::Message.new(role: :assistant, content: 'Paris.', raw_content: entries)

    expect(protocol.send(:render_messages, [message])).to eq([{ role: 'assistant', content: 'Paris.' }])
  end

  it 'keeps an unanswered local function call separate from completed hosted calls' do
    local_call = { 'id' => 'localcall', 'type' => 'function',
                   'function' => { 'name' => 'calculate', 'arguments' => '{}' } }
    messages.last['tool_calls'] = [local_call]
    message = protocol.send(:parse_completion_body, body(messages), raw: nil)
    expect(message.tool_calls.keys).to eq(['localcall'])
    expect(message.tool_calls.values.first).not_to be_remote
  end

  it 'returns generated images when the assistant only links to the hosted tool result' do
    messages.last['content'] = 'Your image: https://example.com/image.jpg'

    message = protocol.send(:parse_completion_body, body(messages), raw: nil)

    expect(message.attachments.map { |attachment| attachment.source.to_s }).to eq(['https://example.com/image.jpg'])
    expect(message.content).to eq('Your image: https://example.com/image.jpg')
  end

  it 'does not treat URLs from local tools as generated images' do
    call.delete('metadata')
    messages.last['content'] = 'Here is a link.'

    message = protocol.send(:parse_completion_body, body(messages), raw: nil)

    expect(message.attachments).to be_empty
  end

  it 'refuses to execute an unfinished hosted call as a local tool' do
    expect { protocol.send(:parse_completion_body, body([messages.first]), raw: nil) }
      .to raise_error(RubyLLM::Error, /unfinished hosted tool/)
  end

  it 'renders only the hosted tools supported by Chat Completions without an invented request flag' do
    payload = chat.with_provider_tools(:image_generation, mcp: { connector_id: 'docs' }).ask_later('Draw').render
    expect(payload[:tools]).to eq([{ type: 'image_generation' }, { type: 'connector', connector_id: 'docs' }])
    expect(payload).not_to have_key(:multi_completion)
  end

  it 'sums separate streamed completions and does not expose tool result text as assistant output' do
    events = [
      { 'id' => 'first', 'choices' => [{ 'delta' => { 'index' => 0, 'role' => 'assistant',
                                                      'tool_calls' => [call.merge('index' => 0)] },
                                         'finish_reason' => 'tool_calls' }],
        'usage' => { 'prompt_tokens' => 10, 'completion_tokens' => 2, 'total_tokens' => 12 } },
      { 'id' => 'first', 'choices' => [{ 'delta' => messages[1] }] },
      { 'id' => 'second', 'choices' => [{ 'delta' => messages[2], 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 20, 'completion_tokens' => 3, 'total_tokens' => 23 } }
    ]
    allow(protocol).to receive(:stream_events).and_wrap_original do |_method, *_args, &block|
      events.each(&block)
      instance_double(Faraday::Response)
    end
    chunks = []
    message = protocol.send(:stream_response, { tools: [{ type: 'image_generation' }] }) { |chunk| chunks << chunk }
    expect(chunks.filter_map(&:content).join).to eq('Your image.')
    expect(message.tokens).to have_attributes(input: 30, output: 5)
    expect(message).not_to be_tool_call
    expect(message.attachments.size).to eq(1)
  end

  it 'raises ConnectionError for a tool stream that closes before its finish reason' do
    allow(protocol).to receive(:stream_events) do |*, &block|
      block.call('id' => 'first', 'choices' => [{ 'delta' => messages[2] }])
      instance_double(Faraday::Response)
    end

    expect { protocol.send(:stream_response, { tools: [{ type: 'image_generation' }] }) { |_chunk| nil } }
      .to raise_error(RubyLLM::ConnectionError, 'Provider stream ended before completion')
  end

  it 'raises the empty stream error for a tool stream with no events' do
    allow(protocol).to receive(:stream_events).and_return(instance_double(Faraday::Response))

    expect { protocol.send(:stream_response, { tools: [{ type: 'image_generation' }] }) { |_chunk| nil } }
      .to raise_error(RubyLLM::Error) { |error|
        expect([error.class, error.message]).to eq([RubyLLM::Error, 'Provider returned no stream events'])
      }
  end

  describe 'usage reported before a hosted tool stream ends' do
    let(:instrumenter) { CaptureInstrumenter.new }

    def tool_call
      { 'id' => 'first',
        'choices' => [{ 'delta' => messages[0].merge('tool_calls' => [call.merge('index' => 0)]),
                        'finish_reason' => 'tool_calls' }] }
    end

    def tool_result
      { 'id' => 'first', 'choices' => [{ 'delta' => messages[1] }] }
    end

    def partial_answer
      { 'id' => 'second', 'choices' => [{ 'delta' => { 'index' => 2, 'role' => 'assistant', 'content' => 'Your ' } }] }
    end

    around do |example|
      previous = RubyLLM.config.instrumenter
      RubyLLM.config.instrumenter = instrumenter
      example.run
    ensure
      RubyLLM.config.instrumenter = previous
    end

    def usage(input, output, cached = nil)
      { 'usage' => { 'prompt_tokens' => input, 'completion_tokens' => output,
                     'prompt_tokens_details' => ({ 'cached_tokens' => cached } if cached) }.compact }
    end

    def stream(*events)
      stub_request(:post, 'https://api.mistral.ai/v1/chat/completions').to_return(
        status: 200, headers: { 'Content-Type' => 'text/event-stream' },
        body: events.map { |event| "data: #{event.merge('model' => chat.model.id).to_json}\n\n" }.join
      )
    end

    def usage_events
      instrumenter.events.filter_map { |name, payload| payload if name == 'usage.ruby_llm' }
    end

    def draw(&block)
      chat.with_provider_tools(:image_generation).ask('Draw a square', &block || proc {})
    end

    it 'keeps the usage of a stream that closes before its answer finishes' do
      request = stream(tool_call.merge(usage(10, 2)), tool_result, partial_answer)

      expect { draw }.to raise_error(RubyLLM::ConnectionError, 'Provider stream ended before completion')
      expect(request).to have_been_requested.once
      expect(usage_events.map { |event| event[:status] }).to eq([:failed])
      expect(usage_events.first[:tokens]).to have_attributes(input: 10, output: 2)
    end

    it 'counts the latest report of each completion once' do
      stream(tool_call.merge(usage(10, 2)), tool_result.merge(usage(12, 3)),
             partial_answer.merge(usage(20, 4, 5)))

      expect { draw }.to raise_error(RubyLLM::ConnectionError)
      expect(usage_events.first[:tokens]).to have_attributes(input: 27, output: 7, cache_read: 5)
    end

    it 'keeps the usage and the error when the caller stops the stream' do
      stream(tool_call.merge(usage(10, 2)), tool_result, partial_answer)
      error = StandardError.new('stop')

      expect { draw { |chunk| raise error if chunk.content } }.to raise_error(error)
      expect(usage_events.first).to include(status: :failed)
      expect(usage_events.first[:tokens]).to have_attributes(input: 10, output: 2)
    end

    it 'leaves usage unknown until the provider reports it' do
      stream(tool_call, tool_result, partial_answer)

      expect { draw }.to raise_error(RubyLLM::ConnectionError)
      expect(usage_events.first[:tokens]).to have_attributes(input: nil, output: nil)
    end

    it 'records the summed usage once when the stream finishes' do
      answer = { 'id' => 'second', 'choices' => [{ 'delta' => messages[2], 'finish_reason' => 'stop' }] }
      stream(tool_call.merge(usage(10, 2)), tool_result, answer.merge(usage(20, 3)))

      expect(draw.tokens).to have_attributes(input: 30, output: 5)
      expect(usage_events.map { |event| event[:status] }).to eq([:succeeded])
      expect(usage_events.first[:tokens]).to have_attributes(input: 30, output: 5)
    end
  end

  it 'streams and downloads a hosted image through the default chat API', :live do
    chunks = []
    chat.with_provider_tools(:image_generation)
        .with_instructions('Generate the requested image once. Answer follow-up questions from the previous result.')
    response = chat.ask('Generate one image of a small blue square on a white background.') { |chunk| chunks << chunk }
    expect(chunks.filter_map(&:content).join).to eq(response.content)
    expect(response.server_tool_calls).to include(have_attributes(name: 'generate_image'))
    expect(response).not_to be_tool_call
    expect(response.attachments.first.content.bytesize).to be > 1000
    expect(response.tokens.input).to be_positive
    expect(chat.ask('What color was the square?').content).to match(/blue/i)
  end
end
