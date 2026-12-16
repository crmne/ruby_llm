# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::OpenRouter::Chat do
  let(:provider) { RubyLLM::Providers::OpenRouter::ChatCompletions.allocate }

  describe '#parse_completion_response' do
    it 'raises RubyLLM::Error for a nil response body' do
      response = instance_double(Faraday::Response, body: nil)

      expect do
        provider.send(:parse_completion_response, response)
      end.to raise_error(RubyLLM::Error, 'Provider returned an empty response body')
    end

    it 'normalizes cached prompt tokens out of input tokens' do
      response_body = {
        'model' => 'openai/gpt-5.4-nano',
        'choices' => [
          {
            'message' => {
              'role' => 'assistant',
              'content' => 'Hello!'
            }
          }
        ],
        'usage' => {
          'prompt_tokens' => 12,
          'completion_tokens' => 4,
          'prompt_tokens_details' => { 'cached_tokens' => 6, 'cache_write_tokens' => 4 }
        }
      }

      response = instance_double(Faraday::Response, body: response_body)
      message = provider.send(:parse_completion_response, response)

      expect(message.tokens.input).to eq(2)
      expect(message.tokens.cache_read).to eq(6)
      expect(message.tokens.cache_write).to eq(4)
      expect(message.tokens.output).to eq(4)
    end

    it 'normalizes OpenAI-compatible reasoning tokens that are reported outside completion tokens' do
      response_body = {
        'model' => 'x-ai/grok-4-fast-reasoning',
        'choices' => [
          {
            'message' => {
              'role' => 'assistant',
              'content' => 'Hello!'
            }
          }
        ],
        'usage' => {
          'prompt_tokens' => 50,
          'completion_tokens' => 208,
          'total_tokens' => 2443,
          'completion_tokens_details' => { 'reasoning_tokens' => 2185 }
        }
      }

      response = instance_double(Faraday::Response, body: response_body)
      message = provider.send(:parse_completion_response, response)

      expect(message.tokens.output).to eq(2393)
      expect(message.tokens.thinking).to eq(2185)
    end

    it 'captures the reported cost from usage' do
      response_body = {
        'model' => 'meta-llama/llama-3.2-1b-instruct',
        'choices' => [
          { 'message' => { 'role' => 'assistant', 'content' => 'Hi!' } }
        ],
        'usage' => {
          'prompt_tokens' => 13,
          'completion_tokens' => 3,
          'total_tokens' => 16,
          'cost' => 9.54e-07,
          'is_byok' => false,
          'cost_details' => { 'upstream_inference_cost' => 9.54e-07 }
        }
      }

      response = instance_double(Faraday::Response, body: response_body)
      message = provider.send(:parse_completion_response, response)

      expect(message.tokens.reported_cost).to eq(9.54e-07)
      expect(message.cost.total).to eq(9.54e-07)
    end

    it 'adds the upstream inference cost to the OpenRouter fee on BYOK requests' do
      usage = {
        'cost' => 0.0001,
        'is_byok' => true,
        'cost_details' => { 'upstream_inference_cost' => 0.002 }
      }

      expect(provider.send(:reported_cost, usage)).to be_within(1e-12).of(0.0021)
    end

    it 'reports no cost when usage carries none' do
      expect(provider.send(:reported_cost, {})).to be_nil
    end
  end

  describe '#build_chunk' do
    it 'preserves raw finish reasons on streaming chunks' do
      chunk = provider.send(
        :build_chunk,
        {
          'model' => 'openai/gpt-5.4-nano',
          'choices' => [
            { 'delta' => { 'content' => '' }, 'finish_reason' => 'tool_calls' }
          ]
        }
      )

      expect(chunk.finish_reason).to eq(:tool_calls)
    end

    it 'streams refusal deltas as content' do
      chunk = provider.send(
        :build_chunk,
        {
          'model' => model_for(:openrouter),
          'choices' => [{ 'delta' => { 'content' => nil, 'refusal' => 'I cannot help' } }]
        }
      )

      expect(chunk.content).to eq('I cannot help')
    end

    it 'captures the reported cost from the final usage chunk' do
      chunk = provider.send(
        :build_chunk,
        {
          'model' => 'openai/gpt-5.4-nano',
          'choices' => [],
          'usage' => {
            'prompt_tokens' => 13,
            'completion_tokens' => 3,
            'cost' => 9.54e-07,
            'is_byok' => false
          }
        }
      )

      expect(chunk.tokens.reported_cost).to eq(9.54e-07)
    end

    it 'counts the web searches the final usage chunk reports' do
      chunk = provider.send(
        :build_chunk,
        {
          'model' => 'openai/gpt-5.2',
          'choices' => [],
          'usage' => {
            'prompt_tokens' => 10_977,
            'completion_tokens' => 367,
            'cost' => 0.04031575,
            'server_tool_use_details' => { 'web_search_requests' => 2 }
          }
        }
      )

      expect(chunk.tokens.server_tool_use).to eq('web_search_requests' => 2)
    end

    it 'keeps the url citations a streamed delta annotates' do
      chunk = provider.send(
        :build_chunk,
        {
          'model' => 'openai/gpt-5.2',
          'choices' => [
            {
              'index' => 0,
              'delta' => {
                'content' => '',
                'role' => 'assistant',
                'annotations' => [
                  {
                    'type' => 'url_citation',
                    'url_citation' => {
                      'url' => 'https://www.ruby-lang.org/en/downloads/',
                      'title' => 'Download Ruby | Ruby',
                      'start_index' => 54,
                      'end_index' => 112
                    }
                  }
                ]
              },
              'finish_reason' => nil
            }
          ]
        }
      )

      expect(chunk.citations.map(&:url)).to eq(['https://www.ruby-lang.org/en/downloads/'])
      expect(chunk.citations.first.title).to eq('Download Ruby | Ruby')
    end

    it 'leaves citations empty on a chunk that carries none' do
      chunk = provider.send(
        :build_chunk,
        { 'model' => 'openai/gpt-5.2', 'choices' => [{ 'index' => 0, 'delta' => { 'content' => 'Ruby' } }] }
      )

      expect(chunk.content).to eq('Ruby')
      expect(chunk.citations).to be_empty
    end

    it 'reads content filters' do
      filters = { 'hate' => { 'filtered' => false, 'severity' => 'safe' } }
      chunk = provider.send(
        :build_chunk, { 'choices' => [{ 'delta' => { 'content' => 'hi' }, 'content_filter_results' => filters }] }
      )

      expect(chunk.content_filters.map(&:category)).to eq(['hate'])
    end

    it 'appends streamed reasoning text to its detail in place' do
      delta = lambda do |text|
        detail = { 'type' => 'reasoning.text', 'index' => 0, 'text' => text }
        { 'choices' => [{ 'delta' => { 'reasoning_details' => [detail] } }] }
      end
      provider.send(:build_chunk, delta.call('Let'))
      text = provider.send(:build_chunk, delta.call(' me')).raw_reasoning.first['text']

      chunk = provider.send(:build_chunk, delta.call(' think'))

      expect(chunk.raw_reasoning.first['text']).to be(text).and eq('Let me think')
    end
  end

  it 'splits think tags out of a streamed answer' do
    context = RubyLLM.context do |config|
      config.openrouter_api_key = 'test'
      config.split_think_tags = true
    end
    events = [{ choices: [{ delta: { content: '<think>h' } }] },
              { choices: [{ delta: { content: 'm</think>hi' }, finish_reason: 'stop' }] }]
    stub_request(:post, /openrouter/).to_return(
      body: events.map { |event| "data: #{event.to_json}\n\n" }.join, headers: { 'Content-Type' => 'text/event-stream' }
    )

    message = context.chat(model: model_for(:openrouter), provider: :openrouter).ask('Hello') { |_chunk| nil }

    expect(message.content).to eq('hi')
    expect(message.thinking.text).to eq('hm')
  end

  describe '#render_messages' do
    it 'opts OpenRouter into native file parts for PDF attachments' do
      attachment = RubyLLM::Attachment.new(StringIO.new('pdf bytes'), filename: 'proposal.pdf')

      messages = [RubyLLM::Message.new(role: :user, content: 'Summarize this file', attachments: [attachment])]

      formatted = provider.send(:render_messages, messages)

      expect(formatted.dig(0, :content, 1, :type)).to eq('file')
      expect(formatted.dig(0, :content, 1, :file, :filename)).to eq('proposal.pdf')
    end

    it 'keeps non-PDF documents disabled for OpenRouter chat completions' do
      attachment = RubyLLM::Attachment.new(StringIO.new('docx bytes'), filename: 'proposal.docx')
      message = RubyLLM::Message.new(role: :user, content: 'Summarize this file', attachments: [attachment])

      expect do
        provider.send(:render_messages, [message])
      end.to raise_error(
        RubyLLM::UnsupportedAttachmentError,
        %r{Unsupported attachment type: application/vnd.openxmlformats-officedocument.wordprocessingml.document}
      )
    end

    it 'adds cache_control to a message marked as a cache boundary' do
      message = RubyLLM::Message.new(role: :user, content: 'Long context').cache_until_here

      formatted = provider.send(:render_messages, [message])

      expect(formatted.dig(0, :content, -1)).to include(cache_control: { type: 'ephemeral' })
    end

    it 'uses configured cache_control for a cache boundary' do
      message = RubyLLM::Message.new(role: :user, content: 'Long context').cache_until_here

      formatted = provider.send(:render_messages, [message], caching: { ttl: '1h' })

      expect(formatted.dig(0, :content, -1, :cache_control)).to eq(type: 'ephemeral', ttl: '1h')
    end

    it 'uses a boundary lifetime ahead of the configured ttl' do
      message = RubyLLM::Message.new(role: :user, content: 'Long context').cache_until_here(ttl: '1h')

      formatted = provider.send(:render_messages, [message], caching: { ttl: '5m' })

      expect(formatted.dig(0, :content, -1, :cache_control)).to eq(type: 'ephemeral', ttl: '1h')
    end
  end

  describe '#render_payload' do
    let(:model) { instance_double(RubyLLM::Model, id: 'anthropic/claude-haiku-4.5') }
    let(:messages) { [RubyLLM::Message.new(role: :user, content: 'Hello')] }

    before do
      allow(provider).to receive(:render_messages).and_return([{ role: 'user', content: 'Hello' }])
    end

    it 'omits disabled function definitions while preserving the tool choice' do
      tool = instance_double(RubyLLM::Tool)
      tools = { weather: tool }
      allow(provider).to receive(:tool_for).with(tool).and_return(type: 'function', function: { name: 'weather' })

      payload = provider.send(:render_payload, messages, tools: tools, temperature: nil, model: model,
                                                         tool_prefs: { choice: :none, calls: :one })

      expect(payload).not_to have_key(:tools)
      expect(payload).not_to have_key(:parallel_tool_calls)
      expect(payload[:tool_choice]).to eq(:none)
      expect(tools).to eq(weather: tool)

      enabled = provider.send(:render_payload, messages, tools: tools, temperature: nil, model: model,
                                                         tool_prefs: { choice: :auto })
      expect(enabled[:tools]).to eq([{ type: 'function', function: { name: 'weather' } }])
      expect(enabled[:tool_choice]).to eq(:auto)
    end

    it 'uses canonical wrapped schema payload' do
      schema = {
        name: 'response',
        schema: {
          type: 'object',
          properties: {
            answer: { type: 'string' }
          }
        },
        strict: true
      }

      payload = provider.send(
        :render_payload,
        messages,
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        schema: schema
      )

      expect(payload[:response_format][:json_schema][:name]).to eq('response')
      expect(payload[:response_format][:json_schema][:schema]).to eq(schema[:schema])
      expect(payload[:response_format][:json_schema][:strict]).to be(true)
    end

    it 'uses wrapper schema name and inner schema' do
      schema = {
        name: 'PersonSchema',
        schema: {
          type: 'object',
          properties: {
            name: { type: 'string' }
          }
        },
        strict: false
      }

      payload = provider.send(
        :render_payload,
        messages,
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        schema: schema
      )

      expect(payload[:response_format][:json_schema][:name]).to eq('PersonSchema')
      expect(payload[:response_format][:json_schema][:schema]).to eq(schema[:schema])
      expect(payload[:response_format][:json_schema][:strict]).to be(false)
    end

    it 'adds top-level automatic cache_control when caching is enabled without explicit boundaries' do
      payload = provider.send(
        :render_payload,
        messages,
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        caching: { ttl: '1h' }
      )

      expect(payload[:cache_control]).to eq(type: 'ephemeral', ttl: '1h')
    end

    it 'adds top-level cache_control alongside an explicit boundary' do
      allow(provider).to receive(:render_messages).and_call_original
      messages = [
        RubyLLM::Message.new(role: :user, content: 'Long context').cache_until_here,
        RubyLLM::Message.new(role: :user, content: 'Latest question')
      ]

      payload = provider.send(
        :render_payload,
        messages,
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        caching: { ttl: '1h' }
      )

      expect(payload[:cache_control]).to eq(type: 'ephemeral', ttl: '1h')
      expect(payload.dig(:messages, 0, :content, -1, :cache_control)).to eq(type: 'ephemeral', ttl: '1h')
    end

    it 'rejects caching options it cannot render' do
      expect do
        provider.send(
          :render_payload,
          messages,
          tools: {},
          temperature: nil,
          model: model,
          stream: false,
          caching: { retention: '24h' }
        )
      end.to raise_error(ArgumentError, /OpenRouter prompt caching accepts :ttl/)
    end
  end

  describe '#build_reasoning' do
    it 'is nil when thinking is off' do
      expect(provider.send(:build_reasoning, nil)).to be_nil
      expect(provider.send(:build_reasoning, RubyLLM::Thinking::Config.new)).to be_nil
    end

    it 'sends the effort' do
      expect(provider.send(:build_reasoning, RubyLLM::Thinking::Config.new(effort: :high))).to eq(effort: 'high')
    end

    it 'sends the budget as max_tokens' do
      expect(provider.send(:build_reasoning, RubyLLM::Thinking::Config.new(budget: 2048))).to eq(max_tokens: 2048)
    end

    it 'falls back to just enabling reasoning' do
      config = Struct.new(:enabled?).new(true)

      expect(provider.send(:build_reasoning, config)).to eq(enabled: true)
    end
  end

  describe '#render_thinking' do
    before { provider.instance_variable_set(:@provider, RubyLLM::Providers::OpenRouter.allocate) }

    def answer(thinking, producer: 'openrouter')
      usage = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: producer, model: 'claude-haiku-4-5',
                                                    status: :succeeded)
      RubyLLM::Message.new(role: :assistant, content: 'done', thinking:, usage_entries: producer ? [usage] : nil)
    end

    it 'ignores native replay data from another protocol' do
      message = RubyLLM::Message.new(
        role: :assistant, content: 'done',
        raw_reasoning: { 'anthropic' => [{ 'type' => 'redacted_thinking', 'data' => 'encrypted' }] }
      )

      expect(provider.send(:render_thinking, message)).to eq({})
    end

    it 'is empty for a user message or one without thinking' do
      expect(provider.send(:render_thinking, RubyLLM::Message.new(role: :user, content: 'hi'))).to eq({})
      expect(provider.send(:render_thinking, RubyLLM::Message.new(role: :assistant, content: 'hi'))).to eq({})
    end

    it 'sends reasoning text with its signature' do
      message = answer(RubyLLM::Thinking.new(text: 'why', signature: 'sig'))

      expect(provider.send(:render_thinking, message)).to eq(
        reasoning_details: [{ type: 'reasoning.text', text: 'why', signature: 'sig' }]
      )
    end

    it 'sends a signature-only block as encrypted reasoning' do
      message = answer(RubyLLM::Thinking.new(signature: 'sig'))

      expect(provider.send(:render_thinking, message)).to eq(
        reasoning_details: [{ type: 'reasoning.encrypted', data: 'sig' }]
      )
    end

    it 'sends no reasoning whose producer is unknown' do
      message = answer(RubyLLM::Thinking.new(text: 'why', signature: 'gemini-signature'), producer: nil)

      expect(provider.send(:render_thinking, message)).to eq({})
    end

    it 'sends the reasoning details OpenRouter returned whoever is known to have produced them' do
      details = [{ 'type' => 'reasoning.text', 'text' => 'why', 'signature' => 'sig', 'index' => 0 }]
      message = RubyLLM::Message.new(role: :assistant, content: 'done', raw_reasoning: details)

      expect(provider.send(:render_thinking, message)).to eq(reasoning_details: details)
    end
  end

  describe 'reasoning details on the way back' do
    it 'joins reasoning text and summary details' do
      message_data = {
        'reasoning_details' => [
          { 'type' => 'reasoning.text', 'text' => 'first ' },
          { 'type' => 'reasoning.summary', 'summary' => 'second' },
          { 'type' => 'reasoning.encrypted', 'data' => 'blob' }
        ]
      }

      expect(provider.send(:parse_thinking_text, message_data)).to eq('first second')
    end

    it 'is nil when the response carries no reasoning details' do
      expect(provider.send(:parse_thinking_text, {})).to be_nil
      expect(provider.send(:parse_thinking_signature, {})).to be_nil
    end

    it 'is nil when the details carry no text' do
      expect(provider.send(:parse_thinking_text, { 'reasoning_details' => [] })).to be_nil
    end

    it 'prefers an explicit signature over encrypted data' do
      message_data = {
        'reasoning_details' => [
          { 'type' => 'reasoning.encrypted', 'data' => 'blob' },
          { 'type' => 'reasoning.text', 'signature' => 'sig' }
        ]
      }

      expect(provider.send(:parse_thinking_signature, message_data)).to eq('sig')
    end

    it 'falls back to encrypted data' do
      message_data = { 'reasoning_details' => [{ 'type' => 'reasoning.encrypted', 'data' => 'blob' }] }

      expect(provider.send(:parse_thinking_signature, message_data)).to eq('blob')
    end
  end

  describe '#inject_cache_control' do
    it 'wraps plain text content in a cacheable block' do
      expect(provider.send(:inject_cache_control, 'hello')).to eq(
        [{ type: 'text', text: 'hello', cache_control: { type: 'ephemeral' } }]
      )
    end

    it 'leaves empty content alone' do
      expect(provider.send(:inject_cache_control, [])).to eq([])
    end

    it 'leaves a block that already carries cache_control alone' do
      blocks = [{ type: 'text', text: 'hello', cache_control: { type: 'ephemeral' } }]

      expect(provider.send(:inject_cache_control, blocks)).to eq(blocks)
    end

    it 'leaves a trailing block it cannot annotate alone' do
      expect(provider.send(:inject_cache_control, ['plain'])).to eq(['plain'])
    end
  end

  describe 'errors reported with a 200 status' do
    include_context 'with configured RubyLLM'

    let(:chat) { RubyLLM.chat(model: model_for(:openrouter), provider: :openrouter) }

    def respond_with(body, content_type)
      stub_request(:post, 'https://openrouter.ai/api/v1/chat/completions')
        .to_return(status: 200, body:, headers: { 'Content-Type' => content_type })
    end

    it 'raises the error an event reports in the middle of a stream by its code' do
      respond_with(<<~SSE, 'text/event-stream')
        data: {"id":"gen-1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"Hel"}}]}

        data: {"id":"gen-1","object":"chat.completion.chunk","error":{"code":502,"message":"Provider returned error"},"choices":[{"index":0,"delta":{"content":""},"finish_reason":"error"}]}

      SSE

      expect { chat.ask('Hello') { |_chunk| nil } }
        .to raise_error(RubyLLM::ServiceUnavailableError, 'Provider returned error')
    end

    it 'raises the error a response body reports by its code' do
      respond_with({ id: 'gen-1', error: { code: 429, message: 'Provider returned error' } }.to_json,
                   'application/json')

      expect { chat.ask('Hello') }.to raise_error(RubyLLM::RateLimitError, 'Provider returned error')
    end
  end

  describe 'a tool call the output limit cut off, reported as tool_calls' do
    include_context 'with configured RubyLLM'

    let(:chat) { RubyLLM.chat(model: model_for(:openrouter), provider: :openrouter).with_tools(tool) }
    let(:tool) do
      Class.new(RubyLLM::Tool) do
        description 'Writes a note'

        def name = 'write_note'

        def execute(text:) = text
      end
    end

    def stub_completions(content_type, *bodies)
      stub_request(:post, 'https://openrouter.ai/api/v1/chat/completions')
        .to_return(bodies.map { |body| { status: 200, body:, headers: { 'Content-Type' => content_type } } })
    end

    def sse(*choices)
      events = choices.map { |choice| "data: #{{ id: 'gen-1', choices: [choice] }.to_json}\n\n" }
      "#{events.join}data: [DONE]\n\n"
    end

    def tool_call(arguments)
      { index: 0, id: 'call_1', type: 'function', function: { name: 'write_note', arguments: } }
    end

    it 'raises ToolCallTruncatedError for a response' do
      cut_off = { index: 0, finish_reason: 'tool_calls', native_finish_reason: 'length',
                  message: { role: 'assistant', content: nil, tool_calls: [tool_call('{"text":"Dear')] } }
      answer = { index: 0, finish_reason: 'stop', message: { role: 'assistant', content: 'Done' } }
      request = stub_completions('application/json', *[cut_off, answer].map { |choice| { choices: [choice] }.to_json })

      expect { chat.ask('Write a note') }.to raise_error(RubyLLM::ToolCallTruncatedError)
      expect(request).to have_been_requested.once
    end

    it 'raises ToolCallTruncatedError for a stream' do
      cut_off = sse(
        { index: 0, delta: { role: 'assistant', tool_calls: [tool_call('{"text":"Dear')] }, finish_reason: nil },
        { index: 0, delta: { content: '' }, finish_reason: 'tool_calls', native_finish_reason: 'length' }
      )
      answer = sse({ index: 0, delta: { role: 'assistant', content: 'Done' }, finish_reason: 'stop' })
      request = stub_completions('text/event-stream', cut_off, answer)

      expect { chat.ask('Write a note') { |_chunk| nil } }.to raise_error(RubyLLM::ToolCallTruncatedError)
      expect(request).to have_been_requested.once
    end

    TEST_MODELS.fetch(:cut_off_tool_call).each do |row|
      context "with #{row[:model]}", :live do
        let(:chat) do
          RubyLLM.chat(model: row[:model], provider: row[:provider])
                 .with_tools(tool).with_tool_options(choice: :required).with_max_output_tokens(200)
        end
        let(:prompt) { 'Write a note that lists every number from 1 to 500.' }

        it 'raises ToolCallTruncatedError for a response' do
          expect { chat.ask(prompt) }.to raise_error(RubyLLM::ToolCallTruncatedError)
        end

        it 'raises ToolCallTruncatedError for a stream' do
          expect { chat.ask(prompt) { |_chunk| nil } }.to raise_error(RubyLLM::ToolCallTruncatedError)
        end
      end
    end
  end

  describe '#parse_finish_reason' do
    def parse(**choice)
      provider.send(:parse_finish_reason, { 'choices' => [choice.transform_keys(&:to_s)] })
    end

    it 'reads the native reason only when it names the output limit' do
      expect(parse(finish_reason: 'tool_calls', native_finish_reason: 'length')).to eq(:max_tokens)
      expect(parse(finish_reason: 'tool_calls', native_finish_reason: 'max_output_tokens')).to eq(:max_tokens)
      expect(parse(finish_reason: 'tool_calls', native_finish_reason: 'tool_use')).to eq(:tool_calls)
      expect(parse(finish_reason: 'stop', native_finish_reason: 'end_turn')).to eq(:stop)
      expect(parse(finish_reason: 'length')).to eq(:max_tokens)
    end

    it 'returns nil for an event without choices' do
      expect(provider.send(:parse_finish_reason, { 'choices' => [] })).to be_nil
    end
  end
end
