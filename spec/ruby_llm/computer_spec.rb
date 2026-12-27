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

  it 'rejects a missing screenshot' do
    allow(driver).to receive(:screenshot).and_return(nil)
    expect { computer.screenshot }.to raise_error(RubyLLM::Error, /image attachment/)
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
      expect(driver.actions).to be_empty
      chat.approve(chat.pending_questions.first).complete
      expect(driver.actions.size).to eq(1)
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
end
