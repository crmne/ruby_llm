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
  end
end
