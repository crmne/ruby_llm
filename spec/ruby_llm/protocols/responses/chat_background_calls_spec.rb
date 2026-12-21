# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Responses::Chat do
  let(:protocol) { RubyLLM::Providers::OpenAI::Responses.allocate }

  let(:run_tests) do
    Class.new(RubyLLM::Tool) do
      background
      description 'Runs the test suite'
      define_method(:name) { 'run_tests' }
    end
  end

  def call(id)
    RubyLLM::Message.new(role: :assistant, content: '',
                         tool_calls: { id => RubyLLM::ToolCall.new(id:, name: 'run_tests', arguments: {}) })
  end

  it 'declares a background tool as async' do
    tools = RubyLLM::Protocols::Responses::Tools
    expect(tools.render_tools({ run_tests: run_tests.new }, background: true).sole).to include(async: true)
    expect(tools.render_tools({ run_tests: run_tests.new }).sole).not_to have_key(:async)
  end

  it 'declares a background tool in a namespace as async' do
    namespaced = Class.new(run_tests) { namespace 'ci' }

    group = RubyLLM::Protocols::Responses::Tools.render_tools({ run_tests: namespaced.new }, background: true).sole

    expect(group[:tools].sole).to include(async: true)
  end

  it 'replays a running call as an ordinary call and result where results cannot come later' do
    input = RubyLLM::Protocols::Responses.allocate.send(:render_conversation, [
                                                          call('call_1'),
                                                          RubyLLM::Message.new(role: :tool, content: 'Started.',
                                                                               tool_call_id: 'call_1',
                                                                               finish_reason: :background)
                                                        ])

    expect(input.map { |item| item[:type] }).to eq(%w[function_call function_call_output])
    expect(input.first).not_to have_key(:async)
  end

  it 'replays a background call as async, without the result that says it runs, and its result later' do
    input = protocol.send(:render_conversation, [
                            RubyLLM::Message.new(role: :user, content: 'Run the tests'),
                            call('call_1'),
                            RubyLLM::Message.new(role: :tool, content: 'Started.', tool_call_id: 'call_1',
                                                 finish_reason: :background),
                            RubyLLM::Message.new(role: :assistant, content: 'The tests are running.'),
                            RubyLLM::Message.new(role: :tool, content: '227 passed', tool_call_id: 'call_1')
                          ])

    expect(input.map { |item| item[:type] || item[:role] }).to eq(%w[user function_call assistant
                                                                     function_call_output])
    expect(input[1]).to include(call_id: 'call_1', async: true)
    expect(input.values_at(0, 2, 3)).to all(satisfy { |item| !item.key?(:async) })
    expect(input.last).to include(call_id: 'call_1', output: '227 passed')
  end

  it 'leaves the other calls as they are' do
    input = protocol.send(:render_conversation, [
                            call('call_1'),
                            RubyLLM::Message.new(role: :tool, content: 'Started.', tool_call_id: 'call_1',
                                                 finish_reason: :background),
                            call('call_2'),
                            RubyLLM::Message.new(role: :tool, content: 'found', tool_call_id: 'call_2')
                          ])

    expect(input.select { |item| item[:type] == 'function_call' }.map { |item| item[:async] }).to eq([true, nil])
  end

  it 'marks a background call replayed from its raw output items as async' do
    raw = [{ 'type' => 'function_call', 'call_id' => 'call_1', 'name' => 'run_tests', 'arguments' => '{}' }]
    replayed = RubyLLM::Message.new(role: :assistant, content: '', raw_content: raw,
                                    tool_calls: call('call_1').tool_calls)

    input = protocol.send(:render_conversation, [
                            replayed,
                            RubyLLM::Message.new(role: :tool, content: 'Started.', tool_call_id: 'call_1',
                                                 finish_reason: :background)
                          ])

    expect(input.sole).to include('type' => 'function_call', 'call_id' => 'call_1', 'async' => true)
  end

  it 'takes results later on OpenAI only' do
    expect(RubyLLM::Providers::OpenAI::Responses.allocate.background_tool_calls?).to be(true)
    expect(RubyLLM::Protocols::Responses.allocate.background_tool_calls?).to be(false)
  end
end
