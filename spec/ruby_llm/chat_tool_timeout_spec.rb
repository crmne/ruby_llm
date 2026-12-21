# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:chat) { described_class.new(model: model_for(:anthropic)) }
  let(:finished) { Queue.new }

  def slow_tool(seconds = 5, name: 'lookup', &)
    done = finished
    Class.new(RubyLLM::Tool) do
      define_singleton_method(:tool_name) { name }
      define_method(:execute) do
        sleep seconds
        'found'
      ensure
        done << name
      end
      class_eval(&) if block_given?
    end
  end

  def quick_tool(name: 'quick')
    Class.new(RubyLLM::Tool) do
      define_singleton_method(:tool_name) { name }
      define_method(:execute) { 'quick' }
    end
  end

  def calls(*names)
    tool_calls = names.each_with_index.to_h do |name, index|
      ["call_#{index}", RubyLLM::ToolCall.new(id: "call_#{index}", name:, arguments: {})]
    end
    RubyLLM::Message.new(role: :assistant, content: '', tool_calls:)
  end

  def answer
    RubyLLM::Message.new(role: :assistant, content: 'done', input_tokens: 1, output_tokens: 1)
  end

  def run(*names)
    allow(chat.provider).to receive(:complete).and_return(calls(*names), answer)
    chat.ask('Go')
  end

  def results
    chat.messages.select(&:tool_result?).map(&:content)
  end

  def timed_out(name, seconds)
    { error: "The #{name} call ran past its #{seconds}-second timeout and was stopped. " \
             'The call may have partly run, so check before trying it again.' }.to_json
  end

  describe 'Tool.timeout' do
    it 'is unset by default' do
      expect(slow_tool.timeout).to be_nil
      expect(slow_tool.new.timeout).to be_nil
    end

    it 'keeps seconds or false' do
      expect(slow_tool { timeout 0.5 }.timeout).to eq(0.5)
      expect(slow_tool { timeout false }.timeout).to be(false)
    end

    it 'is inherited' do
      expect(Class.new(slow_tool { timeout 3 }).timeout).to eq(3)
    end

    [0, -1, Float::INFINITY, '10', true, nil].each do |value|
      it "refuses #{value.inspect}" do
        expect { slow_tool { timeout value } }
          .to raise_error(ArgumentError, 'timeout takes a positive number of seconds or false')
      end
    end

    it 'stops the call and tells the model' do
      chat.with_tools(slow_tool { timeout 0.1 })

      expect(run('lookup').content).to eq('done')
      expect(results).to eq([timed_out('lookup', 0.1)])
    end

    it 'runs the tool to its end when it finishes in time' do
      chat.with_tools(slow_tool(0) { timeout 5 })

      run('lookup')

      expect(results).to eq(['found'])
    end

    it 'runs the tool ensure blocks' do
      chat.with_tools(slow_tool { timeout 0.1 })

      run('lookup')

      expect(finished.pop(timeout: 1)).to eq('lookup')
    end

    it 'takes the result of a rescue_from handler for ToolTimeoutError' do
      chat.with_tools(slow_tool do
        timeout 0.1
        rescue_from(RubyLLM::ToolTimeoutError) { |error| "Too slow: #{error.message[0, 13]}" }
      end)

      run('lookup')

      expect(results).to eq(['Too slow: The lookup ca'])
    end

    it 'reaches a handler for StandardError' do
      chat.with_tools(slow_tool do
        timeout 0.1
        rescue_from(StandardError) { |error| error.class.name }
      end)

      run('lookup')

      expect(results).to eq(['RubyLLM::ToolTimeoutError'])
    end

    it "lets the tool's own rescue answer, as for a cancelled chat" do
      tool = Class.new(RubyLLM::Tool) do
        define_singleton_method(:tool_name) { 'lookup' }
        timeout 0.1
        define_method(:execute) do
          sleep 5
        rescue StandardError => e
          "gave up: #{e.class.ancestors.include?(RubyLLM::CancelledError)}"
        end
      end
      chat.with_tools(tool)

      run('lookup')

      expect(results).to eq(['gave up: true'])
    end
  end

  describe 'a call nested in a timed call' do
    let(:inner) { described_class.new(model: model_for(:anthropic)) }

    def outer_tool(inner_chat, *names)
      allow(inner_chat.provider).to receive(:complete).and_return(calls(*names), answer)
      Class.new(RubyLLM::Tool) do
        define_singleton_method(:tool_name) { 'outer' }
        timeout 0.2
        define_method(:execute) { inner_chat.ask('Inner').content }
      end
    end

    it "lets the outer call's expiry through the inner call's timeout" do
      inner.with_tools(slow_tool { timeout 5 })
      chat.with_tools(outer_tool(inner, 'lookup'))

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      run('outer')

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
      expect(results).to eq([timed_out('outer', 0.2)])
    end

    it 'stops the threads the inner chat runs its tools on' do
      inner.with_tools(slow_tool, slow_tool(name: 'other')).with_tool_options(concurrency: :threads)
      chat.with_tools(outer_tool(inner, 'lookup', 'other'))

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      run('outer')

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
      expect(results).to eq([timed_out('outer', 0.2)])
    end

    it 'stops the fibers the inner chat runs its tools on' do
      inner.with_tools(slow_tool, slow_tool(name: 'other')).with_tool_options(concurrency: :fibers)
      chat.with_tools(outer_tool(inner, 'lookup', 'other'))

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      in_reactor { run('outer') }

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
      expect(results).to eq([timed_out('outer', 0.2)])
    end
  end

  it "times out a tool's own task when resuming it runs too long" do
    tool = Class.new(RubyLLM::Tool) do
      define_singleton_method(:tool_name) { 'lookup' }
      timeout 0.1
      define_method(:execute) { RubyLLM::Task.new(status: :working) }
      define_method(:resume) do |_task, **|
        sleep 5
        'found'
      end
    end
    chat.with_tools(tool)
    run('lookup')

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    chat.complete

    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
    expect(results).to eq([timed_out('lookup', 0.1)])
  end

  describe 'with_tool_options(timeout:)' do
    it 'is off by default and keeps the timeout beside the other options' do
      expect(chat.tool_options[:timeout]).to be_nil
      expect(chat.with_tool_options(timeout: 30, rounds: 5)).to be(chat)
      expect(chat.tool_options).to include(timeout: 30, rounds: 5)
    end

    it 'resets with nil' do
      expect(chat.with_tool_options(timeout: 30).with_tool_options(timeout: nil).tool_options[:timeout]).to be_nil
    end

    [0, -2, Float::NAN, '30', false].each do |value|
      it "refuses #{value.inspect}" do
        expect { chat.with_tool_options(timeout: value) }
          .to raise_error(ArgumentError,
                          "Invalid timeout value: #{value.inspect}. Valid values are positive numbers of seconds")
      end
    end

    it 'times out tools without their own timeout' do
      chat.with_tools(slow_tool, quick_tool).with_tool_options(timeout: 0.1)

      run('lookup', 'quick')

      expect(results).to eq([timed_out('lookup', 0.1), 'quick'])
    end

    it "gives way to the tool's own timeout" do
      chat.with_tools(slow_tool(0.3) { timeout 1 }).with_tool_options(timeout: 0.1)

      run('lookup')

      expect(results).to eq(['found'])
    end

    it 'leaves a tool with timeout false alone' do
      chat.with_tools(slow_tool(0.3) { timeout false }).with_tool_options(timeout: 0.1)

      run('lookup')

      expect(results).to eq(['found'])
    end

    it 'times out each call on its own thread' do
      chat.with_tools(slow_tool, slow_tool(0, name: 'fast')).with_tool_options(timeout: 0.2, concurrency: :threads)

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      run('lookup', 'fast')

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
      expect(results).to contain_exactly(timed_out('lookup', 0.2), 'found')
    end

    it 'times out each call on its own fiber' do
      needs_async
      chat.with_tools(slow_tool, slow_tool(0, name: 'fast')).with_tool_options(timeout: 0.2, concurrency: :fibers)

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      run('lookup', 'fast')

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
      expect(results).to contain_exactly(timed_out('lookup', 0.2), 'found')
    end

    it 'takes timeout through the agent macro' do
      tool = slow_tool
      model_id = model_for(:anthropic)
      agent = Class.new(RubyLLM::Agent) do
        model model_id
        tools tool
        tool_options timeout: 0.1
      end.new
      allow(agent.chat.provider).to receive(:complete).and_return(calls('lookup'), answer)

      agent.ask('Go')

      expect(agent.messages.select(&:tool_result?).map(&:content)).to eq([timed_out('lookup', 0.1)])
    end
  end
end
