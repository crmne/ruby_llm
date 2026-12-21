# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Anthropic::Chat do
  def call(id, name = 'run_tests')
    RubyLLM::Message.new(role: :assistant, content: '',
                         tool_calls: { id => RubyLLM::ToolCall.new(id:, name:, arguments: {}) })
  end

  def result(id, content, **)
    RubyLLM::Message.new(role: :tool, content:, tool_call_id: id, **)
  end

  it 'marks the first result of a background call as running' do
    rendered = described_class.render_messages([call('toolu_01'), result('toolu_01', 'Started job 12.',
                                                                         finish_reason: :background)])

    expect(rendered.last).to eq(role: 'user', content: [{ type: 'tool_result', tool_use_id: 'toolu_01',
                                                          content: [{ type: 'text', text: 'Started job 12.' }],
                                                          status: 'running' }])
  end

  it 'replays a running call as an ordinary result where results cannot come later' do
    protocol = RubyLLM::Protocols::Anthropic.allocate
    protocol.instance_variable_set(:@provider, instance_double(RubyLLM::Provider, slug: 'minimax'))

    rendered = protocol.send(:render_messages, [call('toolu_01'), result('toolu_01', 'Started job 12.',
                                                                         finish_reason: :background)])

    expect(rendered.last[:content].sole).to eq(type: 'tool_result', tool_use_id: 'toolu_01',
                                               content: [{ type: 'text', text: 'Started job 12.' }])
  end

  it 'puts a late result before the text of the message it arrived with' do
    rendered = described_class.render_messages(
      [call('toolu_01'), result('toolu_01', 'Started.', finish_reason: :background),
       RubyLLM::Message.new(role: :assistant, content: 'The tests are running.'),
       RubyLLM::Message.new(role: :user, content: 'How long?'), result('toolu_01', '227 passed')]
    )

    expect(rendered.last[:content].map { |block| block[:type] }).to eq(%w[tool_result text])
    expect(rendered.last[:content].first).to include(tool_use_id: 'toolu_01', content: [{ type: 'text',
                                                                                          text: '227 passed' }])
    expect(rendered.last[:content].first).not_to have_key(:status)
  end

  it 'puts a late result before every message of the person that came before it' do
    rendered = described_class.render_messages(
      [call('toolu_01'), result('toolu_01', 'Started.', finish_reason: :background),
       RubyLLM::Message.new(role: :assistant, content: 'The tests are running.'),
       RubyLLM::Message.new(role: :user, content: 'How long?'),
       RubyLLM::Message.new(role: :user, content: 'And which suite?'), result('toolu_01', '227 passed')]
    )

    expect(rendered.last[:content].map { |block| block[:type] }).to eq(%w[tool_result text text])
    expect(rendered.last[:content].drop(1).map { |block| block[:text] }).to eq(['How long?', 'And which suite?'])
  end

  it 'keeps a person message with an attachment apart from the one before it' do
    image = File.expand_path('../../../fixtures/ruby.png', __dir__)
    rendered = described_class.render_messages(
      [RubyLLM::Message.new(role: :user, content: 'First'),
       RubyLLM::Message.new(role: :user, content: 'Second', attachments: [image])]
    )

    expect(rendered.size).to eq(2)
  end

  it 'declares the wait tool for the chat wait tool' do
    wait = RubyLLM::Tools::Wait.new(running: -> { false }, waitable: -> { false }, arrived: ->(_) { false })

    expect(RubyLLM::Protocols::Anthropic::Tools.render_tools(wait: wait))
      .to eq([{ type: 'wait_20261101', name: 'wait' }])
  end

  it 'takes results later only on the hosts that serve async tools' do
    protocol = RubyLLM::Protocols::Anthropic.allocate
    { 'anthropic' => true, 'bedrock' => true, 'vertexai' => true, 'minimax' => false }.each do |slug, expected|
      protocol.instance_variable_set(:@provider, instance_double(RubyLLM::Provider, slug:))
      expect(protocol.background_tool_calls?).to be(expected)
    end
  end
end
