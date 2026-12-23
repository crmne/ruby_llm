# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  around do |example|
    original = RubyLLM.config.sandbox
    RubyLLM.config.sandbox = FakeSandbox.new
    example.run
  ensure
    RubyLLM.config.sandbox = original
  end

  let(:inventory) do
    Class.new(RubyLLM::Tool) do
      def self.name = 'GetInventory'

      description 'Returns a JSON object with sku and available_units.'
      parameter :sku, description: 'The SKU'

      def execute(sku:) = { sku:, available_units: 42 }
    end
  end

  let(:refund) do
    Class.new(RubyLLM::Tool) do
      def self.name = 'Refund'

      description 'Refunds an order'
      parameter :order, description: 'The order ID'
      requires_approval

      def execute(order:) = "refunded #{order}"
    end
  end

  def functions(payload, marker)
    payload[:tools].select { |tool| tool[marker] }.to_h { |tool| [tool[:name].to_s, tool[:allowed_callers]] }
  end

  describe 'on Anthropic' do
    let(:chat) { RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_tools(inventory, refund) }

    it 'lets code execution call every tool that needs no approval' do
      payload = chat.with_code_execution(tools: true, native: true).render

      expect(functions(payload, :input_schema).values_at('get_inventory', 'refund', 'run_code'))
        .to eq([['code_execution_20260120'], nil, nil])
      expect(payload[:tools].filter_map { |tool| tool[:type] }).to eq(['code_execution_20260521'])
    end

    it 'declares code execution once beside the provider tool' do
      payload = chat.with_provider_tools(:code_execution).with_code_execution(tools: true, native: true).render

      expect(payload[:tools].count { |tool| tool[:type].to_s.start_with?('code_execution_') }).to eq(1)
    end

    it 'lets code call a tool that needs approval when named' do
      payload = chat.with_code_execution(tools: [refund, 'get_inventory'], native: true).render

      expect(functions(payload, :input_schema).values_at('get_inventory', 'refund'))
        .to eq([['code_execution_20260120']] * 2)
    end

    it 'lets code call a tool that declares the custom type' do
      custom = Class.new(inventory) { provider_options type: 'custom' }
      payload = chat.with_tools(nil).with_tools(custom).with_code_execution(tools: true, native: true).render

      expect(functions(payload, :input_schema)['get_inventory']).to eq(['code_execution_20260120'])
    end

    it 'keeps the callers a tool declares itself' do
      direct = Class.new(inventory) { provider_options allowed_callers: %w[direct code_execution_20260120] }
      payload = chat.with_tools(nil).with_tools(direct).with_code_execution(tools: true, native: true).render

      expect(functions(payload, :input_schema)['get_inventory']).to eq(%w[direct code_execution_20260120])
    end

    it 'leaves the tools direct without the option' do
      payload = chat.with_code_execution.render

      expect(functions(payload, :input_schema).values).to all(be_nil)
      expect(payload[:tools].filter_map { |tool| tool[:type] }).to be_empty
    end
  end

  describe 'on OpenAI' do
    let(:chat) { RubyLLM.chat(model: model_for(:openai), provider: :openai).with_tools(inventory) }

    it 'lets programs call the tools' do
      payload = chat.with_code_execution(tools: [:get_inventory], native: true).render

      expect(functions(payload, :parameters)['get_inventory']).to eq(['programmatic'])
      expect(payload[:tools]).to include({ type: 'programmatic_tool_calling' })
    end

    it 'leaves the tools not chosen direct' do
      payload = chat.with_tools(refund).with_provider_tools(:web_search)
                    .with_code_execution(tools: [:get_inventory], native: true)
                    .render

      expect(functions(payload, :parameters).values_at('get_inventory', 'refund')).to eq([['programmatic'], nil])
      expect(payload[:tools].find { |tool| tool[:type] == 'web_search' }).not_to have_key(:allowed_callers)
    end

    it 'lets programs call a tool given as an instance' do
      payload = chat.with_code_execution(tools: [inventory.new], native: true).render

      expect(functions(payload, :parameters)['get_inventory']).to eq(['programmatic'])
    end

    it 'declares programmatic tool calling once beside the provider tool' do
      payload = chat.with_provider_tools({ type: 'programmatic_tool_calling' })
                    .with_code_execution(tools: true, native: true).render

      expect(payload[:tools].count { |tool| tool[:type] == 'programmatic_tool_calling' }).to eq(1)
    end

    it 'keeps the callers a function declares itself' do
      direct = Class.new(inventory) { provider_options allowed_callers: %w[direct programmatic] }
      payload = chat.with_tools(nil).with_tools(direct).with_code_execution(tools: true, native: true).render

      expect(functions(payload, :parameters)['get_inventory']).to eq(%w[direct programmatic])
    end

    it 'lets programs call a namespaced tool' do
      crm = Class.new(inventory) { namespace :crm }
      payload = chat.with_tools(nil).with_tools(crm).with_code_execution(tools: true, native: true).render

      group = payload[:tools].find { |tool| tool[:type] == 'namespace' }
      expect(group[:tools].map { |tool| tool[:allowed_callers] }).to eq([['programmatic']])
    end
  end

  it 'raises on a provider that does not run code that calls tools' do
    chat = RubyLLM.chat(model: model_for(:gemini), provider: :gemini).with_tools(inventory)
                  .with_code_execution(tools: true, native: true)

    expect { chat.render }.to raise_error(RubyLLM::UnsupportedServerToolError, /does not run code that calls/)
  end

  it 'lets code call a registered tool chosen by its class' do
    lookup = Class.new(inventory) do
      def initialize(warehouse)
        super()
        @warehouse = warehouse
      end
    end
    chat = RubyLLM.chat(model: model_for(:openai), provider: :openai).with_tools(lookup.new('berlin'))

    expect(functions(chat.with_code_execution(tools: [lookup], native: true).render, :parameters)['get_inventory'])
      .to eq(['programmatic'])
  end

  it 'keeps a tool that decides approval from the call away from code' do
    refunds = Class.new(refund) do
      def self.name = 'Refund'

      def requires_approval?(tool_call) = tool_call.arguments['order'].start_with?('big')
    end
    chat = RubyLLM.chat(model: model_for(:openai), provider: :openai).with_tools(inventory, refunds)

    expect(functions(chat.with_code_execution(tools: true, native: true).render, :parameters).values_at(
             'get_inventory', 'refund'
           ))
      .to eq([['programmatic'], nil])
  end

  describe 'with a background tool' do
    let(:deploy) do
      Class.new(RubyLLM::Tool) do
        def self.name = 'Deploy'

        background
        description 'Deploys the app'

        def execute = RubyLLM::Task.new(status_message: 'Deploying.')
      end
    end
    let(:chat) { RubyLLM.chat(model: model_for(:openai), provider: :openai).with_tools(inventory, deploy) }

    it 'keeps the tool and its wait tool away from code' do
      callers = functions(chat.with_code_execution(tools: true, native: true).render, :parameters)

      expect(callers).to include('get_inventory' => ['programmatic'], 'deploy' => nil, 'wait' => nil)
    end

    it 'lets code call the tool when named' do
      callers = functions(chat.with_code_execution(tools: [deploy], native: true).render, :parameters)

      expect(callers).to include('get_inventory' => nil, 'deploy' => ['programmatic'], 'wait' => nil)
    end
  end

  %i[anthropic openai].each do |provider|
    it "counts the tokens of the code tools #{provider} receives" do
      chat = RubyLLM.chat(model: model_for(provider), provider:).with_tools(inventory)
                    .with_code_execution(tools: true, native: true)
      counted = nil
      stub_request(:post, /count_tokens|input_tokens/).to_return do |request|
        counted = JSON.parse(request.body)
        { body: { input_tokens: 42 }.to_json, headers: { 'Content-Type' => 'application/json' } }
      end

      chat.count_tokens('How many units of sku_123?')

      expect(counted['tools'].find { |tool| tool['name'] == 'get_inventory' }['allowed_callers']).not_to be_nil
    end
  end

  it 'keeps chats whose code calls their tools out of a batch' do
    chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_tools(inventory)
                  .with_code_execution(tools: true, native: true).ask_later('How many units of sku_123?')

    expect { RubyLLM.batch(chat) }.to raise_error(ArgumentError, /batch cannot return each result/)
  end

  it 'batches a chat whose code execution is off' do
    chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_code_execution(false)
                  .ask_later('How many units of sku_123?')

    expect(RubyLLM::Batch.send(:normalize_chats, [chat])).to eq([chat])
  end

  it 'batches a chat that chose no tools for code' do
    chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_code_execution(tools: [], native: true)
                  .ask_later('How many units of sku_123?')

    expect(RubyLLM::Batch.send(:normalize_chats, [chat])).to eq([chat])
  end

  {
    anthropic: [{ 'type' => 'tool_use', 'id' => 'toolu_1', 'name' => 'get_inventory', 'input' => {},
                  'caller' => { 'type' => 'code_execution_20260120', 'tool_id' => 'srvtoolu_1' } },
                { 'type' => 'container', 'id' => 'container_1' }],
    openai: [{ 'type' => 'function_call', 'call_id' => 'toolu_1', 'name' => 'get_inventory', 'arguments' => '{}',
               'caller' => { 'type' => 'program', 'caller_id' => 'call_prog_1' } }]
  }.each do |provider, raw_content|
    it "keeps a chat whose #{provider} program waits out of a batch, even without the option" do
      call = RubyLLM::ToolCall.new(id: 'toolu_1', name: 'get_inventory', arguments: {})
      chat = RubyLLM.chat(model: model_for(provider), provider:).with_tools(inventory)
      chat.add_message(role: :user, content: 'How many units of sku_123?')
      chat.add_message(role: :assistant, content: '', tool_calls: { 'toolu_1' => call }, raw_content:)
      chat.add_message(role: :tool, content: '42', tool_call_id: 'toolu_1')

      expect { RubyLLM::Batch.send(:normalize_chats, [chat]) }.to raise_error(ArgumentError, /batch cannot/)
    end
  end

  it 'batches a chat whose last turn left no program waiting' do
    call = RubyLLM::ToolCall.new(id: 'call_1', name: 'get_inventory', arguments: {})
    direct = { 'type' => 'function_call', 'call_id' => 'call_1', 'name' => 'get_inventory', 'arguments' => '{}' }
    chat = RubyLLM.chat(model: model_for(:openai), provider: :openai).with_tools(inventory)
    chat.add_message(role: :user, content: 'How many units of sku_123?')
    chat.add_message(role: :assistant, content: '', tool_calls: { 'call_1' => call }, raw_content: [direct])
    chat.add_message(role: :tool, content: '42', tool_call_id: 'call_1')

    expect(RubyLLM::Batch.send(:normalize_chats, [chat])).to eq([chat])
  end

  it 'batches a chat whose code finished before a direct tool call' do
    call = RubyLLM::ToolCall.new(id: 'toolu_1', name: 'get_inventory', arguments: {})
    raw_content = [{ 'type' => 'server_tool_use', 'id' => 'srvtoolu_1', 'name' => 'code_execution', 'input' => {} },
                   { 'type' => 'tool_use', 'id' => 'toolu_1', 'name' => 'get_inventory', 'input' => {},
                     'caller' => { 'type' => 'direct' } },
                   { 'type' => 'container', 'id' => 'container_1' }]
    chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_tools(inventory)
    chat.add_message(role: :user, content: 'How many units of sku_123?')
    chat.add_message(role: :assistant, content: '', tool_calls: { 'toolu_1' => call }, raw_content:)
    chat.add_message(role: :tool, content: '42', tool_call_id: 'toolu_1')

    expect(RubyLLM::Batch.send(:normalize_chats, [chat])).to eq([chat])
  end

  it 'batches a compacted chat' do
    chat = RubyLLM.chat(model: model_for(:openai), provider: :openai)
    chat.add_message(role: :assistant, content: '',
                     raw_content: { 'output' => [], RubyLLM::Message::COMPACTION => {} })
    chat.ask_later('How many units of sku_123?')

    expect(RubyLLM::Batch.send(:normalize_chats, [chat])).to eq([chat])
  end

  it 'raises when a protocol is asked for tools it cannot give to code' do
    chat = RubyLLM.chat(model: model_for(:gemini), provider: :gemini)

    expect do
      chat.provider.render(chat.messages, tools: {}, temperature: nil, model: chat.model, tool_prefs: { code: ['x'] })
    end.to raise_error(RubyLLM::UnsupportedServerToolError, /does not run code that calls/)
  end

  it 'raises for a tool the chat does not have' do
    chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
                  .with_code_execution(tools: [:missing], native: true)

    expect { chat.render }.to raise_error(ArgumentError, /missing/)
  end

  it 'lets code call an agent given as a tool' do
    researcher = Class.new(RubyLLM::Agent) do
      def self.name = 'Researcher'

      description 'Researches a topic'
    end
    chat = RubyLLM.chat(model: model_for(:openai), provider: :openai).with_tools(researcher)

    expect(functions(chat.with_code_execution(tools: [researcher], native: true).render, :parameters)['researcher'])
      .to eq(['programmatic'])
  end

  it 'rejects a tools option that names no tools' do
    expect { RubyLLM.chat.with_code_execution(tools: 'get_inventory') }
      .to raise_error(ArgumentError, /tools: takes/)
  end

  it 'sends nothing extra when no tool is chosen' do
    chat = RubyLLM.chat(model: model_for(:gemini), provider: :gemini).with_code_execution(tools: false)

    expect { chat.render }.not_to raise_error
  end

  it 'applies the option from an agent' do
    tool = inventory
    agent = Class.new(RubyLLM::Agent) do
      model model_for(:openai), provider: :openai
      tools tool
      code_execution tools: true, native: true
    end

    expect(functions(agent.chat.render, :parameters)['get_inventory']).to eq(['programmatic'])
  end

  def live_inventory
    Class.new(RubyLLM::Tool) do
      def self.name = 'GetInventory'

      description 'Returns a JSON object with sku (string) and available_units (number).'
      parameter :sku, description: 'The SKU'

      def execute(sku:) = { sku:, available_units: { 'sku_123' => 42, 'sku_456' => 17 }.fetch(sku, 0) }
    end
  end

  %i[anthropic openai].each do |provider|
    model = model_for(provider, :programmatic_tool_calling)

    it "lets code from #{provider}/#{model} call the chat's tools with code execution tools", :live do
      chat = RubyLLM.chat(model:, provider:).with_tools(live_inventory).with_code_execution(tools: true, native: true)
      calls = []
      chat.before_tool_call { |tool_call| calls << tool_call.name }

      response = chat.ask('Write one program that calls get_inventory for sku_123 and sku_456 and adds up ' \
                          'available_units. Reply with the total only.')

      expect(response.content).to include('59')
      expect(calls).to eq(%w[get_inventory get_inventory])
    end
  end
end
