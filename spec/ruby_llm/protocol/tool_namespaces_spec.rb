# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocol::ToolNamespaces do
  include_context 'with configured RubyLLM'

  def call(namespace)
    RubyLLM::ToolCall.new(name: 'screenshot', namespace:)
  end

  it 'runs every call on its own unless the protocol orders a namespace' do
    protocol = RubyLLM::Protocols::Responses.new(RubyLLM::Providers::OpenAI.new(RubyLLM.config))

    expect(protocol.skipped_tool_call_error(call('crm'))).to be_nil
    expect(protocol.skipped_tool_call_error(call(nil))).to be_nil
  end

  it 'orders computer actions on Responses and lets the closing screenshot run after a failure' do
    protocol = RubyLLM::Protocols::Responses.new(RubyLLM::Providers::OpenAI.new(RubyLLM.config))
    action = RubyLLM::ToolCall.new(name: 'click', namespace: 'computer', provider_call_id: 'call_002/0')
    closing = RubyLLM::ToolCall.new(name: 'screenshot', namespace: 'computer', provider_call_id: 'call_002')

    expect(protocol.skipped_tool_call_error(action))
      .to eq('Not executed: an earlier computer action in this turn failed.')
    native = RubyLLM::Message.new(role: :assistant, content: '', tool_calls: [action, closing],
                                  raw_content: [{ 'type' => 'computer_call', 'call_id' => 'call_002' }])
    foreign = RubyLLM::Message.new(role: :assistant, content: '', tool_calls: [action, closing])

    expect(protocol.closes_tool_sequence?(action, native)).to be(false)
    expect(protocol.closes_tool_sequence?(closing, native)).to be(true)
    expect(protocol.closes_tool_sequence?(closing, foreign)).to be(false)
    expect(RubyLLM::Protocol.new(RubyLLM::Providers::OpenAI.new(RubyLLM.config))
      .closes_tool_sequence?(closing, native)).to be(false)
  end

  it "answers a skipped Anthropic toolset call with that toolset's halt text" do
    protocol = RubyLLM::Protocols::Anthropic.new(RubyLLM::Providers::Anthropic.new(RubyLLM.config))

    expect(protocol.skipped_tool_call_error(call('computer')))
      .to eq('Not executed: an earlier computer action in this turn failed.')
    expect(protocol.skipped_tool_call_error(call('browser')))
      .to eq('Not executed: an earlier action in this turn failed.')
    expect(protocol.skipped_tool_call_error(call(nil))).to be_nil
  end

  it 'leaves a forced namespaced choice to a protocol that can name one' do
    protocol_class = Class.new(RubyLLM::Protocol) do
      def native_tool_namespace?(_namespace) = true
      def render_payload(_messages, tool_prefs:, **) = { tool_choice: tool_prefs[:choice] }
    end
    tool = Class.new(RubyLLM::Tool) { namespace 'crm' }.new
    protocol = protocol_class.new(RubyLLM::Providers::OpenAI.new(RubyLLM.config))

    payload = protocol.render([], tools: { crm_lookup: tool }, temperature: nil,
                                  tool_prefs: { choice: :crm_lookup })

    expect(payload[:tool_choice]).to eq(:crm_lookup)
  end
end
