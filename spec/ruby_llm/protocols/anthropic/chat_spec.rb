# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Anthropic::Chat do
  describe '.parse_completion_response' do
    it 'normalizes stop_reason into finish_reason' do
      protocol = RubyLLM::Protocols::Anthropic.allocate
      response = instance_double(
        Faraday::Response,
        body: {
          'model' => 'claude-sonnet-4-5',
          'content' => [{ 'type' => 'text', 'text' => 'Hello' }],
          'stop_reason' => 'max_tokens',
          'usage' => {}
        }
      )

      message = protocol.send(:parse_completion_response, response)

      expect(message.finish_reason).to eq(:max_tokens)
    end

    it 'leaves the finish_reason empty when the response has no stop_reason' do
      expect(described_class.normalize_finish_reason(nil)).to be_nil
    end
  end

  describe 'a response that never matched its schema' do
    include_context 'with configured RubyLLM'

    let(:call) { { 'type' => 'tool_use', 'id' => 'toolu_1', 'name' => 'weather', 'input' => { 'city' => 'Rome' } } }
    let(:search) { { 'type' => 'server_tool_use', 'id' => 'srv_1', 'name' => 'web_search', 'input' => {} } }
    let(:text) { { 'type' => 'text', 'text' => '{"city":' } }
    let(:tool) do
      Class.new(RubyLLM::Tool) do
        description 'Returns the weather in a city'
        parameter :city, description: 'City name'

        def self.name = 'Weather'
        def execute(city:) = raise("ran for #{city}")
      end
    end

    def parse(content, stop_reason)
      body = { 'model' => 'claude-sonnet-5-6', 'content' => content, 'stop_reason' => stop_reason, 'usage' => {} }
      RubyLLM::Protocols::Anthropic.allocate.send(:parse_completion_response,
                                                  instance_double(Faraday::Response, body:))
    end

    it 'keeps the stop reason as its own finish reason' do
      expect(described_class.finish_reasons).to include('schema_enforcement_failed' => :schema_enforcement_failed)
    end

    it 'drops the tool calls and keeps the rest' do
      message = parse([search, text, call], 'schema_enforcement_failed')

      expect([message.finish_reason, message.tool_calls.to_h, message.content, message.raw_content])
        .to eq([:schema_enforcement_failed, {}, '{"city":', [search, text]])
    end

    it 'keeps the tool calls of any other response' do
      expect(parse([call], 'tool_use').tool_calls.to_h.values.map(&:name)).to eq(['weather'])
    end

    it 'runs none of the tool calls' do
      request = stub_request(:post, %r{/v1/messages}).to_return(
        body: { content: [call], stop_reason: 'schema_enforcement_failed', usage: {} }.to_json,
        headers: { 'Content-Type' => 'application/json' }
      )
      chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_tools(tool)

      expect(chat.ask('Weather in Rome?').finish_reason).to eq(:schema_enforcement_failed)
      expect(request).to have_been_requested.once
    end
  end

  describe '.parse_answer_text' do
    let(:search) { { 'type' => 'server_tool_use', 'id' => 'srv_1', 'name' => 'web_search', 'input' => {} } }
    let(:result) { { 'type' => 'web_search_tool_result', 'tool_use_id' => 'srv_1', 'content' => [] } }

    def message(raw_content)
      content = raw_content.filter_map { |block| block['text'] }.join
      RubyLLM::Message.new(role: :assistant, provider: 'anthropic', content:, raw_content:)
    end

    it 'reads the last text block of a turn that ran server tools' do
      reply = message([{ 'type' => 'text', 'text' => 'Searching.' }, search, result,
                       { 'type' => 'text', 'text' => '{"version":"4.0"}' }])

      expect(RubyLLM::Protocols::Anthropic.parse_answer_text(reply)).to eq('{"version":"4.0"}')
      expect(reply.parsed).to eq('version' => '4.0')
    end

    it 'reads a turn without server tools whole' do
      reply = message([{ 'type' => 'text', 'text' => '{"version":' }, { 'type' => 'text', 'text' => '"4.0"}' }])

      expect(RubyLLM::Protocols::Anthropic.parse_answer_text(reply)).to be_nil
      expect(reply.parsed).to eq('version' => '4.0')
    end

    it 'has no answer for a turn whose server tools left no text' do
      expect(RubyLLM::Protocols::Anthropic.parse_answer_text(message([search, result]))).to be_nil
    end

    it 'leaves the content of another protocol alone' do
      reply = RubyLLM::Message.new(role: :assistant, content: '{}', raw_content: [{ 'text' => '{}' }])

      expect(RubyLLM::Protocols::Anthropic.parse_answer_text(reply)).to be_nil
    end
  end

  describe '.parse_citation' do
    it 'accepts URL schemes regardless of case' do
      citation = described_class.parse_citation({ 'url' => 'HTTPS://example.com/source' })

      expect(citation.url).to eq('HTTPS://example.com/source')
    end

    it 'turns the exclusive end page into the last cited page' do
      citation = described_class.parse_citation({ 'start_page_number' => 2, 'end_page_number' => 4 })

      expect([citation.start_page, citation.end_page]).to eq([2, 3])
    end

    it 'keeps the source of a search result that is not a web URL as its source_id' do
      citation = described_class.parse_citation(
        { 'type' => 'search_result_location', 'source' => 'gid://app/Document/42', 'title' => 'Q4 Report',
          'cited_text' => 'Revenue grew 12%.', 'search_result_index' => 0 }
      )

      expect(citation).to have_attributes(url: nil, source_id: 'gid://app/Document/42', source_index: 0)
    end

    it 'reports a web URL search result source as both url and source_id' do
      citation = described_class.parse_citation(
        { 'type' => 'search_result_location', 'source' => 'https://example.com/q4', 'title' => 'Q4 Report' }
      )

      expect(citation).to have_attributes(url: 'https://example.com/q4', source_id: 'https://example.com/q4')
    end
  end

  describe '.build_system_content' do
    let(:logger) { instance_double(Logger, info: nil, debug: nil, error: nil, warn: nil) }

    before { allow(RubyLLM).to receive(:logger).and_return(logger) }

    it 'returns an empty array when no :system messages are present' do
      expect(described_class.build_system_content([])).to eq([])
    end

    it 'returns a single text block for one :system message' do
      msg = RubyLLM::Message.new(role: :system, content: 'Solo system prompt.')

      blocks = described_class.build_system_content([msg])

      expect(blocks).to eq([{ type: 'text', text: 'Solo system prompt.' }])
    end

    it 'returns both text blocks when multiple :system messages are passed' do
      first = RubyLLM::Message.new(role: :system, content: 'Static prompt.')
      second = RubyLLM::Message.new(role: :system, content: 'Per-session context.')

      blocks = described_class.build_system_content([first, second])

      expect(blocks).to eq(
        [
          { type: 'text', text: 'Static prompt.' },
          { type: 'text', text: 'Per-session context.' }
        ]
      )
    end

    it 'does not log a warning when multiple :system messages are passed' do
      first = RubyLLM::Message.new(role: :system, content: 'A')
      second = RubyLLM::Message.new(role: :system, content: 'B')

      described_class.build_system_content([first, second])

      expect(logger).not_to have_received(:warn)
    end

    it 'adds cache_control to a system message marked as a cache boundary' do
      msg = RubyLLM::Message.new(role: :system, content: 'Stable instructions').cache_until_here

      blocks = described_class.build_system_content([msg])

      expect(blocks).to eq(
        [
          {
            type: 'text',
            text: 'Stable instructions',
            cache_control: { type: 'ephemeral' }
          }
        ]
      )
    end

    it 'uses configured cache_control for a system cache boundary' do
      msg = RubyLLM::Message.new(role: :system, content: 'Stable instructions').cache_until_here

      blocks = described_class.build_system_content([msg], caching: { ttl: '1h' })

      expect(blocks.dig(0, :cache_control)).to eq(type: 'ephemeral', ttl: '1h')
    end
  end

  describe '.render_messages' do
    it 'drops a turn that rendered no content blocks' do
      messages = [
        RubyLLM::Message.new(role: :user, content: 'Hello'),
        RubyLLM::Message.new(role: :assistant, content: ''),
        RubyLLM::Message.new(role: :user, content: 'Still there?')
      ]

      expect(described_class.render_messages(messages)).to eq(
        [
          { role: 'user', content: [{ type: 'text', text: 'Hello' }] },
          { role: 'user', content: [{ type: 'text', text: 'Still there?' }] }
        ]
      )
    end

    it 'adds cache_control to a tool result marked as a cache boundary' do
      message = RubyLLM::Message.new(role: :tool, content: 'result', tool_call_id: 'tool_1').cache_until_here

      rendered = described_class.render_messages([message], caching: { ttl: '1h' })

      expect(rendered.first[:content].last[:cache_control]).to eq(type: 'ephemeral', ttl: '1h')
    end

    it 'makes the documents a tool returns citable only when citations are on' do
      files = %w[sample.pdf ruby.txt].map { |name| File.expand_path("../../../fixtures/#{name}", __dir__) }
      message = RubyLLM::Message.new(role: :tool, content: 'Found it', tool_call_id: 'tool_1', attachments: files)
      attachment_blocks = lambda do |**options|
        tool_result = described_class.render_messages([message], **options).first[:content].first
        tool_result[:content].drop(1).map { |block| block.slice(:type, :title, :citations) }
      end

      expect(attachment_blocks.call(citations: true)).to eq(
        [{ type: 'document', title: 'sample.pdf', citations: { enabled: true } },
         { type: 'document', title: 'ruby.txt', citations: { enabled: true } }]
      )
      expect(attachment_blocks.call).to eq([{ type: 'document' }, { type: 'text' }])
    end
  end

  describe '.apply_files_beta' do
    it 'adds the Files API beta when a message references an uploaded file' do
      file = RubyLLM::UploadedFile.new(id: 'file_123', filename: 'proposal.pdf', mime_type: 'application/pdf')
      message = RubyLLM::Message.new(role: :user, content: 'Summarize this', attachments: [file])
      payload = { messages: described_class.render_messages([message]) }

      expect(described_class.apply_files_beta({}, payload)).to eq('anthropic-beta' => 'files-api-2025-04-14')
    end

    it 'leaves the headers alone without a file reference' do
      payload = { messages: [{ role: 'user', content: [{ type: 'text', text: 'Hello' }] }] }

      expect(described_class.apply_files_beta({}, payload)).to eq({})
    end

    it 'adds the Files API beta when the instructions reference an uploaded file' do
      file = RubyLLM::UploadedFile.new(id: 'file_123', filename: 'policy.pdf', mime_type: 'application/pdf')
      instructions = RubyLLM::Message.new(role: :system, content: 'Follow this policy', attachments: [file])
      payload = { messages: [{ role: 'user', content: [{ type: 'text', text: 'Hello' }] }],
                  system: described_class.build_system_content([instructions]) }

      expect(described_class.apply_files_beta({ 'anthropic-beta' => 'other-beta' }, payload))
        .to eq('anthropic-beta' => 'other-beta,files-api-2025-04-14')
    end
  end

  describe '.render_message' do
    it 'formats attachments before tool calls' do
      text_path = File.expand_path('../../../fixtures/ruby.txt', __dir__)
      tool_calls = {
        'tool_123' => RubyLLM::ToolCall.new(
          id: 'tool_123',
          name: 'test_tool',
          arguments: { 'arg1' => 'value1' }
        )
      }
      message = RubyLLM::Message.new(
        role: :assistant,
        content: 'Read this before calling the tool',
        attachments: [text_path],
        tool_calls: tool_calls
      )

      formatted = described_class.render_message(message)

      expect(formatted[:content].first).to eq({ type: 'text', text: 'Read this before calling the tool' })
      expect(formatted[:content].second).to include(type: 'text')
      expect(formatted[:content].second[:text]).to include("<file name='ruby.txt' mime_type='text/plain'>")
      expect(formatted[:content].third).to include(type: 'tool_use', id: 'tool_123')
    end

    it 'leaves out blank text the model wrote beside a tool call or its reasoning' do
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'weather')
      thinking = { 'type' => 'thinking', 'thinking' => 'hm', 'signature' => 'sig' }
      turns = [RubyLLM::Message.new(role: :assistant, content: "\n\n", tool_calls: { call.id => call }),
               RubyLLM::Message.new(role: :assistant, content: "\n", raw_reasoning: { 'anthropic' => [thinking] })]
      rendered = turns.map { |turn| described_class.render_message(turn) }

      expect(rendered.first[:content].map { |block| block[:type] }).to eq(['tool_use'])
      expect(rendered.last[:content]).to eq([thinking])
    end

    it 'does not send finish_reason back to the provider' do
      message = RubyLLM::Message.new(role: :assistant, content: 'Done', finish_reason: 'MAX_TOKENS')

      formatted = described_class.render_message(message)

      expect(formatted).not_to have_key(:finish_reason)
      expect(formatted[:content].first).to eq({ type: 'text', text: 'Done' })
    end

    it 'adds cache_control to a user message marked as a cache boundary' do
      message = RubyLLM::Message.new(role: :user, content: 'Long context').cache_until_here

      formatted = described_class.render_message(message)

      expect(formatted[:content].last).to include(cache_control: { type: 'ephemeral' })
    end

    it 'adds cache_control to replayed provider blocks marked as a cache boundary' do
      raw_content = [{ 'type' => 'server_tool_use', 'id' => 'srv_1', 'name' => 'web_search' },
                     { 'type' => 'text', 'text' => 'Found it' }]
      message = RubyLLM::Message.new(role: :assistant, content: 'Found it', raw_content:).cache_until_here

      formatted = described_class.render_message(message)

      expect(formatted[:content].first).not_to have_key(:cache_control)
      expect(formatted[:content].last).to eq('type' => 'text', 'text' => 'Found it',
                                             cache_control: { type: 'ephemeral' })
      expect(raw_content.last).not_to have_key(:cache_control)
    end

    it 'leaves cache boundaries unmarked when caching is turned off' do
      message = RubyLLM::Message.new(role: :user, content: 'Long context').cache_until_here

      formatted = described_class.render_message(message, caching: false)

      expect(formatted[:content].last).not_to have_key(:cache_control)
    end

    it 'makes a document in a tool result citable when citations are on' do
      pdf_path = File.expand_path('../../../fixtures/sample.pdf', __dir__)
      message = RubyLLM::Message.new(role: :tool, content: 'Found it', tool_call_id: 'tool_1', attachments: [pdf_path])

      formatted = described_class.render_message(message, citations: true)

      expect(formatted[:content].first[:content].last[:citations]).to eq(enabled: true)
    end

    it 'adds cache_control to the last tool call of a turn marked as a cache boundary' do
      tool_calls = { 'tool_1' => RubyLLM::ToolCall.new(id: 'tool_1', name: 'lookup', arguments: {}) }
      message = claude_answer(RubyLLM::Thinking.new(text: 'Look it up', signature: 'sig'), tool_calls:)

      formatted = anthropic_protocol.send(:render_message, message.cache_until_here)

      expect(formatted[:content].map { |block| block[:type] }).to eq(%w[thinking text tool_use])
      expect(formatted[:content].first).not_to have_key(:cache_control)
      expect(formatted[:content].last).to include(id: 'tool_1', cache_control: { type: 'ephemeral' })
    end
  end

  describe '.render_payload' do
    let(:model) { instance_double(RubyLLM::Model, id: 'claude-sonnet-4-5', max_output_tokens: nil) }

    it 'groups consecutive tool results into a single user message' do
      tool_calls = {
        'tool_1' => RubyLLM::ToolCall.new(id: 'tool_1', name: 'inspect', arguments: {}),
        'tool_2' => RubyLLM::ToolCall.new(id: 'tool_2', name: 'date_calculator', arguments: {})
      }
      messages = [
        RubyLLM::Message.new(role: :user, content: 'Check the date'),
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: tool_calls),
        RubyLLM::Message.new(role: :tool, content: 'Context inspected', tool_call_id: 'tool_1'),
        RubyLLM::Message.new(role: :tool, content: '2026-07-21', tool_call_id: 'tool_2')
      ]

      payload = described_class.render_payload(
        messages,
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        schema: nil
      )

      expect(payload[:messages].length).to eq(3)
      expect(payload[:messages].last).to eq(
        role: 'user',
        content: [
          {
            type: 'tool_result',
            tool_use_id: 'tool_1',
            content: [{ type: 'text', text: 'Context inspected' }]
          },
          {
            type: 'tool_result',
            tool_use_id: 'tool_2',
            content: [{ type: 'text', text: '2026-07-21' }]
          }
        ]
      )
    end

    describe 'tool_choice' do
      let(:tool) do
        instance_double(RubyLLM::Tool, name: 'weather', namespace: nil, description: 'Weather', parameters_schema: nil,
                                       declared_parameters: {}, provider_options: {}, computer?: false)
      end

      def render(tool_prefs)
        described_class.render_payload([RubyLLM::Message.new(role: :user, content: 'Weather?')],
                                       tools: { weather: tool }, temperature: nil, model: model, tool_prefs:)
      end

      it 'is sent when only the choice is set' do
        expect(render(choice: :required, calls: nil)[:tool_choice]).to eq(type: :any)
      end

      it 'is sent when only the number of calls is set' do
        expect(render(choice: nil, calls: :one)[:tool_choice]).to eq(type: :auto, disable_parallel_tool_use: true)
      end

      it 'is left to the API default when neither is set' do
        expect(render(choice: nil, calls: nil)).not_to have_key(:tool_choice)
        expect(render(nil)).not_to have_key(:tool_choice)
      end
    end

    it 'adds top-level automatic cache_control when caching is enabled without explicit boundaries' do
      payload = described_class.render_payload(
        [RubyLLM::Message.new(role: :user, content: 'Hello there')],
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        schema: nil,
        caching: { ttl: '1h' }
      )

      expect(payload[:cache_control]).to eq(type: 'ephemeral', ttl: '1h')
    end

    it 'adds top-level cache_control alongside an explicit system boundary' do
      messages = [
        RubyLLM::Message.new(role: :system, content: 'Stable instructions').cache_until_here,
        RubyLLM::Message.new(role: :user, content: 'Latest question')
      ]

      payload = described_class.render_payload(
        messages,
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        schema: nil,
        caching: { ttl: '1h' }
      )

      expect(payload[:cache_control]).to eq(type: 'ephemeral', ttl: '1h')
      expect(payload.dig(:system, -1, :cache_control)).to eq(type: 'ephemeral', ttl: '1h')
    end

    it 'rejects caching options it cannot render' do
      expect do
        described_class.render_payload(
          [RubyLLM::Message.new(role: :user, content: 'Hello there')],
          tools: {},
          temperature: nil,
          model: model,
          stream: false,
          schema: nil,
          caching: { retention: '24h' }
        )
      end.to raise_error(ArgumentError, /Anthropic prompt caching accepts :ttl/)
    end

    it 'includes output_config when schema is provided' do
      schema = {
        name: 'response',
        schema: { type: 'object', properties: { name: { type: 'string' } } },
        strict: true
      }
      user_message = RubyLLM::Message.new(role: :user, content: 'Hello')

      payload = described_class.render_payload(
        [user_message],
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        schema: schema
      )

      expect(payload[:output_config]).to eq(
        format: { type: 'json_schema', schema: { type: 'object', properties: { name: { type: 'string' } } } }
      )
    end

    it 'strips strict key from schema' do
      schema = {
        name: 'response',
        schema: { type: 'object', strict: true, 'strict' => true, properties: { name: { type: 'string' } } },
        strict: true
      }
      user_message = RubyLLM::Message.new(role: :user, content: 'Hello')

      payload = described_class.render_payload(
        [user_message],
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        schema: schema
      )

      inner_schema = payload.dig(:output_config, :format, :schema)
      expect(inner_schema).not_to have_key(:strict)
      expect(inner_schema).not_to have_key('strict')
    end

    it 'uses canonical wrapped schema format' do
      schema = {
        name: 'PersonSchema',
        schema: {
          type: 'object',
          strict: true,
          properties: { name: { type: 'string' } }
        }
      }
      user_message = RubyLLM::Message.new(role: :user, content: 'Hello')

      payload = described_class.render_payload(
        [user_message],
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        schema: schema
      )

      expect(payload[:output_config]).to eq(
        format: { type: 'json_schema', schema: { type: 'object', properties: { name: { type: 'string' } } } }
      )
    end

    it 'does not include output_config when schema is nil' do
      user_message = RubyLLM::Message.new(role: :user, content: 'Hello')

      payload = described_class.render_payload(
        [user_message],
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        schema: nil
      )

      expect(payload).not_to have_key(:output_config)
    end

    it 'does not mutate the original schema' do
      schema = {
        name: 'response',
        schema: { type: 'object', strict: true, properties: { name: { type: 'string' } } },
        strict: true
      }
      user_message = RubyLLM::Message.new(role: :user, content: 'Hello')

      described_class.render_payload(
        [user_message],
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        schema: schema
      )

      expect(schema[:schema]).to have_key(:strict)
    end
  end

  describe '.render_payload with thinking' do
    let(:user_message) { RubyLLM::Message.new(role: :user, content: 'Hello') }

    def render_off_payload(model_id, provider_class: RubyLLM::Providers::Anthropic,
                           thinking: RubyLLM::Thinking::Config.new(enabled: false))
      model = RubyLLM::Model.new(
        id: model_id,
        provider: 'anthropic',
        metadata: { reasoning_options: [effort_option(:low, :medium, :high, :xhigh, :max)] }
      )
      protocol = RubyLLM::Protocols::Anthropic.allocate
      protocol.instance_variable_set(:@provider, provider_class.allocate)

      protocol.send(
        :render_payload,
        [user_message],
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        thinking: thinking
      )
    end

    def render_payload(model_id:, thinking:, schema: nil, reasoning_options: [])
      model = RubyLLM::Model.new(
        id: model_id,
        provider: 'anthropic',
        metadata: { reasoning_options: reasoning_options }
      )

      described_class.render_payload(
        [user_message],
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        schema: schema,
        thinking: thinking
      )
    end

    def effort_option(*values)
      { type: 'effort', values: values.map(&:to_s) }
    end

    def budget_option
      { type: 'budget_tokens', min: 1024 }
    end

    it 'sends a budget as enabled thinking' do
      payload = render_payload(
        model_id: 'claude-sonnet-4-5',
        thinking: RubyLLM::Thinking::Config.new(budget: 2048),
        reasoning_options: [budget_option]
      )

      expect(payload[:thinking]).to eq(type: 'enabled', budget_tokens: 2048)
      expect(payload).not_to have_key(:output_config)
    end

    it 'turns on adaptive thinking beside effort on generations without a budget' do
      payload = render_payload(
        model_id: 'claude-opus-4-7',
        thinking: RubyLLM::Thinking::Config.new(effort: :xhigh),
        reasoning_options: [effort_option(:low, :medium, :high, :xhigh, :max)]
      )

      expect(payload[:thinking]).to eq(type: 'adaptive')
      expect(payload[:output_config]).to eq(effort: 'xhigh')
    end

    it 'sizes a budget from the effort on generations that take one' do
      payload = render_payload(
        model_id: 'claude-opus-4-5',
        thinking: RubyLLM::Thinking::Config.new(effort: :medium),
        reasoning_options: [effort_option(:low, :medium, :high), budget_option]
      )

      expect(payload[:thinking]).to eq(type: 'enabled', budget_tokens: 4095)
      expect(payload[:output_config]).to eq(effort: 'medium')
    end

    it 'keeps the effort budget under max_tokens and above the minimum' do
      low = render_payload(
        model_id: 'claude-sonnet-4-5',
        thinking: RubyLLM::Thinking::Config.new(effort: :low),
        reasoning_options: [budget_option]
      )

      expect(low[:thinking]).to eq(type: 'enabled', budget_tokens: 1024)
      expect(low[:output_config]).to eq(effort: 'low')
    end

    it 'raises the effort budget to the minimum the model takes' do
      payload = render_payload(
        model_id: 'claude-sonnet-4-5',
        thinking: RubyLLM::Thinking::Config.new(effort: :low),
        reasoning_options: [{ type: 'budget_tokens', min: 2048 }]
      )

      expect(payload[:thinking]).to eq(type: 'enabled', budget_tokens: 2048)
    end

    it 'sizes an effort the budget table does not list as high' do
      model = RubyLLM::Model.new(id: 'claude-opus-4-5', provider: 'anthropic',
                                 metadata: { reasoning_options: [budget_option] })

      payload = described_class.render_payload([user_message], tools: {}, temperature: nil, model:,
                                                               max_output_tokens: 100_000,
                                                               thinking: RubyLLM::Thinking::Config.new(effort: :max))

      expect(payload[:thinking]).to eq(type: 'enabled', budget_tokens: 63_999)
    end

    it 'keeps the effort budget under the max_output_tokens of the request' do
      model = RubyLLM::Model.new(
        id: 'claude-opus-4-5',
        provider: 'anthropic',
        metadata: { reasoning_options: [effort_option(:low, :medium, :high), budget_option] }
      )

      payload = described_class.render_payload(
        [user_message],
        tools: {},
        temperature: nil,
        model: model,
        stream: false,
        max_output_tokens: 4000,
        thinking: RubyLLM::Thinking::Config.new(effort: :medium)
      )

      expect(payload[:max_tokens]).to eq(4000)
      expect(payload[:thinking]).to eq(type: 'enabled', budget_tokens: 3999)
    end

    it 'turns a bare switch into the smallest budget on generations that only take one' do
      payload = render_payload(model_id: 'claude-haiku-4-5', thinking: RubyLLM::Thinking::Config.new(enabled: true),
                               reasoning_options: [{ type: 'budget_tokens', min: 1024 }])

      expect(payload[:thinking]).to eq(type: 'enabled', budget_tokens: 1024)
    end

    it 'resolves a bare with_thinking to a request Claude honors' do
      model = RubyLLM::Model.new(
        id: 'claude-opus-4-8',
        provider: 'anthropic',
        metadata: { reasoning_options: [effort_option(:low, :medium, :high, :xhigh, :max)] }
      )
      thinking = RubyLLM::Thinking::Config.default.resolve(model)

      payload = render_payload(model_id: 'claude-opus-4-8', thinking: thinking,
                               reasoning_options: [effort_option(:low, :medium, :high, :xhigh, :max)])

      expect(payload[:thinking]).to eq(type: 'adaptive')
      expect(payload[:output_config]).to eq(effort: 'medium')
    end

    it 'sends a budget the registry does not advertise' do
      payload = render_payload(
        model_id: 'claude-opus-4-7',
        thinking: RubyLLM::Thinking::Config.new(budget: 2048),
        reasoning_options: [effort_option(:low, :medium, :high, :xhigh, :max)]
      )

      expect(payload[:thinking]).to eq(type: 'enabled', budget_tokens: 2048)
    end

    it 'sends effort and budget side by side' do
      payload = render_payload(
        model_id: 'claude-opus-4-5',
        thinking: RubyLLM::Thinking::Config.new(effort: :high, budget: 4096),
        reasoning_options: [effort_option(:low, :medium, :high), budget_option]
      )

      expect(payload[:thinking]).to eq(type: 'enabled', budget_tokens: 4096)
      expect(payload[:output_config]).to eq(effort: 'high')
    end

    it 'asks for adaptive thinking when a display is set without a budget' do
      payload = render_payload(
        model_id: 'claude-opus-4-7',
        thinking: RubyLLM::Thinking::Config.new(effort: :high, display: :summarized),
        reasoning_options: [effort_option(:low, :medium, :high, :xhigh, :max)]
      )

      expect(payload[:thinking]).to eq(type: 'adaptive', display: 'summarized')
      expect(payload[:output_config]).to eq(effort: 'high')
    end

    it 'carries a display on enabled thinking when a budget is set' do
      payload = render_payload(
        model_id: 'claude-sonnet-4-6',
        thinking: RubyLLM::Thinking::Config.new(budget: 4096, display: :summarized),
        reasoning_options: [effort_option(:low, :medium, :high, :max), budget_option]
      )

      expect(payload[:thinking]).to eq(type: 'enabled', budget_tokens: 4096, display: 'summarized')
    end

    it 'merges thinking effort with schema output_config' do
      schema = {
        name: 'response',
        schema: { type: 'object', properties: { name: { type: 'string' } } }
      }

      payload = render_payload(
        model_id: 'claude-opus-4-7',
        thinking: RubyLLM::Thinking::Config.new(effort: :high),
        schema: schema,
        reasoning_options: [effort_option(:low, :medium, :high, :xhigh, :max)]
      )

      expect(payload[:output_config]).to eq(
        effort: 'high',
        format: { type: 'json_schema', schema: { type: 'object', properties: { name: { type: 'string' } } } }
      )
    end

    it 'omits thinking when effort is none' do
      payload = render_payload(
        model_id: 'claude-opus-4-7',
        thinking: RubyLLM::Thinking::Config.new(effort: :none),
        reasoning_options: [effort_option(:low, :medium, :high, :xhigh, :max)]
      )

      expect(payload).not_to have_key(:thinking)
      expect(payload).not_to have_key(:output_config)
    end

    it 'sends disabled thinking when the model accepts it' do
      payload = render_payload(
        model_id: 'claude-sonnet-5',
        thinking: RubyLLM::Thinking::Config.new(enabled: false),
        reasoning_options: [{ type: 'toggle' }, effort_option(:low, :medium, :high, :xhigh, :max)]
      )

      expect(payload[:thinking]).to eq(type: 'disabled')
    end

    it 'sends between_tools when turning thinking off on Sonnet 5.5' do
      payload = render_off_payload('claude-sonnet-5-5')

      expect(payload[:thinking]).to eq(type: 'between_tools')
      expect(payload).not_to have_key(:output_config)
    end

    it 'sends between_tools for regional Bedrock Sonnet 5.5 ids' do
      %w[us.anthropic.claude-sonnet-5-5 global.anthropic.claude-sonnet-5-5
         eu.anthropic.claude-sonnet-5-5].each do |model_id|
        payload = render_off_payload(model_id, provider_class: RubyLLM::Providers::Bedrock)

        expect(payload[:thinking]).to eq(type: 'between_tools')
      end
    end

    it 'sends between_tools for the Bedrock Mantle Sonnet 5.5 id' do
      payload = render_off_payload(
        'anthropic.claude-sonnet-5-5',
        provider_class: RubyLLM::Providers::Bedrock
      )

      expect(payload[:thinking]).to eq(type: 'between_tools')
    end

    it 'does not treat accidental claude-sonnet-5-5 suffixes as Sonnet 5.5' do
      payload = render_off_payload('evilclaude-sonnet-5-5')

      expect(payload[:thinking]).to eq(type: 'disabled')
    end

    it 'resolves with_thinking(false) to between_tools on Sonnet 5.5' do
      model = RubyLLM::Model.new(
        id: 'claude-sonnet-5-5',
        provider: 'anthropic',
        metadata: { reasoning_options: [effort_option(:low, :medium, :high, :xhigh, :max)] }
      )
      thinking = RubyLLM::Thinking::Config.disabled.resolve(model)

      payload = render_off_payload('claude-sonnet-5-5', thinking: thinking)

      expect(thinking.enabled).to be(false)
      expect(payload[:thinking]).to eq(type: 'between_tools')
    end
  end

  describe '#parse_completion_response' do
    def parse(body)
      response = instance_double(Faraday::Response, body: { 'model' => 'claude-sonnet-4-5', 'usage' => {} }.merge(body))
      RubyLLM::Protocols::Anthropic.allocate.send(:parse_completion_response, response)
    end

    it 'reads the answer from text blocks only' do
      message = parse('content' => [{ 'type' => 'thinking', 'thinking' => 'Hmm', 'text' => 'Hmm' },
                                    { 'type' => 'text', 'text' => 'Hello' }])

      expect(message.content).to eq('Hello')
      expect(message.thinking.text).to eq('Hmm')
    end

    it 'identifies a server tool result by the call it answers' do
      message = parse('content' => [
                        { 'type' => 'server_tool_use', 'id' => 'srv_1', 'name' => 'web_search', 'input' => {} },
                        { 'type' => 'web_search_tool_result', 'tool_use_id' => 'srv_1', 'content' => [] }
                      ])

      expect(message.server_tool_calls.map(&:id)).to eq(%w[srv_1 srv_1])
    end

    it 'reads thinking tokens from each place a response reports them' do
      [
        { 'output_tokens_details' => { 'reasoning_tokens' => 7 } },
        { 'thinking_tokens' => 7 },
        { 'reasoning_tokens' => 7 }
      ].each do |usage|
        expect(parse('content' => [], 'usage' => usage).tokens.thinking).to eq(7)
      end
    end

    it 'captures cache usage metrics on the message' do
      response_body = {
        'model' => 'claude-sonnet-4-5-20250929',
        'content' => [{ 'type' => 'text', 'text' => 'Hi!' }],
        'usage' => {
          'input_tokens' => 42,
          'output_tokens' => 5,
          'cache_read_input_tokens' => 21,
          'cache_creation_input_tokens' => 7
        }
      }

      response = instance_double(Faraday::Response, body: response_body)

      message = RubyLLM::Protocols::Anthropic.allocate.send(:parse_completion_response, response)

      expect(message.tokens.input).to eq(42)
      expect(message.tokens.output).to eq(5)
      expect(message.tokens.cache_read).to eq(21)
      expect(message.tokens.cache_write).to eq(7)
    end

    it 'splits cache writes by lifetime so one-hour writes are priced as such' do
      response_body = {
        'model' => 'claude-sonnet-4-6',
        'content' => [{ 'type' => 'text', 'text' => 'Hi!' }],
        'usage' => {
          'input_tokens' => 3,
          'output_tokens' => 5,
          'cache_creation_input_tokens' => 100_000,
          'cache_creation' => { 'ephemeral_5m_input_tokens' => 0, 'ephemeral_1h_input_tokens' => 100_000 }
        }
      }
      response = instance_double(Faraday::Response, body: response_body)

      message = RubyLLM::Protocols::Anthropic.allocate.send(:parse_completion_response, response)

      expect(message.tokens.cache_write).to eq(100_000)
      expect(message.tokens.cache_write_by_ttl).to eq('1h' => 100_000)
      expect(message.cost.cache_write).to be_within(0.0000001).of(0.6)
    end
  end

  def claude_answer(thinking, producer: 'anthropic', **attributes)
    usage = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: producer, model: 'claude-haiku-4-5',
                                                  status: :succeeded)
    RubyLLM::Message.new(role: :assistant, content: 'hi', thinking:, usage_entries: producer ? [usage] : nil,
                         **attributes)
  end

  def anthropic_protocol
    RubyLLM::Protocols::Anthropic.allocate.tap do |protocol|
      protocol.instance_variable_set(:@provider, RubyLLM::Providers::Anthropic.allocate)
    end
  end

  describe '.build_thinking_block' do
    let(:protocol) { anthropic_protocol }

    it 'is nil without thinking' do
      expect(protocol.send(:build_thinking_block, claude_answer(nil))).to be_nil
    end

    it 'sends thinking text with its signature' do
      thinking = RubyLLM::Thinking.new(text: 'why', signature: 'sig')

      expect(protocol.send(:build_thinking_block, claude_answer(thinking))).to eq(
        type: 'thinking', thinking: 'why', signature: 'sig'
      )
    end

    it 'sends a signature-only block as redacted thinking' do
      expect(protocol.send(:build_thinking_block, claude_answer(RubyLLM::Thinking.new(signature: 'sig')))).to eq(
        type: 'redacted_thinking', data: 'sig'
      )
    end

    it 'sends no block without a signature Claude issued' do
      unsigned = claude_answer(RubyLLM::Thinking.new(text: 'why'))
      unknown = claude_answer(RubyLLM::Thinking.new(text: 'why', signature: 'gemini-signature'), producer: nil)

      expect(protocol.send(:build_thinking_block, unsigned)).to be_nil
      expect(protocol.send(:build_thinking_block, unknown)).to be_nil
    end
  end

  describe '.prepend_thinking_blocks' do
    let(:protocol) { anthropic_protocol }

    it 'puts the stored thinking block first' do
      blocks = [{ type: 'text', text: 'hi' }]
      message = claude_answer(RubyLLM::Thinking.new(text: 'why', signature: 'sig'))

      result = protocol.send(:prepend_thinking_blocks, blocks, message)

      expect(result.first[:type]).to eq('thinking')
    end

    it 'leaves the blocks alone when the message has no thinking' do
      blocks = [{ type: 'text', text: 'hi' }]
      message = RubyLLM::Message.new(role: :assistant, content: 'hi')

      expect(protocol.send(:prepend_thinking_blocks, blocks, message)).to eq(blocks)
    end
  end

  describe 'thinking replay' do
    let(:protocol) { anthropic_protocol }

    it 'replays a stored thinking block even when the request asks for no thinking' do
      message = claude_answer(
        RubyLLM::Thinking.new(text: 'why', signature: 'sig'),
        tool_calls: { 'toolu_1' => RubyLLM::ToolCall.new(id: 'toolu_1', name: 'weather', arguments: {}) }
      )

      formatted = protocol.send(:render_message, message, thinking: nil)

      expect(formatted[:content].map { |block| block[:type] }).to eq(%w[thinking text tool_use])
    end

    it 'keeps a display-omitted thinking block as thinking, not redacted data' do
      blocks = [{ 'type' => 'thinking', 'thinking' => '', 'signature' => 'sig' }, { 'type' => 'text', 'text' => 'hi' }]
      thinking = RubyLLM::Thinking.build(
        text: protocol.send(:parse_thinking_content, blocks),
        signature: protocol.send(:parse_thinking_signature, blocks)
      )

      expect(protocol.send(:build_thinking_block, claude_answer(thinking))).to eq(
        type: 'thinking', thinking: '', signature: 'sig'
      )
    end
  end

  describe '.portable_raw_content' do
    def portable(raw_content)
      described_class.portable_raw_content(RubyLLM::Message.new(role: :assistant, content: 'hi', raw_content:))
    end

    let(:search) { { 'type' => 'server_tool_use', 'id' => 'srv_1', 'name' => 'tool_search_tool_bm25' } }
    let(:text) { { 'type' => 'text', 'text' => 'hi' } }

    it 'keeps a tool search turn without its thinking for another model' do
      expect(portable([{ 'type' => 'thinking', 'thinking' => 'Hmm' }, search, text])).to eq([search, text])
    end

    it 'keeps nothing from a turn without a tool search' do
      expect(portable([text])).to be_nil
      expect(portable(nil)).to be_nil
    end

    it 'keeps nothing from a tool search turn that used another server tool' do
      expect(portable([search, { 'type' => 'web_search_tool_result', 'tool_use_id' => 'srv_2' }])).to be_nil
    end
  end

  describe '.inject_cache_control' do
    let(:protocol) { RubyLLM::Protocols::Anthropic.allocate }

    it 'leaves a block that already carries cache_control alone' do
      blocks = [{ type: 'text', text: 'hi', cache_control: { type: 'ephemeral', ttl: '1h' } }]
      replayed = [{ 'type' => 'text', 'text' => 'hi', 'cache_control' => { 'type' => 'ephemeral' } }]

      expect(protocol.send(:inject_cache_control, blocks.dup)).to eq(blocks)
      expect(protocol.send(:inject_cache_control, replayed.dup)).to eq(replayed)
    end

    it 'leaves a trailing block it cannot annotate alone' do
      expect(protocol.send(:inject_cache_control, ['plain'])).to eq(['plain'])
    end

    it 'annotates the trailing block' do
      blocks = [{ type: 'text', text: 'hi' }]

      expect(protocol.send(:inject_cache_control, blocks).last[:cache_control]).to eq(type: 'ephemeral')
    end
  end

  describe '.parse_thinking_signature' do
    let(:protocol) { RubyLLM::Protocols::Anthropic.allocate }

    it 'reads the data field off a redacted thinking block' do
      blocks = [{ 'type' => 'redacted_thinking', 'data' => 'blob' }]

      expect(protocol.send(:parse_thinking_signature, blocks)).to eq('blob')
    end

    it 'is nil when no block carries thinking' do
      expect(protocol.send(:parse_thinking_signature, [{ 'type' => 'text' }])).to be_nil
      expect(protocol.send(:parse_thinking_content, [{ 'type' => 'text' }])).to be_nil
    end

    it 'falls back to the text field of a thinking block' do
      blocks = [{ 'type' => 'thinking', 'text' => 'why' }]

      expect(protocol.send(:parse_thinking_content, blocks)).to eq('why')
    end
  end

  describe '.build_thinking_payload' do
    let(:protocol) { RubyLLM::Protocols::Anthropic.allocate }
    let(:model) { RubyLLM::Model.new(id: 'claude-3-haiku', provider: 'anthropic') }

    def build(thinking)
      protocol.send(:build_thinking_payload, thinking, model, 4096)
    end

    it 'is nil when thinking is off or explicitly none' do
      expect(build(nil)).to be_nil
      expect(build(RubyLLM::Thinking::Config.new(effort: :none))).to be_nil
    end

    it 'asks for no thinking mode without an effort, budget, or display' do
      adaptive = RubyLLM::Model.new(id: 'claude-opus-4-7', provider: 'anthropic',
                                    metadata: { reasoning_options: [{ type: 'effort', values: %w[low high] }] })

      expect(protocol.send(:build_thinking_payload, RubyLLM::Thinking::Config.default, adaptive, 4096)).to eq({})
    end

    it 'sends effort alone when the registry lists no thinking controls' do
      expect(build(RubyLLM::Thinking::Config.new(effort: :high))).to eq(
        output_config: { effort: 'high' }
      )
    end

    it 'keeps a budget out of output_config' do
      expect(build(RubyLLM::Thinking::Config.new(budget: 1024))).to eq(
        thinking: { type: 'enabled', budget_tokens: 1024 }
      )
    end

    it 'asks for adaptive thinking to carry a display without a budget' do
      expect(build(RubyLLM::Thinking::Config.new(display: :summarized))).to eq(
        thinking: { type: 'adaptive', display: 'summarized' }
      )
    end

    it 'sends disabled for models that still accept it' do
      expect(build(RubyLLM::Thinking::Config.new(enabled: false))).to eq(
        thinking: { type: 'disabled' }
      )
    end

    it 'sends between_tools for Claude Sonnet 5.5' do
      sonnet = RubyLLM::Model.new(id: 'claude-sonnet-5-5', provider: 'anthropic')
      protocol.instance_variable_set(:@provider, RubyLLM::Providers::Anthropic.allocate)

      expect(protocol.send(:build_thinking_payload, RubyLLM::Thinking::Config.new(enabled: false), sonnet, 4096)).to eq(
        thinking: { type: 'between_tools' }
      )
    end
  end

  describe '.warn_unsupported_citations' do
    it 'warns when citations are asked of a model without them' do
      allow(RubyLLM.logger).to receive(:warn)
      protocol = RubyLLM::Protocols::Anthropic.allocate
      model = instance_double(
        RubyLLM::Model, id: 'claude-3-haiku', supports?: false, reasoning_option: nil, max_output_tokens: 4096
      )

      protocol.send(
        :render_payload, [RubyLLM::Message.new(role: :user, content: 'Hi')],
        tools: {}, temperature: nil, model: model, citations: true
      )

      expect(RubyLLM.logger).to have_received(:warn).with(/does not support citations/)
    end
  end

  describe '.render_count_tokens_payload' do
    it 'keeps the messages request shape without max_tokens or stream' do
      model = RubyLLM::Model.new(id: 'claude-haiku-4-5', provider: 'anthropic')
      messages = [
        RubyLLM::Message.new(role: :system, content: 'Be terse.'),
        RubyLLM::Message.new(role: :user, content: 'Hello')
      ]

      payload = described_class.render_count_tokens_payload(messages, tools: {}, model: model)

      expect(payload[:model]).to eq('claude-haiku-4-5')
      expect(payload[:messages]).to eq([{ role: 'user', content: [{ type: 'text', text: 'Hello' }] }])
      expect(payload[:system]).to eq([{ type: 'text', text: 'Be terse.' }])
      expect(payload).not_to have_key(:max_tokens)
      expect(payload).not_to have_key(:stream)
    end
  end

  describe '.parse_count_tokens_response' do
    it 'reads input_tokens' do
      response = instance_double(Faraday::Response, body: { 'input_tokens' => 42 })

      expect(described_class.parse_count_tokens_response(response)).to eq(42)
    end
  end

  describe 'provider-managed file support' do
    let(:protocol) { RubyLLM::Protocols::Anthropic.allocate }

    it 'accepts images, PDFs and text files' do
      expect(
        protocol.send(:provider_file_attachable?,
                      RubyLLM::Attachment.new(StringIO.new('x'), filename: 'a.pdf'))
      ).to be(true)
      expect(
        protocol.send(:provider_file_attachable?,
                      RubyLLM::Attachment.new(StringIO.new('x'), filename: 'a.docx'))
      ).to be(false)
    end
  end

  describe '.provider_file_source?' do
    it 'finds a file inside a tool result' do
      document = { type: 'document', source: { type: 'file', file_id: 'f' } }
      block = { type: 'tool_result', tool_use_id: 't', content: [document] }
      payload = { messages: [{ role: 'user', content: [block] }] }

      expect(described_class.apply_files_beta({}, payload)).to eq('anthropic-beta' => 'files-api-2025-04-14')
    end

    it 'ignores a tool result with plain text' do
      payload = { messages: [{ role: 'user', content: [{ type: 'tool_result', tool_use_id: 't', content: 'ok' }] }] }

      expect(described_class.apply_files_beta({}, payload)).to eq({})
    end
  end
end
