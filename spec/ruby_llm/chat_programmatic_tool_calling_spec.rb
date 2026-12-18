# frozen_string_literal: true

require 'spec_helper'

# The wire examples follow the providers' programmatic tool calling guides:
# https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling
# https://developers.openai.com/api/docs/guides/tools-programmatic-tool-calling
RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:requests) { [] }

  def stub_turns(url, replies)
    stub_request(:post, url).to_return do |request|
      requests << JSON.parse(request.body)
      reply = replies.shift or raise "Unexpected request to #{url}"
      { body: JSON.generate(reply), headers: { 'Content-Type' => 'application/json' } }
    end
  end

  describe 'with Anthropic code execution calling a tool' do
    let(:query_database) do
      Class.new(RubyLLM::Tool) do
        def self.name = 'QueryDatabase'

        description 'Execute a SQL query against the sales database. Returns a list of rows as JSON objects.'
        parameter :sql, description: 'SQL query to execute'
        provider_options allowed_callers: ['code_execution_20260120']

        def execute(**)
          '[{"customer_id": "C1", "revenue": 45000}, {"customer_id": "C2", "revenue": 38000}]'
        end
      end
    end

    let(:chat) do
      RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
             .with_provider_tools(:code_execution).with_tools(query_database)
    end

    def code
      "import json\n\nrows = json.loads(await query_database({'sql': '<sql>'}))\n" \
        "top_customers = sorted(rows, key=lambda x: x['revenue'], reverse=True)[:5]\n" \
        "print(f'Top 5 customers: {top_customers}')"
    end

    def paused
      {
        id: 'msg_1', type: 'message', role: 'assistant', model: model_for(:anthropic),
        content: [
          { type: 'text', text: "I'll query the purchase history and analyze the results." },
          { type: 'server_tool_use', id: 'srvtoolu_abc123', name: 'code_execution', input: { code: } },
          { type: 'tool_use', id: 'toolu_def456', name: 'query_database', input: { sql: '<sql>' },
            caller: { type: 'code_execution_20260120', tool_id: 'srvtoolu_abc123' } }
        ],
        container: { id: 'container_xyz789', expires_at: '2026-01-20T14:30:00Z' },
        stop_reason: 'tool_use', usage: { input_tokens: 10, output_tokens: 5 }
      }
    end

    def paused_again
      {
        id: 'msg_2', type: 'message', role: 'assistant', model: model_for(:anthropic),
        content: [
          { type: 'tool_use', id: 'toolu_ghi789', name: 'query_database', input: { sql: '<sql>' },
            caller: { type: 'code_execution_20260120', tool_id: 'srvtoolu_abc123' } }
        ],
        container: { id: 'container_xyz789', expires_at: '2026-01-20T14:35:00Z' },
        stop_reason: 'tool_use', usage: { input_tokens: 10, output_tokens: 5 }
      }
    end

    def completed
      {
        id: 'msg_3', type: 'message', role: 'assistant', model: model_for(:anthropic),
        content: [
          { type: 'code_execution_tool_result', tool_use_id: 'srvtoolu_abc123',
            content: { type: 'code_execution_result', stdout: 'Top 5 customers: [...]', stderr: '',
                       return_code: 0, content: [] } },
          { type: 'text', text: 'Customer C1 leads at $45,000.' }
        ],
        container: { id: 'container_xyz789', expires_at: '2026-01-20T14:40:00Z' },
        stop_reason: 'end_turn', usage: { input_tokens: 10, output_tokens: 5 }
      }
    end

    it 'sends the container back with the results the paused code waits for' do
      stub_turns('https://api.anthropic.com/v1/messages', [paused, completed])

      response = chat.ask('Identify our top 5 customers by revenue')

      expect(response.content).to eq('Customer C1 leads at $45,000.')
      expect(requests.first).not_to have_key('container')
      expect(requests.last['container']).to eq('container_xyz789')
    end

    it 'replays the call with its caller and answers it with only tool results' do
      stub_turns('https://api.anthropic.com/v1/messages', [paused, completed])

      chat.ask('Identify our top 5 customers by revenue')

      assistant, results = requests.last['messages'].last(2)
      expect(assistant['content'].map { |block| block['type'] }).to eq(%w[text server_tool_use tool_use])
      expect(assistant['content'].last['caller'])
        .to eq('type' => 'code_execution_20260120', 'tool_id' => 'srvtoolu_abc123')
      expect(results['content'].map { |block| [block['type'], block['tool_use_id']] })
        .to eq([%w[tool_result toolu_def456]])
    end

    it 'keeps a call the paused code makes after resuming with its caller and container' do
      stub_turns('https://api.anthropic.com/v1/messages', [paused, paused_again, completed])

      chat.ask('Identify our top 5 customers by revenue')

      resumed = requests.last['messages'][-2]
      expect(resumed['content']).to eq([paused_again[:content].first.transform_keys(&:to_s).merge(
        'input' => { 'sql' => '<sql>' }, 'caller' => { 'type' => 'code_execution_20260120',
                                                       'tool_id' => 'srvtoolu_abc123' }
      )])
      expect(requests.map { |request| request['container'] }).to eq([nil, 'container_xyz789', 'container_xyz789'])
    end

    it 'sends the container when a message joins the turn after the results' do
      stub_turns('https://api.anthropic.com/v1/messages', [paused, completed])
      chat.after_tool_result { chat.add_message(role: :user, content: 'Include C3 too.') }

      chat.ask('Identify our top 5 customers by revenue')

      expect(requests.last['container']).to eq('container_xyz789')
    end

    it 'starts a new turn without the container' do
      stub_turns('https://api.anthropic.com/v1/messages', [paused, completed, completed])

      chat.ask('Identify our top 5 customers by revenue')
      chat.ask('Thanks')

      expect(requests.last).not_to have_key('container')
      expect(requests.last['messages'].flat_map { |message| Array(message['content']) })
        .to all(satisfy { |block| !block.is_a?(Hash) || block['type'] != 'container' })
    end

    it 'sends the container a streamed pause reported' do
      replies = [events_for(paused), events_for(completed)]
      stub_request(:post, 'https://api.anthropic.com/v1/messages').to_return do |request|
        requests << JSON.parse(request.body)
        { body: replies.shift, headers: { 'Content-Type' => 'text/event-stream' } }
      end

      response = chat.ask('Identify our top 5 customers by revenue') { |_chunk| nil }

      expect(response.content).to eq('Customer C1 leads at $45,000.')
      expect(requests.last['container']).to eq('container_xyz789')
      expect(requests.last['messages'][-2]['content'].last['caller'])
        .to eq('type' => 'code_execution_20260120', 'tool_id' => 'srvtoolu_abc123')
    end

    it 'sends the container a streamed message started with' do
      replies = [events_for(paused, container_at: :start), events_for(completed)]
      stub_request(:post, 'https://api.anthropic.com/v1/messages').to_return do |request|
        requests << JSON.parse(request.body)
        { body: replies.shift, headers: { 'Content-Type' => 'text/event-stream' } }
      end

      chat.ask('Identify our top 5 customers by revenue') { |_chunk| nil }

      expect(requests.last['container']).to eq('container_xyz789')
    end

    def events_for(message, container_at: :delta)
      at_start = container_at == :start
      start = message.except(:content, :container, :stop_reason)
                     .merge(content: [], container: (message[:container] if at_start))
      events = [{ type: 'message_start', message: start }]
      message[:content].each_with_index do |block, index|
        events.concat(block_events(block, index))
      end
      events << { type: 'message_delta',
                  delta: { stop_reason: message[:stop_reason], container: (message[:container] unless at_start) },
                  usage: { output_tokens: 5 } }
      events << { type: 'message_stop' }
      events.map { |event| "event: #{event[:type]}\ndata: #{JSON.generate(event)}\n\n" }.join
    end

    def block_events(block, index)
      deltas = if block[:input]
                 [{ type: 'input_json_delta', partial_json: JSON.generate(block[:input]) }]
               elsif block[:type] == 'text'
                 [{ type: 'text_delta', text: block[:text] }]
               else
                 []
               end
      started = block.merge(block[:input] ? { input: {} } : {}).merge(block[:type] == 'text' ? { text: '' } : {})
      [{ type: 'content_block_start', index:, content_block: started },
       *deltas.map { |delta| { type: 'content_block_delta', index:, delta: } },
       { type: 'content_block_stop', index: }]
    end
  end

  describe 'with OpenAI programmatic tool calling' do
    let(:get_inventory) do
      Class.new(RubyLLM::Tool) do
        def self.name = 'GetInventory'

        description 'Return an object with sku (string) and available_units (number).'
        parameter :sku, description: 'The SKU'
        provider_options allowed_callers: ['programmatic']

        def execute(sku:) = { sku:, available_units: 42 }
      end
    end

    let(:get_demand) do
      Class.new(RubyLLM::Tool) do
        def self.name = 'GetDemand'

        description 'Return an object with sku (string) and requested_units (number).'
        parameter :sku, description: 'The SKU'
        provider_options allowed_callers: ['programmatic']

        def execute(sku:) = { sku:, requested_units: 31 }
      end
    end

    let(:chat) do
      RubyLLM.chat(model: model_for(:openai), provider: :openai)
             .with_provider_tools({ type: 'programmatic_tool_calling' })
             .with_tools(get_inventory, get_demand)
    end

    def program
      {
        type: 'program', id: 'prog_123', call_id: 'call_prog_123',
        code: "const [stock, demand] = await Promise.all([tools.get_inventory({ sku: 'sku_123' }), " \
              "tools.get_demand({ sku: 'sku_123' })]); text(JSON.stringify({ sku: stock.sku }));",
        fingerprint: 'opaque_replay_state'
      }
    end

    def calls
      [
        { type: 'function_call', id: 'fc_123', call_id: 'call_inventory_123', name: 'get_inventory',
          arguments: '{"sku":"sku_123"}', caller: { type: 'program', caller_id: 'call_prog_123' } },
        { type: 'function_call', id: 'fc_456', call_id: 'call_demand_123', name: 'get_demand',
          arguments: '{"sku":"sku_123"}', caller: { type: 'program', caller_id: 'call_prog_123' } }
      ]
    end

    def program_output
      { type: 'program_output', id: 'prog_out_123', call_id: 'call_prog_123',
        result: '{"sku":"sku_123","available_units":42,"requested_units":31,"shortage_units":0}',
        status: 'completed' }
    end

    def answer
      { type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'No shortage for sku_123.' }] }
    end

    def response(*output)
      { id: 'resp_1', object: 'response', status: 'completed', model: model_for(:openai), output:,
        usage: { input_tokens: 10, output_tokens: 5 } }
    end

    it 'returns each function result with the caller of its call' do
      stub_turns('https://api.openai.com/v1/responses', [response(program, *calls), response(program_output, answer)])

      reply = chat.ask('Compare inventory with demand for sku_123.')

      outputs = requests.last['input'].select { |item| item['type'] == 'function_call_output' }
      expect(reply.content).to eq('No shortage for sku_123.')
      expect(outputs.map { |item| [item['call_id'], item['caller']] }).to eq(
        [['call_inventory_123', { 'type' => 'program', 'caller_id' => 'call_prog_123' }],
         ['call_demand_123', { 'type' => 'program', 'caller_id' => 'call_prog_123' }]]
      )
    end

    it 'replays the program and its calls as returned' do
      stub_turns('https://api.openai.com/v1/responses', [response(program, *calls), response(program_output, answer)])

      chat.ask('Compare inventory with demand for sku_123.')

      replayed = requests.last['input'].reject { |item| item['type'] == 'function_call_output' || item['role'] }
      expect(replayed).to eq(JSON.parse(JSON.generate([program, *calls])))
    end

    it 'keeps the caller of a call the program makes after resuming' do
      resumed = calls.first.merge(id: 'fc_789', call_id: 'call_inventory_456')
      stub_turns('https://api.openai.com/v1/responses',
                 [response(program, calls.first), response(resumed), response(program_output, answer)])

      chat.ask('Compare inventory with demand for sku_123.')

      outputs = requests.last['input'].select { |item| item['type'] == 'function_call_output' }
      expect(outputs.map { |item| item['caller'] }).to all(eq('type' => 'program', 'caller_id' => 'call_prog_123'))
      expect(requests.last['input']).to include(JSON.parse(JSON.generate(resumed)))
    end

    it 'continues a turn that ends with the program output and no answer' do
      stub_turns('https://api.openai.com/v1/responses',
                 [response(program, *calls), response(program_output), response(answer)])

      reply = chat.ask('Compare inventory with demand for sku_123.')

      expect(reply.content).to eq('No shortage for sku_123.')
      expect(requests.length).to eq(3)
      expect(requests.last['input'].last).to eq(JSON.parse(JSON.generate(program_output)))
      expect(chat.messages.last.raw_content.map { |item| item['type'] }).to eq(%w[program_output message])
    end

    it 'leaves the output of a direct call without a caller' do
      direct = { type: 'function_call', id: 'fc_1', call_id: 'call_1', name: 'get_inventory',
                 arguments: '{"sku":"sku_123"}' }
      stub_turns('https://api.openai.com/v1/responses', [response(direct), response(answer)])

      chat.ask('How many units of sku_123 are there?')

      output = requests.last['input'].find { |item| item['type'] == 'function_call_output' }
      expect(output).not_to have_key('caller')
    end
  end

  def live_inventory
    Class.new(RubyLLM::Tool) do
      def self.name = 'GetInventory'

      description 'Returns a JSON object with sku (string) and available_units (number).'
      parameter :sku, description: 'The SKU'

      def execute(sku:) = { sku:, available_units: { 'sku_123' => 42, 'sku_456' => 17 }.fetch(sku, 0) }
    end
  end

  {
    anthropic: [:code_execution, ['code_execution_20260120']],
    openai: [{ type: 'programmatic_tool_calling' }, ['programmatic']]
  }.each do |provider, (provider_tool, callers)|
    model = model_for(provider, :programmatic_tool_calling)

    it "runs the tools that programmatic tool calling calls on #{provider}/#{model}", :live do
      tool = Class.new(live_inventory) { provider_options allowed_callers: callers }
      chat = RubyLLM.chat(model:, provider:).with_provider_tools(provider_tool).with_tools(tool)

      response = chat.ask('Write one program that calls get_inventory for sku_123 and sku_456 and adds up ' \
                          'available_units. Reply with the total only.')

      expect(response.content).to include('59')
      expect(chat.messages.flat_map(&:server_tool_calls)).not_to be_empty
      expect(chat.messages.count(&:tool_result?)).to eq(2)
    end
  end
end
