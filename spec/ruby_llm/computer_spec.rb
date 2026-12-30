# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Computer do
  include_context 'with configured RubyLLM'

  let(:driver) do
    Class.new do
      attr_reader :actions

      def initialize
        @actions = []
      end

      def width = 1280
      def height = 800
      def url = 'https://example.test/form'

      def screenshot
        RubyLLM::Attachment.new(StringIO.new('screen'), filename: 'screen.png')
      end

      def perform(action, **options)
        @actions << [action, options]
        nil
      end
    end.new
  end
  let(:computer) { described_class.new(driver) }
  let(:requests) { [] }

  def stub_turns(url, *turns)
    stub_request(:post, url).to_return do |request|
      requests << JSON.parse(request.body)
      body = turns.shift or raise 'Unexpected request'
      { body: JSON.generate(body), headers: { 'Content-Type' => 'application/json' } }
    end
  end

  it 'distinguishes a native computer from a function with the same name' do
    function = Class.new(RubyLLM::Tool) do
      def self.tool_name = 'computer'
    end.new

    expect(computer).to be_computer
    expect(function).not_to be_computer
  end

  it 'requires a positive width from the driver' do
    allow(driver).to receive(:width).and_return(0)
    expect { described_class.new(driver) }.to raise_error(ArgumentError, /dimensions/)
  end

  it 'requires an integer height from the driver' do
    allow(driver).to receive(:height).and_return(1.5)
    expect { described_class.new(driver) }.to raise_error(ArgumentError, /dimensions/)
  end

  it 'accepts a display without a browser URL' do
    display = Struct.new(:width, :height).new(1280, 800)
    expect(described_class.new(display).url).to be_nil
  end

  it 'rejects a protocol without a native computer tool instead of declaring a function' do
    chat = RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol: :chat_completions)
    expect { chat.with_tools(computer).render }.to raise_error(RubyLLM::Error, /cannot express/)
  end

  it 'does not expose an unbound driver as a callable function' do
    expect { computer.call }.to raise_error(RubyLLM::Error, /native tool call/)
  end

  it 'refuses deferred registration without leaving an active driver' do
    chat = RubyLLM.chat(model: model_for(:gemini), provider: :gemini)
    expect { chat.with_tools(computer, defer: true) }.to raise_error(ArgumentError, /cannot be deferred/)
    expect(chat.tools).to be_empty
  end

  it 'rejects a namespaced computer before registering any tools in the call' do
    desktop = Class.new(described_class) { namespace 'desktop' }
    chat = RubyLLM.chat

    expect { chat.with_tools(computer, desktop.new(driver)) }
      .to raise_error(ArgumentError, /cannot be renamed or namespaced/)
    expect(chat.tools).to be_empty
  end

  it 'rejects a renamed computer and keeps the registered driver' do
    renamed = Class.new(described_class) { def self.tool_name = 'screen' }
    chat = RubyLLM.chat.with_tools(computer)

    expect { chat.with_tools(renamed.new(driver)) }.to raise_error(ArgumentError, /cannot be renamed or namespaced/)
    expect(chat.tools).to eq(computer:)
  end

  it 'rejects a file store when a computer is registered' do
    chat = RubyLLM.chat.with_tools(computer)

    expect { chat.with_file_store(:memory) }.to raise_error(ArgumentError, /RubyLLM::Computer.*file store/)
    expect(chat.file_store).to be_nil
    expect(chat.tools).to eq(computer:)
    expect(chat.with_tools(nil).with_file_store.file_store).to be_a(RubyLLM::FileStore::Memory)
  end

  it 'rejects a computer without registering any tools in the same call when a file store is attached' do
    chat = RubyLLM.chat.with_file_store
    report = Class.new(RubyLLM::Tool) { def self.tool_name = 'report' }
    store = chat.file_store

    expect { chat.with_tools(report, computer) }.to raise_error(ArgumentError, /RubyLLM::Computer.*file store/)
    expect(chat.tools).not_to include(:report, :computer)
    expect(chat.file_store).to equal(store)
    expect(chat.with_file_store(nil).with_tools(computer).tools).to eq(computer:)
  end

  it 'rejects a missing screenshot' do
    allow(driver).to receive(:screenshot).and_return(nil)
    expect { computer.screenshot }.to raise_error(RubyLLM::Error, /image attachment/)
  end

  describe 'native computer declarations' do
    {
      anthropic: { type: 'computer_toolset_20260801' },
      gemini: { type: 'computer_use', environment: 'browser' },
      openai: { type: 'computer' }
    }.each do |provider, declaration|
      it "preserves provider options for #{provider}" do
        configured = Class.new(described_class) { provider_options cache_control: { type: 'ephemeral' } }
        chat = RubyLLM.chat(model: model_for(provider), provider:).with_tools(configured.new(driver))

        expect(chat.render[:tools]).to eq([declaration.merge(cache_control: { type: 'ephemeral' })])
      end
    end
  end

  describe 'preparing a computer call' do
    shared_examples 'a computer click' do
      it 'waits for execution, uses screen pixels and preserves the original call' do
        original = JSON.generate(call.to_h)
        tool = protocol.computer_tool(computer, call)
        expect(driver.actions).to be_empty
        expect(tool.requires_approval?(call)).to be(false)

        tool.call(tool_call: call)
        expect(driver.actions).to eq([[:click, { x: 640, y: 400, button: :left, count: 1, keys: [] }]])
        expect(JSON.generate(call.to_h)).to eq(original)
      end

      it 'requires the call at execution time and leaves the registered computer unprepared' do
        tool = protocol.computer_tool(computer, call)

        expect { tool.call }.to raise_error(RubyLLM::Error, /native tool call/)
        expect { computer.call(tool_call: call) }.to raise_error(RubyLLM::Error, /native tool call/)
        expect(driver.actions).to be_empty
      end

      it 'does not prepare a remote call' do
        remote = RubyLLM::ToolCall.new(**call.to_h, remote: true)
        expect(protocol.computer_tool(computer, remote)).to be_nil
      end
    end

    context 'with Responses' do
      let(:protocol) { RubyLLM::Protocols::Responses }
      let(:call) do
        click = { 'type' => 'click', 'x' => 640, 'y' => 400, 'button' => 'left' }
        RubyLLM::ToolCall.new(namespace: 'computer', name: 'actions',
                              arguments: { 'actions' => [click], 'pending_safety_checks' => [] })
      end

      it_behaves_like 'a computer click'
    end

    context 'with Messages' do
      let(:protocol) { RubyLLM::Protocols::Anthropic }
      let(:call) do
        RubyLLM::ToolCall.new(namespace: 'computer', name: 'left_click', arguments: { 'coordinate' => [640, 400] })
      end

      it_behaves_like 'a computer click'
    end

    context 'with Interactions' do
      let(:protocol) { RubyLLM::Protocols::Interactions }
      let(:call) { RubyLLM::ToolCall.new(name: 'click', arguments: { 'x' => 500, 'y' => 500 }) }

      it_behaves_like 'a computer click'
    end
  end

  context 'with the Messages toolset' do
    let(:model) { model_for(:anthropic, :client_toolset) }
    let(:chat) { RubyLLM.chat(model:, provider: :anthropic).with_tools(computer) }

    def members(*actions)
      blocks = actions.each_with_index.map do |(name, input), index|
        { type: 'tool_use', id: "call_#{index}", toolset_name: 'computer', name:, input: input || {} }
      end
      stub_turns('https://api.anthropic.com/v1/messages',
                 { model:, content: blocks, stop_reason: 'tool_use' },
                 { model:, content: [{ type: 'text', text: 'Done' }], stop_reason: 'end_turn' })
    end

    it 'registers through an agent and returns the image only for the screenshot member' do
      agent = Class.new(RubyLLM::Agent) do
        inputs :display
        tools { [display] }
      end
      agent.model(model, provider: :anthropic)
      members(['left_click', { coordinate: [72, 64], text: 'ctrl+shift' }], ['type', { text: 'Luna' }], ['screenshot'])

      expect(agent.new(display: computer).ask('Fill the form').content).to eq('Done')
      expect(driver.actions).to eq([[:click, { x: 72, y: 64, button: :left, count: 1, keys: %w[ctrl shift] }],
                                    [:type, { text: 'Luna' }]])
      expect(requests.first['tools']).to eq([{ 'type' => 'computer_toolset_20260801' }])
      results = requests.last['messages'].last['content']
      expect(results.pluck('tool_use_id')).to eq(%w[call_0 call_1 call_2])
      expect(results.pluck('toolset_name')).to all(eq('computer'))
      expect(results.last['content'].last['type']).to eq('image')
    end

    it 'stops the rest of a batch on an unsupported member' do
      members(['unrecognized'], ['left_click'])
      chat.ask('Inspect')
      expect(driver.actions).to be_empty
      expect(requests.last['messages'].last['content'].pluck('is_error')).to eq([true, true])
    end

    it 'never sends a plain function call to the computer' do
      call = { type: 'tool_use', name: 'left_click', input: {}, id: 'ordinary' }
      stub_turns('https://api.anthropic.com/v1/messages',
                 { model:, content: [call], stop_reason: 'tool_use' },
                 { model:, content: [{ type: 'text', text: 'Done' }], stop_reason: 'end_turn' })
      chat.ask('Inspect')
      expect(driver.actions).to be_empty
      expect(chat.messages[2].tool_error_message).to include('no tool named')
    end

    it 'respects the application approval policy before the first click' do
      reviewed = Class.new(described_class) { requires_approval }
      members(['left_click', { coordinate: [20, 30] }])
      chat.with_tools(reviewed.new(driver)).ask('Save')
      question = chat.pending_questions.first
      expect { question.approve(arguments: { coordinate: [10, 10] }) }.to raise_error(ArgumentError, /Computer actions/)
      expect(driver.actions).to be_empty
      chat.approve(question).complete
      expect(driver.actions).to eq([[:click, { x: 20, y: 30, button: :left, count: 1, keys: [] }]])
    end

    it 'preserves cursor-relative clicks, modifier keys, drag endpoints and timing' do
      members(['double_click'], ['left_mouse_down'], ['mouse_move', { coordinate: [1, 2] }], ['left_mouse_up'],
              ['left_click_drag', { start_coordinate: [3, 4], coordinate: [5, 6] }],
              ['scroll', { scroll_direction: 'up', scroll_amount: 2 }],
              ['key', { text: 'ctrl+v', repeat: 2 }], ['hold_key', { text: 'shift', duration: 1 }],
              ['wait', { duration: 2 }])
      chat.with_tool_options(concurrency: :threads).ask('Inspect')
      expect(driver.actions).to eq([
                                     [:click, { button: :left, count: 2, keys: [] }], [:mouse_down, {}],
                                     [:move, { x: 1, y: 2, keys: [] }], [:mouse_up, {}],
                                     [:drag, { path: [[3, 4], [5, 6]], keys: [] }],
                                     [:scroll, { delta_x: 0, delta_y: -200, keys: [] }],
                                     [:keypress, { keys: %w[ctrl v], repeat: 2 }],
                                     [:hold_key, { keys: ['shift'], seconds: 1 }], [:wait, { seconds: 2 }]
                                   ])
    end

    it 'preserves click modifiers and converts wheel steps to signed pixel distances' do
      members(['right_click', { coordinate: [10, 20], text: 'ctrl' }], ['middle_click'], ['triple_click'],
              ['scroll', { scroll_direction: 'left', scroll_amount: 2, coordinate: [10, 20], text: 'shift' }],
              ['scroll', { scroll_direction: 'right', scroll_amount: 1 }],
              ['scroll', { scroll_direction: 'down', scroll_amount: 3 }])
      chat.ask('Inspect')
      expect(driver.actions).to eq([
                                     [:click, { x: 10, y: 20, button: :right, count: 1, keys: ['ctrl'] }],
                                     [:click, { button: :middle, count: 1, keys: [] }],
                                     [:click, { button: :left, count: 3, keys: [] }],
                                     [:scroll, { x: 10, y: 20, delta_x: -200, delta_y: 0, keys: ['shift'] }],
                                     [:scroll, { delta_x: 100, delta_y: 0, keys: [] }],
                                     [:scroll, { delta_x: 0, delta_y: 300, keys: [] }]
                                   ])
    end

    it 'rejects unknown wheel directions before sending input to the driver' do
      members(['scroll', { scroll_direction: 'unknown', scroll_amount: 1 }])
      expect { chat.ask('Scroll') }.to raise_error(RubyLLM::Error, /Unknown scroll direction/)
      expect(driver.actions).to be_empty
    end

    it 'returns a cursor position and a zoom image from the driver' do
      allow(driver).to receive(:perform).with(:cursor_position).and_return([24, 42])
      allow(driver).to receive(:perform).with(:zoom, region: [1, 2, 3, 4]).and_return(driver.screenshot)
      members(['cursor_position'], ['zoom', { region: [1, 2, 3, 4] }])
      chat.ask('Inspect')
      expect(chat.messages[2].content).to eq('[24,42]')
      expect(chat.messages[3].attachments.size).to eq(1)
    end
  end

  context 'with Interactions' do
    let(:model) { model_for(:gemini) }
    let(:chat) { RubyLLM.chat(model:, provider: :gemini).with_tools(computer) }

    def action(id, name, **arguments)
      { type: 'function_call', id:, name:, arguments:, signature: "signature_#{id}" }
    end

    def interactions(*steps)
      stub_turns('https://generativelanguage.googleapis.com/v1beta/interactions',
                 { object: 'interaction', model:, status: 'requires_action', steps: },
                 { object: 'interaction', model:, status: 'completed',
                   steps: [{ type: 'model_output', content: [{ type: 'text', text: 'Done' }] }] })
    end

    it 'scales each axis, keeps signed steps and answers each call with the URL and screenshot' do
      interactions(action('a', 'click', x: 500, y: 999, intent: 'Focus'),
                   action('b', 'type', text: 'Luna', press_enter: true), action('c', 'take_screenshot'))

      expect(chat.ask('Fill', with: driver.screenshot).content).to eq('Done')
      expect(driver.actions).to eq([[:click, { x: 640, y: 799, button: :left, count: 1, keys: [] }],
                                    [:type, { text: 'Luna' }], [:keypress, { keys: ['Enter'] }]])
      expect(requests.first['tools']).to eq([{ 'type' => 'computer_use', 'environment' => 'browser' }])
      expect(requests.last['store']).to be(false)
      input = requests.last['input']
      expect(input[1]).to include('name' => 'click', 'signature' => 'signature_a',
                                  'arguments' => { 'x' => 500, 'y' => 999, 'intent' => 'Focus' })
      results = input.last(3)
      expect(results.pluck('call_id')).to eq(%w[a b c])
      expect(results.pluck('name')).to eq(%w[click type take_screenshot])
      metadata = { 'type' => 'text', 'text' => JSON.generate(url: driver.url) }
      image = { 'type' => 'image', 'data' => 'c2NyZWVu', 'mime_type' => 'image/png' }
      expect(results.pluck('result')).to all(eq([metadata, image]))
    end

    it 'requires provider confirmation only for the flagged click despite a custom approval predicate' do
      reviewed = Class.new(described_class) do
        def requires_approval?(call) = call.name == 'navigate'
      end
      interactions(action('a', 'click', x: 0, y: 0, safety_decision: { decision: 'require_confirmation' }),
                   action('b', 'click', x: 500, y: 500))

      chat.with_tools(reviewed.new(driver)).ask('Fill the form')
      expect(chat).to be_waiting
      expect(driver.actions).to be_empty
      expect(requests.size).to eq(1)

      chat.approve(chat.pending_questions.first).complete
      expect(driver.actions.size).to eq(2)
      results = requests.last['input'].last(2)
      expect(JSON.parse(results.first['result'].first['text'])).to include('safety_acknowledgement' => true)
      expect(results.last['result'].first['text']).not_to include('safety_acknowledgement')
    end

    it 'requires a fresh decision and never acknowledges a declined action' do
      decision = { decision: 'require_confirmation', explanation: 'Confirm submission' }
      interactions(action('a', 'click', x: 0, y: 0, safety_decision: decision),
                   action('b', 'click', x: 500, y: 500, safety_decision: decision))
      chat.ask('Submit')
      expect(driver.actions).to be_empty

      question = chat.pending_questions.first
      expect { chat.approve(question, remember: true) }.to raise_error(ArgumentError, /cannot be remembered/)
      expect(question).not_to be_answered
      expect(chat.pending_questions.first.id).to eq(question.id)

      chat.approve(question).complete
      expect(chat).to be_waiting
      expect(driver.actions.size).to eq(1)
      chat.decline(chat.pending_questions.first).complete
      expect(driver.actions.size).to eq(1)
      results = requests.last['input'].last(2)
      expect(JSON.parse(results.first['result'].first['text'])).to include('safety_acknowledgement' => true)
      expect(results.last['result'].first['text']).not_to include('safety_acknowledgement')
    end

    it 'keeps a confirmation pending when an approval by ID tries to change the click' do
      interactions(action('a', 'click', x: 0, y: 0, safety_decision: { decision: 'require_confirmation' }))
      chat.ask('Submit')
      question = chat.pending_questions.first

      expect { chat.approve(question.id, arguments: { x: 1, y: 2 }) }.to raise_error(ArgumentError, /Computer actions/)
      expect(chat).to be_waiting
      chat.decline(question).complete
      expect(driver.actions).to be_empty
    end

    it 'rejects an earlier edit when a driver is connected after approval' do
      interactions(action('a', 'click', x: 0, y: 0))
      call = chat.ask_later('Inspect').generate.tool_calls.first
      chat.with_tools(nil).approve(call, arguments: { x: 1, y: 2 })

      expect { chat.with_tools(computer).run_tools }.to raise_error(ArgumentError, /Computer actions/)
      expect(driver.actions).to be_empty
    end

    it 'halts before performing a blocked action' do
      interactions(action('a', 'navigate', url: driver.url, safety_decision: { decision: 'blocked' }))
      expect { chat.ask('Inspect') }.to raise_error(RubyLLM::Error, /blocked/)
      expect(driver.actions).to be_empty
    end

    it 'rejects an explicit null safety decision before acting' do
      interactions(action('a', 'click', x: 500, y: 500, safety_decision: nil))
      expect { chat.ask('Click') }.to raise_error(RubyLLM::Error, /blocked/)
      expect(driver.actions).to be_empty
    end

    it 'does not press Enter or return a successful result after a rejected input' do
      allow(driver).to receive(:perform).with(:type, text: 'Luna').and_return(error: 'Input refused')
      interactions(action('a', 'type', text: 'Luna', press_enter: true))
      chat.ask('Fill')
      expect(requests.last['input'].last['result']).to eq([{ 'type' => 'text', 'text' => '{"error":"Input refused"}' }])
    end

    it 'scales click and scroll positions without scaling the scroll distance' do
      interactions(action('a', 'double_click', x: 250, y: 500), action('b', 'triple_click', x: 250, y: 500),
                   action('c', 'middle_click', x: 250, y: 500), action('d', 'right_click', x: 250, y: 500),
                   action('e', 'scroll', x: 250, y: 500, direction: 'up', magnitude_in_pixels: 75))
      chat.ask('Inspect')
      expect(driver.actions).to eq([
                                     [:click, { x: 320, y: 400, button: :left, count: 2, keys: [] }],
                                     [:click, { x: 320, y: 400, button: :left, count: 3, keys: [] }],
                                     [:click, { x: 320, y: 400, button: :middle, count: 1, keys: [] }],
                                     [:click, { x: 320, y: 400, button: :right, count: 1, keys: [] }],
                                     [:scroll, { x: 320, y: 400, delta_x: 0, delta_y: -75, keys: [] }]
                                   ])
    end

    it 'scrolls in pixels and rejects unknown directions' do
      interactions(action('a', 'scroll', x: 0, y: 0, direction: 'left'),
                   action('b', 'scroll', x: 0, y: 0, direction: 'down'),
                   action('c', 'scroll', x: 0, y: 0, direction: 'unknown'))
      expect { chat.ask('Scroll') }.to raise_error(RubyLLM::Error, /direction/)
      expect(driver.actions.map(&:last)).to eq([{ x: 0, y: 0, delta_x: -300, delta_y: 0, keys: [] },
                                                { x: 0, y: 0, delta_x: 0, delta_y: 300, keys: [] }])
    end

    it 'refuses ambiguous function names' do
      tool = Class.new(RubyLLM::Tool) { def self.tool_name = 'click' }
      expect { chat.with_tools(tool).render }.to raise_error(ArgumentError, /conflict.*click/)
    end

    it 'does not interpret unknown functions as driver operations' do
      interactions(action('a', 'other'))
      chat.ask('Inspect')
      expect(driver.actions).to be_empty
      expect(chat.messages[2].tool_error_message).to include('no tool named')
    end

    it 'does not run a pending action under a protocol without computer use' do
      interactions(action('a', 'click', x: 500, y: 500))
      chat.ask_later('Inspect').generate
      chat.with_model(model, provider: :gemini, protocol: :gemini).run_tools
      expect(driver.actions).to be_empty
      expect(chat.messages.last.tool_error_message).to include('no tool named')
    end

    it 'passes browser actions with pixel scroll distances, key events and scaled drag coordinates' do
      interactions(action('a', 'move', x: 250, y: 500), action('b', 'mouse_down', x: 250, y: 500),
                   action('c', 'mouse_up', x: 250, y: 500),
                   action('d', 'drag_and_drop', start_x: 250, start_y: 500, end_x: 750, end_y: 250),
                   action('e', 'scroll', x: 500, y: 250, direction: 'right', magnitude_in_pixels: 20),
                   action('f', 'press_key', key: 'Tab'), action('g', 'hotkey', keys: %w[ctrl a]),
                   action('h', 'key_down', key: 'Shift'), action('i', 'key_up', key: 'Shift'),
                   action('j', 'go_back'), action('k', 'go_forward'), action('l', 'navigate', url: driver.url),
                   action('m', 'wait'))
      chat.ask('Inspect')
      expect(driver.actions).to eq([
                                     [:move, { x: 320, y: 400, keys: [] }], [:mouse_down, { x: 320, y: 400 }],
                                     [:mouse_up, { x: 320, y: 400 }],
                                     [:drag, { path: [[320, 400], [960, 200]], keys: [] }],
                                     [:scroll, { x: 640, y: 200, delta_x: 20, delta_y: 0, keys: [] }],
                                     [:keypress, { keys: ['Tab'] }], [:keypress, { keys: %w[ctrl a] }],
                                     [:key_down, { key: 'Shift' }], [:key_up, { key: 'Shift' }],
                                     [:go_back, {}], [:go_forward, {}], [:navigate, { url: driver.url }],
                                     [:wait, { seconds: 1 }]
                                   ])
    end
  end
end
