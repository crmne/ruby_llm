# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Message do
  let(:model) do
    RubyLLM::Model.new(
      id: 'priced-model',
      name: 'Priced Model',
      provider: 'openai',
      pricing: {
        text_tokens: {
          standard: {
            input_per_million: 1.0,
            output_per_million: 2.0
          }
        }
      }
    )
  end

  describe '#tool_calls' do
    let(:call) { RubyLLM::ToolCall.new(id: 'call_1', name: 'weather') }

    it 'keys an Array of tool calls by ID' do
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'weather', arguments: {})
      other = RubyLLM::ToolCall.new(id: 'call_0', name: 'time', arguments: {})
      message = described_class.new(role: :assistant, content: nil, tool_calls: [call, other])

      expect(message.tool_calls).to eq('call_1' => call, 'call_0' => other)
      expect(message.tool_calls.map(&:name)).to eq(%w[weather time])
    end

    it 'keeps an Array of calls that have no RubyLLM ID yet' do
      call = RubyLLM::ToolCall.new(provider_call_id: 'provider_1', name: 'weather', arguments: {})
      other = RubyLLM::ToolCall.new(provider_call_id: 'provider_2', name: 'time', arguments: {})
      message = described_class.new(role: :assistant, content: nil, tool_calls: [call, other])

      expect(message.tool_calls.to_a).to eq([call, other])
    end

    it 'keeps the Array that selecting from tool calls returns' do
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'weather', arguments: {})
      other = RubyLLM::ToolCall.new(id: 'call_0', name: 'time', arguments: {})
      message = described_class.new(role: :assistant, content: nil, tool_calls: { 'call_1' => call, 'call_0' => other })
      kept = message.tool_calls.select { |tool_call| tool_call.name == 'time' }

      expect(described_class.new(role: :assistant, content: nil, tool_calls: kept).tool_calls).to eq('call_0' => other)
    end

    it 'is an empty collection on a message without calls' do
      message = described_class.new(role: :assistant, content: 'Hello')

      expect(message.tool_calls).to be_a(RubyLLM::ToolCall::Collection).and be_empty
      expect(message).not_to be_tool_call
      expect(message.to_h).not_to have_key(:tool_calls)
    end

    it 'keeps the order the calls came in and reads them by ID' do
      other = RubyLLM::ToolCall.new(id: 'call_0', name: 'time')
      message = described_class.new(role: :assistant, content: nil, tool_calls: { 'call_1' => call, 'call_0' => other })

      expect(message.tool_calls.map(&:name)).to eq(%w[weather time])
      expect(message.tool_calls['call_0']).to be(other)
      expect(message.tool_calls).to eq('call_1' => call, 'call_0' => other)
    end

    it 'survives a round trip through to_h' do
      message = described_class.new(role: :assistant, content: '', tool_calls: { 'call_1' => call })
      rebuilt = described_class.new(message.to_h)

      expect(message.to_h[:tool_calls]).to eq('call_1' => call.to_h)
      expect(rebuilt.tool_calls.first).to have_attributes(id: 'call_1', name: 'weather')
    end

    it 'stays a collection through internal copies' do
      message = described_class.new(role: :assistant, content: '', tool_calls: { 'call_1' => call })

      expect(message.with_tool_calls({ 'call_1' => call }).tool_calls).to be_a(RubyLLM::ToolCall::Collection)
      expect(message.without_native_content.tool_calls).to be_a(RubyLLM::ToolCall::Collection)
      expect(message.tool_calls.first).to be(call)
    end
  end

  describe '#content' do
    it 'normalizes nil content to empty string for assistant tool-call messages' do
      tool_call = RubyLLM::ToolCall.new(id: 'call_1', name: 'weather', arguments: {})
      message = described_class.new(role: :assistant, content: nil, tool_calls: { 'call_1' => tool_call })

      expect(message.content).to eq('')
    end

    it 'keeps nil content for messages without tool calls' do
      message = described_class.new(role: :assistant, content: nil, tool_calls: nil)

      expect(message.content).to be_nil
    end

    it 'rejects non-string content' do
      expect do
        described_class.new(role: :assistant, content: { name: 'Alice' })
      end.to raise_error(ArgumentError, /content must be a String/)
    end
  end

  describe '#parsed' do
    it 'parses JSON content' do
      message = described_class.new(role: :assistant, content: '{"name":"Alice","age":30}')

      expect(message.parsed).to eq({ 'name' => 'Alice', 'age' => 30 })
    end

    it 'returns nil for nil content' do
      message = described_class.new(role: :assistant, content: nil)

      expect(message.parsed).to be_nil
    end

    it 'raises for non-JSON content' do
      message = described_class.new(role: :assistant, content: 'plain text')

      expect { message.parsed }.to raise_error(JSON::ParserError)
    end

    it 'returns nil for a tool-call turn without text' do
      tool_call = RubyLLM::ToolCall.new(id: 'call_1', name: 'weather', arguments: {})
      message = described_class.new(role: :assistant, content: nil, tool_calls: { 'call_1' => tool_call })

      expect(message.parsed).to be_nil
    end
  end

  describe '#parsed with commentary before the final answer' do
    let(:model) { model_for(:openai) }
    let(:schema) do
      { type: 'object', properties: { total: { type: 'number' } }, required: ['total'], additionalProperties: false }
    end

    def item(phase, text)
      { type: 'message', id: "msg_#{phase}", role: 'assistant', status: 'completed', phase:,
        content: [{ type: 'output_text', text:, annotations: [] }] }
    end

    before do
      output = [item('commentary', 'We read the total from the invoice.'), item('final_answer', '{"total":12.1}')]
      body = { id: 'resp_1', object: 'response', status: 'completed', model:, output:,
               usage: { input_tokens: 5, output_tokens: 20, total_tokens: 25 } }
      stub_request(:post, 'https://api.openai.com/v1/responses').to_return_json(body:)
    end

    def ask
      RubyLLM.context { |config| config.openai_api_key = 'test' }
             .chat(model:, provider: :openai).with_schema(schema).ask('What is the total?')
    end

    it 'parses only the final answer' do
      response = ask

      expect(response.content).to eq("We read the total from the invoice.\n\n{\"total\":12.1}")
      expect(response.parsed).to eq('total' => 12.1)
    end

    it 'parses nothing from a turn that is only commentary' do
      body = { id: 'resp_2', object: 'response', status: 'completed', model:,
               output: [item('commentary', 'We read the total from the invoice.')],
               usage: { input_tokens: 5, output_tokens: 10, total_tokens: 15 } }
      stub_request(:post, 'https://api.openai.com/v1/responses').to_return_json(body:)

      expect(ask.parsed).to be_nil
    end

    it 'parses only the final answer of a message rebuilt from to_h' do
      expect(described_class.new(ask.to_h).parsed).to eq('total' => 12.1)
    end

    it 'parses only the final answer after a JSON round trip' do
      restored = described_class.new(ask.to_h)
      restored.ruby_llm_usage_entries = ask.ruby_llm_usage_entries

      expect(restored.parsed).to eq('total' => 12.1)
    end
  end

  describe '#background?' do
    it 'is true for the first result of a background tool call only' do
      first = described_class.new(role: :tool, content: 'Started.', tool_call_id: 'call_1', finish_reason: :background)
      final = described_class.new(role: :tool, content: 'Done.', tool_call_id: 'call_1')

      expect(first).to be_background
      expect(final).not_to be_background
    end
  end

  describe '#tool_error_message' do
    it 'returns the error of a failed tool result' do
      message = described_class.new(role: :tool, content: '{"error":"Display locked"}', tool_call_id: 'call_1')

      expect(message.tool_error_message).to eq('Display locked')
    end

    it 'returns nil for successful, plain-text, and non-object tool results' do
      results = ['{"status":"ok"}', 'Screen captured', '["error"]'].map do |content|
        described_class.new(role: :tool, content:, tool_call_id: 'call_1').tool_error_message
      end

      expect(results).to eq([nil, nil, nil])
    end

    it 'returns nil for a message that is not a tool result' do
      message = described_class.new(role: :assistant, content: '{"error":"quoted by the model"}')

      expect(message.tool_error_message).to be_nil
    end
  end

  describe '.new from #to_h attributes' do
    it 'restores earlier provider ID keys while serializing the current names' do
      message = described_class.new(
        role: :assistant, content: '',
        tool_calls: { 'invocation_1' => { 'id' => 'invocation_1', 'provider_id' => 'call_1', 'name' => 'lookup' } }
      )
      result = described_class.new(role: :tool, content: 'Done', tool_call_id: 'invocation_1',
                                   provider_tool_call_id: 'call_1')

      expect(message.tool_calls.fetch('invocation_1')).to have_attributes(id: 'invocation_1',
                                                                          provider_call_id: 'call_1')
      expect(result).to have_attributes(tool_call_id: 'invocation_1', provider_call_id: 'call_1')
      expect(message.to_h[:tool_calls]['invocation_1']).to include(provider_call_id: 'call_1')
      expect(message.to_h[:tool_calls]['invocation_1']).not_to have_key(:provider_id)
      expect(result.to_h).to include(provider_call_id: 'call_1')
      expect(result.to_h).not_to have_key(:provider_tool_call_id)
    end

    it 'preserves a remote approval through JSON serialization' do
      call = RubyLLM::ToolCall.new(id: 'approval_1', name: 'search', arguments: { 'query' => 'Ruby' },
                                   remote: true)
      original = described_class.new(role: :assistant, content: '', tool_calls: { call.id => call })

      attributes = JSON.parse(JSON.generate(original.to_h)).transform_keys(&:to_sym)
      rebuilt = described_class.new(attributes)

      expect(rebuilt.tool_calls.fetch(call.id))
        .to have_attributes(id: 'approval_1', remote?: true, arguments: { 'query' => 'Ruby' })
      expect(rebuilt.to_h).to eq(original.to_h)
    end

    context 'with signature-only thinking' do
      let(:original) do
        described_class.new(role: :assistant, content: 'Done.',
                            thinking: RubyLLM::Thinking.new(signature: 'opaque-signature'))
      end

      it 'preserves thinking without text through a Hash round trip' do
        rebuilt = described_class.new(original.to_h)

        expect(rebuilt.thinking).to have_attributes(text: nil, signature: 'opaque-signature')
        expect(rebuilt.to_h).to eq(original.to_h)
      end

      it 'preserves thinking without text through a JSON round trip' do
        attributes = JSON.parse(JSON.generate(original.to_h)).transform_keys(&:to_sym)
        rebuilt = described_class.new(attributes)

        expect(rebuilt.thinking).to have_attributes(text: nil, signature: 'opaque-signature')
        expect(rebuilt.to_h).to eq(original.to_h)
      end
    end

    it 'preserves an empty thinking text with its signature' do
      original = described_class.new(role: :assistant, content: 'Done.',
                                     thinking: RubyLLM::Thinking.new(text: '', signature: 'opaque-signature'))

      expect(described_class.new(original.to_h).thinking)
        .to have_attributes(text: '', signature: 'opaque-signature')
    end

    it 'preserves thinking text without a signature' do
      original = described_class.new(role: :assistant, content: 'Done.',
                                     thinking: RubyLLM::Thinking.new(text: 'Checking.'))

      expect(described_class.new(original.to_h).thinking).to have_attributes(text: 'Checking.', signature: nil)
    end

    it 'rebuilds tool calls, thinking, and citations as value objects' do
      original = described_class.new(
        role: :assistant,
        content: 'Berlin is sunny.',
        tool_calls: {
          'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'weather', arguments: { 'city' => 'Berlin' })
        },
        thinking: RubyLLM::Thinking.new(text: 'Check the forecast.', signature: 'sig'),
        citations: [RubyLLM::Citation.new(url: 'https://example.com', title: 'Forecast')],
        server_tool_calls: [RubyLLM::ServerToolCall.new(type: 'web_search', raw: { query: 'Berlin' })],
        finish_reason: 'stop'
      )

      rebuilt = described_class.new(original.to_h)

      expect(rebuilt.tool_calls['call_1']).to be_a(RubyLLM::ToolCall)
      expect(rebuilt.thinking).to be_a(RubyLLM::Thinking)
      expect(rebuilt.citations.first).to be_a(RubyLLM::Citation)
      expect(rebuilt.server_tool_calls.first).to be_a(RubyLLM::ServerToolCall)
      expect(rebuilt.to_h).to eq(original.to_h)
    end

    context 'with attachments' do
      let(:image_path) { File.expand_path('../fixtures/ruby.png', __dir__) }
      let(:original) do
        described_class.new(role: :user, content: 'Look',
                            attachments: [RubyLLM::Attachment.new(image_path, filename: 'custom.png',
                                                                              resolution: :high)])
      end

      it 'rebuilds attachments as usable value objects' do
        rebuilt = described_class.new(original.to_h)

        expect(rebuilt.attachments).to contain_exactly(
          have_attributes(filename: 'custom.png', mime_type: 'image/png', resolution: :high,
                          content: File.binread(image_path))
        )
        expect(rebuilt.to_h).to eq(original.to_h)
      end

      it 'rebuilds attachments through JSON serialization' do
        attributes = JSON.parse(JSON.generate(original.to_h)).transform_keys(&:to_sym)

        rebuilt = described_class.new(attributes)

        expect(rebuilt.to_h).to eq(original.to_h)
      end
    end
  end

  describe '#thinking' do
    it 'builds thinking from a signature without text' do
      message = described_class.new(role: :assistant, content: 'Done.', thinking_signature: 'opaque-signature')

      expect(message.thinking).to have_attributes(text: nil, signature: 'opaque-signature')
    end

    [nil, ''].each do |signature|
      it "keeps thinking absent when its text is nil and its signature is #{signature.inspect}" do
        message = described_class.new(role: :assistant, content: 'Done.', thinking: nil,
                                      thinking_signature: signature)

        expect(message.thinking).to be_nil
      end
    end

    it 'keeps an existing thinking object and its signature' do
      thinking = RubyLLM::Thinking.new(signature: 'original-signature')
      message = described_class.new(role: :assistant, content: 'Done.', thinking:,
                                    thinking_signature: 'other-signature')

      expect(message.thinking).to be(thinking)
      expect(message.thinking.signature).to eq('original-signature')
    end

    it 'keeps the signature supplied inside a thinking Hash' do
      message = described_class.new(role: :assistant, content: 'Done.',
                                    thinking: { 'signature' => 'original-signature' },
                                    thinking_signature: 'other-signature')

      expect(message.thinking).to have_attributes(text: nil, signature: 'original-signature')
    end
  end

  describe '#attachments' do
    let(:image_path) { File.expand_path('../fixtures/ruby.png', __dir__) }

    it 'defaults to an empty array' do
      message = described_class.new(role: :user, content: 'hello')

      expect(message.attachments).to eq([])
    end

    it 'wraps a single source' do
      message = described_class.new(role: :user, content: 'look', attachments: image_path)

      expect(message.attachments.map(&:filename)).to eq(['ruby.png'])
    end

    it 'wraps grouped hash sources and skips blanks' do
      message = described_class.new(role: :user, content: 'look', attachments: { image: [image_path, nil, ''] })

      expect(message.attachments.map(&:filename)).to eq(['ruby.png'])
    end

    it 'appears in to_h only when present' do
      with_files = described_class.new(role: :user, content: 'look', attachments: image_path)
      without_files = described_class.new(role: :user, content: 'look')

      expect(with_files.to_h[:attachments].length).to eq(1)
      expect(without_files.to_h).not_to have_key(:attachments)
    end
  end

  describe '#cache_until_here' do
    it 'marks the message as a cache boundary' do
      message = described_class.new(role: :user, content: 'hello')

      expect(message.cache_until_here?).to be false
      expect(message.cache_until_here).to eq(message)
      expect(message.cache_until_here?).to be true
    end

    it 'can be initialized as a cache boundary' do
      message = described_class.new(role: :user, content: 'hello', cache_until_here: true)

      expect(message.cache_until_here?).to be true
    end
  end

  describe '#cost' do
    it 'preserves an explicitly unknown cost with zero usage through serialization' do
      message = described_class.new(role: :assistant, content: 'Report', input_tokens: 0, output_tokens: 0,
                                    cost: RubyLLM::Cost.from_h({}))

      expect(message.cost.total).to be_nil
      expect(message.to_h[:cost]).to eq({})
      expect(described_class.new(message.to_h).cost.total).to be_nil
    end

    it 'preserves a supplied cost while allowing explicit model repricing' do
      message = described_class.new(role: :assistant, content: 'Report', input_tokens: 1_000, output_tokens: 2_000,
                                    cost: RubyLLM::Cost.from_h({ total: 0.02 }))

      expect(message.cost.total).to eq(0.02)
      expect(described_class.new(message.to_h).cost.total).to eq(0.02)
      expect(message.cost(model: model).total).to eq(0.005)
    end

    it 'reprices tokens that carry a provider-reported cost when given a model' do
      message = described_class.new(role: :assistant, content: 'Report', input_tokens: 1_000, output_tokens: 2_000,
                                    reported_cost: 0.015)

      expect(message.cost.total).to eq(0.015)
      expect(message.cost(model: model).total).to eq(0.005)
      expect(message.cost(model: model).to_h).to include(input: 0.001, output: 0.004, total: 0.005)
      expect(message.tokens.reported_cost).to eq(0.015)
    end

    it 'reprices attempts that reported their cost when given a model' do
      entry = RubyLLM::Accounting::Usage::Entry.new(
        operation: :chat, provider: model.provider, model: model.id, status: :succeeded,
        tokens: RubyLLM::Tokens.new(input: 1_000, output: 2_000, reported_cost: 0.015)
      )
      message = described_class.new(role: :assistant, content: 'Report', usage_entries: [entry])

      expect(message.cost.total).to eq(0.015)
      expect(message.cost(model: model).total).to eq(0.005)
    end

    it 'uses actual attempt accounting before a supplied cost' do
      entry = RubyLLM::Accounting::Usage::Entry.new(
        operation: :chat, provider: model.provider, model: model.id,
        status: :succeeded, tokens: RubyLLM::Tokens.new(input: 1_000, output: 2_000),
        cost: RubyLLM::Cost.from_h({ total: 0.03 })
      )
      message = described_class.new(role: :assistant, content: 'Report', cost: { total: 0.02 }, usage_entries: [entry])

      expect(message.cost.total).to eq(0.03)
      expect(described_class.new(message.to_h).cost.total).to eq(0.03)
      expect(message.cost(model: model).total).to eq(0.005)
    end

    it 'preserves the provider-reported cost through a JSON round trip' do
      allow(RubyLLM.models).to receive(:find).and_call_original
      allow(RubyLLM.models).to receive(:find).with('priced-model').and_return(model)
      message = described_class.new(role: :assistant, content: 'Report', model: 'priced-model',
                                    input_tokens: 1_000, output_tokens: 2_000, reported_cost: 0.015)

      attributes = JSON.parse(JSON.generate(message.to_h)).transform_keys(&:to_sym)
      rebuilt = described_class.new(attributes)

      expect(message.to_h[:reported_cost]).to eq(0.015)
      expect(rebuilt.cost.total).to eq(0.015)
      expect(rebuilt.to_h).to eq(message.to_h)
    end

    it 'serializes the cost each attempt reported' do
      entries = [0.01, 0.02].map do |reported|
        RubyLLM::Accounting::Usage::Entry.new(
          operation: :chat, provider: model.provider, model: model.id, status: :succeeded,
          tokens: RubyLLM::Tokens.new(input: 1_000, output: 2_000, reported_cost: reported)
        )
      end
      message = described_class.new(role: :assistant, content: 'Report', usage_entries: entries)

      expect(message.to_h[:reported_cost]).to eq(0.03)
      expect(described_class.new(message.to_h).cost.total).to eq(0.03)
    end

    it 'omits a reported cost the provider did not send' do
      message = described_class.new(role: :assistant, content: 'Hello', input_tokens: 1_000)

      expect(message.to_h).not_to have_key(:reported_cost)
    end

    it 'calculates cost from the supplied model' do
      message = described_class.new(role: :assistant, content: 'Hello', input_tokens: 1_000, output_tokens: 2_000)

      expect(message.cost(model: model).total).to eq(0.005)
      expect(message.cost(model: model).to_h).to include(input: 0.001, output: 0.004, total: 0.005)
      expect(message.to_h).not_to have_key(:cost)
    end

    it 'uses the message model for cost lookup' do
      allow(RubyLLM.models).to receive(:find).and_call_original
      allow(RubyLLM.models).to receive(:find).with('priced-model').and_return(model)

      message = described_class.new(
        role: :assistant,
        content: 'Hello',
        input_tokens: 1_000,
        output_tokens: 2_000,
        model: 'priced-model'
      )

      expect(message.cost.total).to eq(0.005)
    end

    it 'returns nil when the message model cannot be found' do
      message = described_class.new(
        role: :assistant,
        content: 'Hello',
        input_tokens: 1_000,
        model: 'missing-model'
      )

      expect(message.cost.total).to be_nil
    end
  end

  describe '#tokens' do
    it 'always returns token and cost value objects' do
      message = described_class.new(role: :user, content: 'Hello')

      expect(message.tokens).to be_a(RubyLLM::Tokens)
      expect(message.tokens.to_h).to be_empty
      expect(message.cost).to be_a(RubyLLM::Cost)
      expect(message.cost.total).to be_nil
    end

    it 'exposes every bucket through the token value only' do
      message = described_class.new(
        role: :assistant,
        content: 'Hello',
        input_tokens: 10,
        output_tokens: 4,
        cache_read_tokens: 42,
        cache_write_tokens: 7,
        thinking_tokens: 2
      )

      expect(message.tokens.input).to eq(10)
      expect(message.tokens.output).to eq(4)
      expect(message.tokens.cache_read).to eq(42)
      expect(message.tokens.cache_write).to eq(7)
      expect(message.tokens.thinking).to eq(2)
      expect(message).not_to respond_to(
        :input_tokens, :output_tokens, :cache_read_tokens, :cache_write_tokens, :thinking_tokens, :usage
      )
    end
  end

  describe '#model_info' do
    it 'does not substitute another provider when the recorded model is missing' do
      original = RubyLLM.models.find(model_for(:openai, :temperature), provider: :openai)
      allow(RubyLLM).to receive(:models).and_return(RubyLLM::Models.new([original]))
      entry = RubyLLM::Accounting::Usage::Entry.new(
        operation: :chat, provider: 'custom', model: original.id, status: :succeeded
      )
      message = described_class.new(role: :assistant, content: 'ok', model: original.id, usage_entries: [entry])

      expect(message.model_info).to be_nil
    end

    it 'finds the model of the provider a rebuilt message names' do
      message = described_class.new(role: :assistant, content: 'ok', model: 'mistral-medium-3', provider: 'vertexai')

      expect(described_class.new(message.to_h).model_info)
        .to eq(RubyLLM.models.find('mistral-medium-3', provider: :vertexai))
    end

    it 'is nil when the provider a message names is not registered' do
      message = described_class.new(role: :assistant, content: 'ok', model: model_for(:anthropic), provider: 'custom')

      expect(message.model_info).to be_nil
    end
  end

  describe '#to_h' do
    it 'includes finish_reason when present' do
      message = described_class.new(role: :assistant, content: 'Hello', finish_reason: 'length')

      expect(message.finish_reason).to eq(:length)
      expect(message.to_h[:finish_reason]).to eq(:length)
    end

    it 'includes cache_until_here when marked' do
      message = described_class.new(role: :user, content: 'Hello').cache_until_here

      expect(message.to_h[:cache_until_here]).to be true
    end

    it 'rebuilds a message without content' do
      messages = [
        described_class.new(role: :user, content: nil, attachments: [StringIO.new('hi')]),
        described_class.new(role: :assistant, content: nil, thinking: 'Considering', finish_reason: :max_tokens)
      ]

      rebuilt = messages.map { |message| described_class.new(message.to_h) }

      expect(rebuilt.map(&:content)).to eq([nil, nil])
      expect(rebuilt.first.attachments.size).to eq(1)
      expect(rebuilt.last).to have_attributes(finish_reason: :max_tokens)
      expect(rebuilt.last.thinking.text).to eq('Considering')
    end
  end

  describe '#truncated?' do
    it 'is true when a token limit stopped the response' do
      expect(described_class.new(role: :assistant, content: 'Hi', finish_reason: :max_tokens)).to be_truncated
      expect(described_class.new(role: :assistant, content: 'Hi', finish_reason: :stop)).not_to be_truncated
    end
  end

  describe '#model_id' do
    it 'returns the same id as #model' do
      message = described_class.new(role: :assistant, content: 'Hi', model: model_for(:openai))

      expect(message.model_id).to eq(model_for(:openai))
      expect(described_class.new(role: :user, content: 'Hi').model_id).to be_nil
    end
  end

  describe 'finish reason predicates' do
    {
      stopped?: 'stop',
      max_tokens?: 'max_tokens',
      tool_call_stop?: 'tool_calls',
      content_filtered?: 'content_filter'
    }.each do |predicate, finish_reason|
      it "returns true for #{predicate} on the normalized #{finish_reason} reason" do
        message = described_class.new(role: :assistant, content: 'Hello', finish_reason: finish_reason)

        expect(message.public_send(predicate)).to be(true)
      end
    end

    it 'leaves provider spellings to the protocols' do
      message = described_class.new(role: :assistant, content: 'Hello', finish_reason: 'end_turn')

      expect(message).not_to be_stopped
      expect(message.finish_reason).to eq(:end_turn)
    end

    it 'returns false when finish_reason is nil or unknown' do
      nil_message = described_class.new(role: :assistant, content: 'Hello', finish_reason: nil)
      unknown_message = described_class.new(role: :assistant, content: 'Hello', finish_reason: 'weird_provider_value')

      %i[stopped? max_tokens? tool_call_stop? content_filtered?].each do |predicate|
        expect(nil_message.public_send(predicate)).to be(false)
        expect(unknown_message.public_send(predicate)).to be(false)
      end
    end

    it 'is inherited by streaming chunks' do
      chunk = RubyLLM::Chunk.new(role: :assistant, content: nil, finish_reason: 'max_tokens')

      expect(chunk.max_tokens?).to be(true)
    end

    it 'reports a tool-call stop even when the provider says the turn completed' do
      tool_call = RubyLLM::ToolCall.new(id: 'call_1', name: 'weather', arguments: {})
      message = described_class.new(role: :assistant, content: nil, tool_calls: { 'call_1' => tool_call },
                                    finish_reason: 'stop')

      expect(message).to be_tool_call_stop
      expect(message).not_to be_stopped
    end
  end

  describe '#tool_results' do
    let(:call) do
      described_class.new(
        role: :assistant,
        content: '',
        tool_calls: {
          'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'weather', arguments: {}),
          'call_2' => RubyLLM::ToolCall.new(id: 'call_2', name: 'time', arguments: {})
        }
      )
    end
    let(:weather_result) { described_class.new(role: :tool, content: 'sunny', tool_call_id: 'call_1') }
    let(:time_result) { described_class.new(role: :tool, content: 'noon', tool_call_id: 'call_2') }

    before do
      conversation = instance_double(RubyLLM::Chat, messages: [call, weather_result, time_result])
      [call, weather_result, time_result].each { |message| message.conversation = conversation }
    end

    it 'returns the tool result messages answering the calls' do
      expect(call.tool_results).to eq([weather_result, time_result])
    end

    it 'returns an empty array for messages that made no tool calls' do
      expect(weather_result.tool_results).to eq([])
    end
  end
end
