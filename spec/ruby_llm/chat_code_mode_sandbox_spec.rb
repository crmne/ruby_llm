# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  before { skip 'mxc cannot start a sandbox on this machine' unless SandboxBackend.supported? }

  let(:stock) do
    Class.new(RubyLLM::Tool) do
      def self.name = 'Stock'
      description 'Returns the units of a SKU'
      parameter :sku
      def execute(sku:) = { units: sku.size }
    end
  end

  it 'lets a program with no network call tools, and nothing else' do
    chat = RubyLLM.context { |config| config.sandbox = MXC::Sandbox }.chat(model: model_for(:gemini), provider: :gemini)
    chat.with_tools(stock).with_code_execution(tools: true, languages: [:ruby])
    code = <<~RUBY
      require 'socket'
      puts tools.stock(sku: 'abc')['units']
      begin
        TCPSocket.new('1.1.1.1', 443)
      rescue SystemCallError
        puts 'offline'
      end
    RUBY
    call = RubyLLM::ToolCall.new(id: 'call_1', name: 'run_code', arguments: { 'code' => code })
    chat.add_message(role: :user, content: 'Go')
    chat.add_message(role: :assistant, content: '', tool_calls: { 'call_1' => call })
    chat.run_tools

    expect(JSON.parse(chat.messages.last.content)).to include('exit_code' => 0, 'stdout' => "3\noffline\n")
  end
end
