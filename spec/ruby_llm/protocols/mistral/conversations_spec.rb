# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Mistral::Conversations do
  include_context 'with configured RubyLLM'

  let(:chat) { RubyLLM.chat(model: model_for(:mistral), provider: :mistral, protocol: :conversations) }
  let(:protocol) { RubyLLM::Providers::Mistral::Conversations.new(chat.provider, chat.model) }
  let(:confirmation_tool) do
    { web_search: { tool_configuration: { requires_confirmation: ['web_search'] } } }
  end
  let(:pending) do
    { 'object' => 'conversation.response', 'conversation_id' => 'conv_test', 'outputs' => [
      { 'type' => 'function.call', 'id' => 'fc_test', 'tool_call_id' => 'search_test', 'name' => 'web_search',
        'arguments' => '{"query":"Ruby"}', 'confirmation_status' => 'pending' }
    ], 'usage' => { 'prompt_tokens' => 20, 'completion_tokens' => 5 } }
  end

  it 'raises for one tool call per response, which completion_args cannot carry' do
    tool = Class.new(RubyLLM::Tool) { define_method(:name) { 'lookup' } }

    expect { chat.with_tools(tool).with_tool_options(calls: :one).ask_later('Hello').render }
      .to raise_error(ArgumentError, /does not accept calls: :one/)
  end

  it 'keeps Chat Completions as the default and registers the explicit conversations protocol' do
    expect(RubyLLM::Providers::Mistral.default_protocol).to eq(:chat_completions)
    expect(chat.ask_later('Hello').render).to include(store: false,
                                                      inputs: [{
                                                        type: 'message.input', role: 'user', content: 'Hello'
                                                      }])
  end

  it 'renders instructions, JSON Schema, limits, and temperature in their documented fields' do
    schema = { type: 'object', properties: { count: { type: 'integer' } }, required: ['count'] }
    payload = chat.with_instructions('Be concise').with_schema(schema).with_temperature(0.2)
                  .with_max_output_tokens(50).ask_later('Count').render
    expect(payload[:instructions]).to eq('Be concise')
    expect(payload[:completion_args]).to include(temperature: 0.2, max_tokens: 50)
    expect(payload.dig(:completion_args, :response_format, :type)).to eq('json_schema')
  end

  it 'deduplicates the shared web search and fetch tool while rendering every supported alias' do
    payload = chat.with_provider_tools(:web_search, :web_fetch, :code_execution, :image_generation,
                                       file_search: { library_ids: ['library_test'] }, mcp: { connector_id: 'docs' })
                  .ask_later('Hello').render
    expect(payload[:tools].map do |tool|
      tool['type']
    end).to eq(%w[web_search code_interpreter image_generation document_library connector])
  end

  it 'rejects hosted confirmations before sending a request' do
    chat.with_provider_tools(**confirmation_tool).ask_later('Find Ruby documentation')
    expect { chat.render }.to raise_error(ArgumentError, /require provider conversation storage/)
  end

  it 'rejects unexpected pending hosted confirmations without executing them as Ruby tools' do
    expect { protocol.send(:parse_completion_body, pending, raw: nil) }
      .to raise_error(RubyLLM::Error, /requires provider conversation storage/)
  end

  it 'replays edited history after serialization without continuing a remote conversation' do
    chat.ask_later('Remember violet')
    completed = pending.merge('outputs' => [{ 'type' => 'message.output', 'content' => 'OK' }])
    chat.add_message(protocol.send(:parse_completion_body, completed, raw: nil))
    restored = RubyLLM.chat(model: chat.model.id, provider: :mistral, protocol: :conversations)
    restored.messages = JSON.parse(JSON.generate(chat.messages.map(&:to_h))).map do |message|
      message.transform_keys(&:to_sym)
    end
    restored.messages.first.content.replace('Remember orange')
    restored.with_instructions('Be concise').ask_later('What color?')
    payload = restored.render
    expect(payload).to include(model: chat.model.id, store: false, instructions: 'Be concise')
    expect(payload[:inputs]).to include(include(content: 'Remember orange'), include(content: 'What color?'))
    expect(payload[:inputs]).to include('type' => 'message.output', 'content' => 'OK')
    expect(protocol.send(:completion_url)).to eq('conversations')
    expect(JSON.generate(payload)).not_to include('conv_test', 'Remember violet')
  end

  it 'keeps parallel function results consecutive and sends tool attachments in a user entry after them' do
    attachment = RubyLLM::Attachment.new(StringIO.new('png bytes'), filename: 'chart.png')
    chat.messages = [
      RubyLLM::Message.new(role: :user, content: 'Chart it'),
      RubyLLM::Message.new(role: :assistant, content: nil, tool_calls: {
                             'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'chart', arguments: {}),
                             'call_2' => RubyLLM::ToolCall.new(id: 'call_2', name: 'chart', arguments: {})
                           }),
      RubyLLM::Message.new(role: :tool, content: 'first', attachments: [attachment], tool_call_id: 'call_1'),
      RubyLLM::Message.new(role: :tool, content: 'second', tool_call_id: 'call_2')
    ]
    inputs = chat.render[:inputs]
    expect(inputs.last(3).map { |entry| entry[:type] }).to eq(%w[function.result function.result message.input])
    expect(inputs.last).to include(role: 'user')
    expect(inputs.last[:content].map { |part| part[:type] }).to eq(%w[text image_url])
    expect(inputs.last[:content].first[:text]).to eq('Attachments from tool call call_1:')
  end

  it 'keeps local function calls separate from completed hosted executions' do
    local = pending['outputs'].first.except('confirmation_status')
    output = %w[allowed denied].map do |status|
      pending['outputs'].first.merge('confirmation_status' => status, 'tool_call_id' => status)
    end
    message = protocol.send(:parse_completion_body, pending.merge('outputs' => output + [local]), raw: nil)
    expect(message.tool_calls.keys).to eq(['search_test'])
    expect(message.tool_calls.values).to all(have_attributes(remote?: false))
    expect(message.server_tool_calls.map(&:id)).to eq(%w[fc_test fc_test])
  end

  it 'parses hosted steps, citation markers, and connector input tokens without inflating output' do
    data = { 'outputs' => [
      { 'type' => 'tool.execution', 'name' => 'web_search', 'id' => 'search', 'arguments' => '{}',
        'info' => { 'result' => 'Ruby docs' } },
      { 'type' => 'message.output', 'content' => [
        { 'type' => 'text', 'text' => 'Ruby docs' },
        { 'type' => 'tool_reference', 'url' => 'https://www.ruby-lang.org', 'title' => 'Ruby' }
      ] }
    ], 'usage' => { 'prompt_tokens' => 20, 'completion_tokens' => 5, 'connector_tokens' => 100,
                    'total_tokens' => 125, 'connectors' => { 'web_search' => 1 } } }
    message = protocol.send(:parse_completion_body, data, raw: nil)
    expect(message.content).to eq('Ruby docs')
    expect(message.tokens).to have_attributes(input: 120, output: 5, server_tool_use: { 'web_search_requests' => 1 })
    expect(message.citations.first).to have_attributes(title: 'Ruby', start_index: 9, end_index: 9)
    expect(message.server_tool_calls.first).to have_attributes(name: 'web_search', result: { 'result' => 'Ruby docs' })
    expect(message.raw_content).to eq(data['outputs'])
  end

  it 'keeps generated provider files as typed attachments' do
    data = { 'outputs' => [{ 'type' => 'message.output', 'content' => [
      { 'type' => 'tool_file', 'tool' => 'image_generation', 'file_id' => 'image_test',
        'file_name' => 'circle', 'file_type' => 'png' }
    ] }] }
    message = protocol.send(:parse_completion_body, data, raw: nil)
    expect(message.attachments.first.source).to have_attributes(id: 'image_test', provider: 'mistral',
                                                                mime_type: 'image/png')
  end

  it 'replays actual hosted results without modifying the saved provider history' do
    entries = [
      { 'type' => 'tool.execution', 'id' => 'first', 'function' => 'lookup', 'arguments' => '{}',
        'info' => { 'result' => false } },
      { 'type' => 'tool.execution', 'id' => 'second', 'function' => 'lookup', 'arguments' => '{}',
        'info' => { 'result' => { 'answer' => 42 } } },
      { 'type' => 'message.output', 'content' => [
        { 'type' => 'tool_reference', 'title' => 'Ruby', 'url' => 'https://www.ruby-lang.org' }
      ] }
    ]
    message = RubyLLM::Message.new(role: :assistant, content: nil, raw_content: entries)
    rendered = protocol.send(:render_entries, [message])
    expect(rendered.filter_map { |entry| entry['result'] if entry['type'] == 'function.result' })
      .to eq(['false', '{"answer":42}'])
    expect(rendered.first['tool_call_id']).not_to eq(rendered[2]['tool_call_id'])
    expect(rendered.last['content']).to eq([{ 'type' => 'text', 'text' => '[Ruby](https://www.ruby-lang.org)' }])
    expect(message.raw_content).to eq(entries)
    expect(entries.first['type']).to eq('tool.execution')
  end

  it 'renders a Chat Completions turn as conversation entries instead of replaying its messages' do
    messages = [
      { 'role' => 'assistant', 'content' => '', 'tool_calls' => [{ 'id' => 'imagecall', 'type' => 'function' }] },
      { 'role' => 'tool', 'tool_call_id' => 'imagecall', 'content' => '{"url":"https://example.com/image.jpg"}' },
      { 'role' => 'assistant', 'content' => 'Your image.' }
    ]
    message = RubyLLM::Message.new(role: :assistant, content: 'Your image.', raw_content: messages)

    expect(protocol.send(:render_entries, [message]))
      .to eq([{ type: 'message.input', role: 'assistant', content: 'Your image.' }])
  end

  it 'raises ConnectionError for a conversation stream that closes before it is done, even after a whole one' do
    started = { 'type' => 'conversation.response.started' }
    done = { 'type' => 'conversation.response.done', 'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 1 } }
    streams = [[started, done], [started]]
    allow(protocol).to receive(:stream_events) do |*, &block|
      streams.shift.each(&block)
      instance_double(Faraday::Response)
    end
    protocol.send(:stream_response, {}) { |_chunk| nil }

    expect { protocol.send(:stream_response, {}) { |_chunk| nil } }
      .to raise_error(RubyLLM::ConnectionError, 'Provider stream ended before completion')
  end

  it 'rejects empty conversation streams and reports provider stream errors' do
    allow(protocol).to receive(:stream_events).and_return(instance_double(Faraday::Response))
    expect { protocol.send(:stream_response, {}) { |_chunk| nil } }.to raise_error(RubyLLM::Error) { |error|
      expect([error.class, error.message]).to eq([RubyLLM::Error, 'Provider returned no stream events'])
    }
    expect { protocol.send(:build_chunk, { 'type' => 'conversation.response.error', 'message' => 'Tool failed' }) }
      .to raise_error(RubyLLM::Error, 'Tool failed')
  end

  describe 'an error event in a stream' do
    def conversation(redact: false)
      RubyLLM.context { |config| config.redact_error_messages = redact }
             .chat(model: model_for(:mistral), provider: :mistral, protocol: :conversations)
    end

    def stub_stream(*events)
      body = events.map { |event| "event: #{event[:type]}\ndata: #{event.to_json}\n\n" }.join
      stub_request(:post, 'https://api.mistral.ai/v1/conversations').to_return(body:)
    end

    def stub_error(**) = stub_stream({ type: 'conversation.response.error', ** })

    def stream_error(**)
      conversation(**).ask('Hi') { |_chunk| nil }
    rescue RubyLLM::Error => e
      e
    end

    {
      400 => RubyLLM::BadRequestError, 401 => RubyLLM::UnauthorizedError, 429 => RubyLLM::RateLimitError,
      500 => RubyLLM::ServerError, 503 => RubyLLM::ServiceUnavailableError, 529 => RubyLLM::OverloadedError,
      599 => RubyLLM::Error
    }.each do |code, error_class|
      it "raises #{error_class} for code #{code}" do
        stub_error(code:, message: 'Internal detail')

        expect(stream_error).to be_an_instance_of(error_class).and have_attributes(
          message: 'Internal detail', provider_message: 'Internal detail', provider: 'mistral', error_code: nil,
          response: have_attributes(status: code)
        )
      end
    end

    [nil, 399, 600, 3505, '429'].each do |code|
      it "raises a plain error for code #{code.inspect}, which names no HTTP failure" do
        stub_error(code:, message: 'Internal detail')

        expect(stream_error).to be_an_instance_of(RubyLLM::Error).and have_attributes(
          message: 'Internal detail', provider_message: 'Internal detail', provider: 'mistral', response: nil
        )
      end
    end

    it 'says the conversation failed when the event has no message' do
      stub_error(code: 429)

      expect(stream_error).to be_an_instance_of(RubyLLM::Error).and have_attributes(
        message: 'Mistral conversation failed', provider_message: nil, provider: 'mistral'
      )
    end

    it 'hands an overloaded model to the fallback, before and after some text' do
      fallback = RubyLLM.models.find(model_for(:openai), provider: :openai)
      failure = { type: 'conversation.response.error', code: 503, message: 'Internal detail' }
      text = { type: 'message.output.delta', output_index: 0, id: 'msg', content: 'partial' }
      stub_request(:post, %r{\Ahttps://api\.openai\.com/}).to_return(body: <<~SSE)
        data: {"type":"response.output_text.delta","output_index":0,"content_index":0,"delta":"Hello"}

        data: {"type":"response.completed","response":{"status":"completed","output":[]}}

      SSE

      [[failure], [text, failure]].each do |events|
        stub_stream({ type: 'conversation.response.started', conversation_id: 'conv_test' }, *events)

        expect(conversation.with_fallbacks(fallback).ask('Hi') { |_chunk| nil }.content).to eq('Hello')
      end
    end

    it 'keeps what Mistral wrote out of a redacted message' do
      { 429 => 'mistral returned HTTP 429', 3505 => 'mistral returned an error' }.each do |code, message|
        stub_error(code:, message: 'Internal detail')

        expect(stream_error(redact: true)).to have_attributes(message:, provider_message: 'Internal detail')
      end
    end
  end

  it 'accumulates tool arguments, text, and final usage from Conversations events' do
    events = [
      { 'type' => 'conversation.response.started', 'conversation_id' => 'conv_test' },
      { 'type' => 'tool.execution.started', 'output_index' => 0, 'id' => 'exec', 'name' => 'code_interpreter',
        'arguments' => '' },
      { 'type' => 'tool.execution.delta', 'output_index' => 0, 'arguments' => '{"code":"1+1"}' },
      { 'type' => 'tool.execution.done', 'output_index' => 0, 'info' => { 'result' => '2' } },
      { 'type' => 'message.output.delta', 'output_index' => 1, 'content_index' => 0, 'id' => 'msg', 'content' => 'Tw' },
      { 'type' => 'message.output.delta', 'output_index' => 1, 'content_index' => 0, 'id' => 'msg', 'content' => 'o' },
      { 'type' => 'conversation.response.done',
        'usage' => { 'prompt_tokens' => 10, 'completion_tokens' => 2, 'connector_tokens' => 1,
                     'connectors' => { 'code_interpreter' => 1 } } }
    ]
    chunks = events.map { |event| protocol.send(:build_chunk, event) }
    expect(chunks.filter_map(&:content).join).to eq('Two')
    expect(chunks.last.tokens).to have_attributes(input: 11, output: 2,
                                                  server_tool_use: { 'code_execution_requests' => 1 })
    expect(chunks.last.server_tool_calls.first.input).to eq('{"code":"1+1"}')
    expect(chunks.last.raw_content.last['content']).to eq([{ 'type' => 'text', 'text' => 'Two' }])
  end
end
