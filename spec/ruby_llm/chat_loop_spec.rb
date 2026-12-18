# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  class EchoTool < RubyLLM::Tool # rubocop:disable Lint/ConstantDefinitionInBlock,RSpec/LeakyConstantDeclaration
    description 'Echoes the given text'
    parameter :text, description: 'Text to echo'

    def execute(text:)
      text
    end
  end

  let(:chat) { described_class.new(model: model_for(:anthropic)).with_tools(EchoTool) }
  let(:answer_message) do
    RubyLLM::Message.new(
      role: :assistant, content: 'hello', model: model_for(:anthropic), input_tokens: 1, output_tokens: 1
    )
  end

  def tool_call_message(name: 'echo')
    RubyLLM::Message.new(
      role: :assistant,
      content: '',
      tool_calls: { 'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: name, arguments: { 'text' => 'hello' }) }
    )
  end

  def multi_tool_call_message
    RubyLLM::Message.new(
      role: :assistant,
      content: '',
      tool_calls: {
        'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'echo', arguments: { 'text' => 'first' }),
        'call_2' => RubyLLM::ToolCall.new(id: 'call_2', name: 'echo', arguments: { 'text' => 'second' })
      }
    )
  end

  def tool_result_message(tool_call_id, content)
    RubyLLM::Message.new(role: :tool, content: content, tool_call_id: tool_call_id)
  end

  describe 'a blank assistant message' do
    let(:blank_answer) { RubyLLM::Message.new(role: :assistant, content: '', finish_reason: :stop) }

    before do
      chat.add_message(role: :user, content: 'Echo')
      chat.add_message(tool_call_message)
      chat.add_message(tool_result_message('call_1', 'hello'))
    end

    it 'counts as a placeholder when a process died before the provider answered' do
      allow(chat.provider).to receive(:complete).and_return(answer_message)
      chat.add_message(role: :assistant, content: '')

      expect(chat).not_to be_complete
      expect(chat.complete.content).to eq('hello')
      expect(chat.provider).to have_received(:complete).once
    end

    it 'counts as the answer once the provider finished it' do
      allow(chat.provider).to receive(:complete)
      chat.add_message(blank_answer)

      expect(chat).to be_complete
    end

    it 'stops the loop when the provider itself returns one' do
      allow(chat.provider).to receive(:complete).and_return(RubyLLM::Message.new(role: :assistant, content: ''))

      chat.complete

      expect(chat.provider).to have_received(:complete).once
    end
  end

  describe '#ask_later' do
    it 'refuses attachments for an MCP prompt' do
      prompt = RubyLLM::MCP::Prompt.allocate

      expect { chat.ask_later(prompt, with: 'notes.txt') }.to raise_error(ArgumentError, /no attachments/)
    end

    it 'treats an empty attachment list as none for an MCP prompt' do
      expect { chat.raise_if_prompt_attachments!(RubyLLM::MCP::Prompt.allocate, []) }.not_to raise_error
    end

    it 'stages the question without asking the model' do
      allow(chat.provider).to receive(:complete)

      chat.ask_later('Echo "hello" back to me.')

      expect(chat.provider).not_to have_received(:complete)
      expect(chat).not_to be_complete
      expect(chat.messages.last.role).to eq(:user)
    end
  end

  describe '#say' do
    it 'answers through #ask' do
      allow(chat).to receive(:ask) do |*, &block|
        block.call(:chunk)
        answer_message
      end
      chunks = []

      expect(chat.say('Echo', with: 'notes.txt') { |chunk| chunks << chunk }).to eq(answer_message)
      expect(chat).to have_received(:ask).with('Echo', with: 'notes.txt')
      expect(chunks).to eq([:chunk])
    end
  end

  describe '#complete?' do
    it 'walks the agentic-loop state machine' do
      expect(chat).to be_complete # nothing staged yet

      chat.ask_later('Echo "hello" back to me.')
      expect(chat).not_to be_complete # model owes a response

      chat.add_message tool_call_message
      expect(chat).not_to be_complete # tools owe results

      chat.run_tools
      expect(chat).not_to be_complete # model owes a response again

      chat.add_completion answer_message
      expect(chat).to be_complete # answered, no tools
    end

    it 'is not complete while a tool round is partially answered' do
      chat.ask_later('Echo twice.')
      chat.add_message multi_tool_call_message
      chat.add_message tool_result_message('call_1', 'first')

      expect(chat).not_to be_complete
    end

    it 'is complete on a chat with only instructions' do
      expect(chat.with_instructions('Be terse.')).to be_complete
    end

    it 'ignores trailing instructions when deciding whether the model owes a response' do
      chat.ask_later('Echo "hello" back to me.')
      chat.with_instructions('Be terse.')

      expect(chat).not_to be_complete
    end
  end

  describe '#cancel' do
    it 'marks the chat for one-shot cancellation' do
      expect(chat.cancel).to be(chat)
      expect(chat).to be_cancelled
    end

    it 'raises before the next model request and clears the cancellation flag' do
      allow(chat.provider).to receive(:complete)
      chat.ask_later('Echo "hello" back to me.')
      chat.cancel

      expect { chat.step }.to raise_error(RubyLLM::CancelledError, 'Chat generation cancelled')
      expect(chat).not_to be_cancelled
      expect(chat.provider).not_to have_received(:complete)
    end

    it 'raises while streaming when the block cancels the chat' do
      allow(chat.provider).to receive(:complete) do |_messages, **_kwargs, &block|
        block.call(RubyLLM::Chunk.new(role: :assistant, content: 'one'))
        block.call(RubyLLM::Chunk.new(role: :assistant, content: 'two'))
        answer_message
      end

      chat.ask_later('Count slowly.')
      chunks = []

      expect do
        chat.complete do |chunk|
          chunks << chunk.content
          chat.cancel
        end
      end.to raise_error(RubyLLM::CancelledError, 'Chat generation cancelled')

      expect(chunks).to eq(['one'])
      expect(chat).not_to be_cancelled
      expect(chat.messages.map(&:role)).to eq(%i[user assistant])
      expect(chat.messages.last).to be_cancelled
    end

    it 'raises before appending a non-streaming response when cancelled during the request' do
      allow(chat.provider).to receive(:complete) do |_messages, **|
        chat.cancel
        answer_message
      end

      chat.ask_later('Echo "hello" back to me.')

      expect { chat.generate }.to raise_error(RubyLLM::CancelledError, 'Chat generation cancelled')
      expect(chat).not_to be_cancelled
      expect(chat.messages.map(&:role)).to eq([:user])
      expect(chat.cost.total).to be_positive
    end

    it 'raises before executing pending tool calls and closes them as unfinished' do
      allow(chat.provider).to receive(:complete)
      chat.ask_later('Echo "hello" back to me.')
      chat.add_message tool_call_message
      chat.cancel

      expect { chat.run_tools }.to raise_error(RubyLLM::CancelledError, 'Chat generation cancelled')
      expect(chat.messages.last.tool_call_id).to eq('call_1')
      expect(chat.messages.last.content).to include('did not finish')
    end

    context 'when a tool cancels the chat' do
      let(:runs) { Concurrent::Array.new }
      let(:cancelling_tool) do
        ran = runs
        owner = -> { chat }
        Class.new(RubyLLM::Tool) do
          define_singleton_method(:tool_name) { 'stop' }
          define_method(:execute) do
            ran << :stop
            owner.call.cancel
            'stopped'
          end
        end
      end

      def stop_call(*ids)
        calls = ids.to_h { |id| [id, RubyLLM::ToolCall.new(id:, name: 'stop', arguments: {})] }
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: calls)
      end

      def results
        chat.messages.select(&:tool_result?).map(&:content)
      end

      before { chat.with_tools(cancelling_tool) }

      it 'keeps the result of a tool that returned, so it never runs twice' do
        allow(chat.provider).to receive(:complete).and_return(stop_call('call_1'), answer_message)

        expect { chat.ask('Go') }.to raise_error(RubyLLM::CancelledError)
        chat.ask('Never mind')

        expect(runs).to eq([:stop])
        expect(results).to eq(['stopped'])
      end

      it 'closes the calls that never started, so the next ask goes on' do
        allow(chat.provider).to receive(:complete).and_return(stop_call('call_1', 'call_2'), answer_message)

        expect { chat.ask('Go') }.to raise_error(RubyLLM::CancelledError)

        expect(chat).not_to be_waiting
        expect(chat.ask('Never mind').content).to eq('hello')
        expect(runs).to eq([:stop])
        expect(results.first).to eq('stopped')
        expect(results.last).to include('did not finish')
      end

      it 'raises from run_tools when the last tool cancels the chat' do
        chat.ask_later('Go')
        chat.add_message stop_call('call_1')

        expect { chat.run_tools }.to raise_error(RubyLLM::CancelledError)
        expect(chat).not_to be_cancelled
        expect(results).to eq(['stopped'])
      end

      it 'keeps the results of tools running concurrently' do
        chat.with_tool_options(concurrency: :threads)
        allow(chat.provider).to receive(:complete).and_return(stop_call('call_1', 'call_2'), answer_message)

        begin
          chat.ask('Go')
        rescue RubyLLM::CancelledError
          nil
        end
        chat.ask('Never mind')

        expect(runs.size).to eq(results.count('stopped'))
        expect(results.size).to eq(2)
      end
    end

    it 'closes a call another tool round left waiting for approval' do
      gated = Class.new(RubyLLM::Tool) do
        requires_approval
        define_singleton_method(:tool_name) { 'gated' }
        define_method(:execute) { 'ran' }
      end
      chat.with_tools(gated)
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'gated', arguments: {})
      chat.add_message(role: :user, content: 'Go')
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { 'call_1' => call }))
      chat.cancel

      expect { chat.step }.to raise_error(RubyLLM::CancelledError)

      expect(chat.pending_questions.select(&:approval?)).to be_empty
    end

    context 'with a pending call when the cancel arrives' do
      before do
        chat.add_message(role: :user, content: 'Go')
        chat.add_message(tool_call_message)
        chat.cancel
      end

      it 'announces and records the closing message like any other' do
        events = []
        chat.before_message { events << :before }
        chat.after_message { |message| events << message.role }

        expect { chat.step }.to raise_error(RubyLLM::CancelledError)

        expect(events).to eq(%i[before tool])
      end

      it 'clears the input the call was waiting on' do
        recorded = []
        state = RubyLLM::Chat::ToolCallState.new
        allow(state).to receive(:input).and_return('requests' => [])
        allow(state).to receive(:record_input) { |_tool_call, input| recorded << input }
        chat.tool_call_state = state

        expect { chat.step }.to raise_error(RubyLLM::CancelledError)

        expect(recorded).to eq([nil])
      end

      it 'leaves a call another process is running' do
        state = RubyLLM::Chat::ToolCallState.new
        allow(state).to receive(:running_elsewhere?).and_return(true)
        chat.tool_call_state = state

        expect { chat.step }.to raise_error(RubyLLM::CancelledError)

        expect(chat.messages.last).to be_tool_call
      end
    end

    it 'drops a cancel that arrives after the last checkpoint' do
      allow(chat.provider).to receive(:complete).and_return(answer_message)
      chat.after_message { chat.cancel }

      expect(chat.ask('First').content).to eq('hello')
      expect(chat).not_to be_cancelled
    end

    it 'reuses the chat after streaming cancellation, keeping the partial assistant message' do
      attempts = 0
      allow(chat.provider).to receive(:complete) do |_messages, **_options, &block|
        attempts += 1
        block.call(RubyLLM::Chunk.new(role: :assistant, content: 'partial')) if attempts == 1
        answer_message
      end

      expect { chat.ask('First') { chat.cancel } }.to raise_error(RubyLLM::CancelledError)
      expect(chat.ask('Second').content).to eq('hello')
      expect(chat.messages.map(&:role)).to eq(%i[user assistant user assistant])
      expect(chat.messages.second.content).to eq('partial')
      expect(attempts).to eq(2)
      expect(chat).not_to be_cancelled
    end
  end

  describe '#generate' do
    it 'calls the model once and appends the response' do
      allow(chat.provider).to receive(:complete).and_return(answer_message)
      chat.ask_later('Echo "hello" back to me.')

      result = chat.generate

      expect(result).to be(answer_message)
      expect(chat.messages.last).to be(answer_message)
      expect(chat.provider).to have_received(:complete).once
    end
  end

  describe '#run_tools' do
    it 'executes pending tool calls without asking the model, and returns self' do
      allow(chat.provider).to receive(:complete)
      chat.ask_later('Echo "hello" back to me.')
      chat.add_message tool_call_message

      expect(chat.run_tools).to be(chat)
      expect(chat.provider).not_to have_received(:complete)
      expect(chat.messages.last.role).to eq(:tool)
      expect(chat.messages.last.content).to eq('hello')
    end

    it 'does nothing when no tool calls are pending' do
      chat.ask_later('Echo "hello" back to me.')

      expect { chat.run_tools }.not_to(change { chat.messages.size })
    end

    it 'executes only the tool calls that have no results yet' do
      allow(chat.provider).to receive(:complete)
      chat.ask_later('Echo twice.')
      chat.add_message multi_tool_call_message
      chat.add_message tool_result_message('call_1', 'first')

      chat.run_tools

      results = chat.messages.select(&:tool_result?)
      expect(results.map(&:tool_call_id)).to eq(%w[call_1 call_2])
      expect(results.last.content).to eq('second')
    end

    it 'does nothing when every tool call in the round is answered' do
      chat.ask_later('Echo twice.')
      chat.add_message multi_tool_call_message
      chat.add_message tool_result_message('call_1', 'first')
      chat.add_message tool_result_message('call_2', 'second')

      expect { chat.run_tools }.not_to(change { chat.messages.size })
    end

    it 'passes the executing ToolCall to tools that declare tool_call:' do
      stub_const('AttributedEchoTool', Class.new(RubyLLM::Tool) do
        description 'Echoes the given text'
        parameter :text, description: 'Text to echo'

        def execute(text:, tool_call: nil)
          "#{text} via #{tool_call.id}"
        end
      end)
      chat = described_class.new(model: model_for(:anthropic)).with_tools(AttributedEchoTool)
      chat.ask_later('Echo "hello" back to me.')
      chat.add_message tool_call_message(name: 'attributed_echo')

      chat.run_tools

      expect(chat.messages.last.content).to eq('hello via call_1')
    end
  end

  describe '#step' do
    it 'generates when the model owes a response' do
      allow(chat.provider).to receive(:complete).and_return(answer_message)
      chat.ask_later('Echo "hello" back to me.')

      expect(chat.step).to be(answer_message)
    end

    it 'runs tools when the model asked for them' do
      allow(chat.provider).to receive(:complete)
      chat.ask_later('Echo "hello" back to me.')
      chat.add_message tool_call_message

      chat.step

      expect(chat.provider).not_to have_received(:complete)
      expect(chat.messages.last.role).to eq(:tool)
    end

    it 'returns nil once the conversation is complete' do
      chat.ask_later('Echo "hello" back to me.')
      chat.add_completion answer_message

      expect(chat.step).to be_nil
    end

    it 'finishes an interrupted tool round before generating' do
      allow(chat.provider).to receive(:complete)
      chat.ask_later('Echo twice.')
      chat.add_message multi_tool_call_message
      chat.add_message tool_result_message('call_1', 'first')

      chat.step

      expect(chat.provider).not_to have_received(:complete)
      expect(chat.messages.count(&:tool_result?)).to eq(2)
    end

    it 'generates once every tool call in the round is answered' do
      allow(chat.provider).to receive(:complete).and_return(answer_message)
      chat.ask_later('Echo twice.')
      chat.add_message multi_tool_call_message
      chat.add_message tool_result_message('call_1', 'first')
      chat.add_message tool_result_message('call_2', 'second')

      expect(chat.step).to be(answer_message)
    end
  end

  describe '#complete' do
    it 'resumes a chat whose last message is an unanswered tool call' do
      allow(chat.provider).to receive(:complete).and_return(answer_message)
      chat.ask_later('Echo "hello" back to me.')
      chat.add_message tool_call_message

      response = chat.complete

      expect(response.content).to eq('hello')
      expect(chat.messages.map(&:role)).to eq(%i[user assistant tool assistant])
      expect(chat.provider).to have_received(:complete).once
    end

    it 'resumes a chat interrupted between tool executions' do
      allow(chat.provider).to receive(:complete).and_return(answer_message)
      chat.ask_later('Echo twice.')
      chat.add_message multi_tool_call_message
      chat.add_message tool_result_message('call_1', 'first')

      response = chat.complete

      expect(response).to be(answer_message)
      expect(chat.messages.map(&:role)).to eq(%i[user assistant tool tool assistant])
      expect(chat.provider).to have_received(:complete).once
    end

    it 'is a no-op on an already-complete chat' do
      allow(chat.provider).to receive(:complete)
      chat.ask_later('Echo "hello" back to me.')
      chat.add_completion answer_message

      expect(chat.complete).to be(answer_message)
      expect(chat.provider).not_to have_received(:complete)
    end
  end

  describe '#add_completion' do
    it 'appends the response and runs message callbacks' do
      received = []
      response = answer_message
      chat.before_message { received << :before }
      chat.after_message { |message| received << message.content }
      chat.ask_later('Echo "hello" back to me.')

      chat.add_completion response

      expect(chat.messages.last).to be(response)
      expect(received).to eq([:before, 'hello'])
    end

    it 'parses JSON content when the chat has a schema' do
      chat.with_schema({ type: 'object', properties: { answer: { type: 'string' } } })
      message = RubyLLM::Message.new(role: :assistant, content: '{"answer":"hello"}')

      chat.add_completion message

      # Content stays the raw JSON string; parsing lives in Message#parsed
      expect(message.content).to eq('{"answer":"hello"}')
      expect(message.parsed).to eq('answer' => 'hello')
    end
  end
end
