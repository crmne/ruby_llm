# frozen_string_literal: true

require 'rails_helper'
require 'socket'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  around do |example|
    WebMock.disable!
    example.run
  ensure
    WebMock.enable!
    server.close
    sockets.each(&:close)
  end

  let(:server) { TCPServer.new('127.0.0.1', 0) }
  let(:context) do
    port = server.addr[1]
    RubyLLM.context do |config|
      config.openai_api_base = "http://127.0.0.1:#{port}/v1"
      config.request_timeout = 60
      config.max_retries = 0
    end
  end
  let(:requests) { Queue.new }
  let(:closed) { Queue.new }

  def accept_request
    socket = server.accept
    sockets << socket
    head = socket.gets("\r\n\r\n")
    socket.read(head[/^content-length: (\d+)/i, 1].to_i)
    socket
  end

  # Reads each request, answers with +reply+, then says nothing more until
  # the client hangs up.
  def stay_silent(reply = '')
    Thread.new do
      loop do
        socket = accept_request
        requests << true
        socket.write("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n#{reply}") unless reply.empty?
        Thread.new { socket.read }.tap { |reader| reader.report_on_exception = false }.join
        closed << true
      end
    rescue IOError, SystemCallError
      nil
    end
  end

  def answer(body)
    Thread.new do
      socket = accept_request
      json = body.to_json
      socket.write("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" \
                   "content-length: #{json.bytesize}\r\n\r\n#{json}")
    end
  end

  def cancel_once_requested
    Thread.new do
      requests.pop
      cancel_chat
    end
  end

  def sockets
    @sockets ||= []
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def streamed_reply
    "data: #{{ choices: [{ index: 0, delta: { role: 'assistant' } }] }.to_json}\n\n"
  end

  shared_examples 'a request waiting on the server' do
    it 'stops a stream that went quiet after its first chunk' do
      stay_silent(streamed_reply)
      canceller = cancel_once_requested

      expect { Timeout.timeout(10) { chat.ask('Hi') { |_chunk| nil } } }.to raise_error(RubyLLM::CancelledError)
      expect(pop(closed)).to be(true)
      expect(chat).not_to be_cancelled
      canceller.join
    end

    it 'stops a stream that has sent no byte at all' do
      stay_silent
      canceller = cancel_once_requested

      expect { Timeout.timeout(10) { chat.ask('Hi') { |_chunk| nil } } }.to raise_error(RubyLLM::CancelledError)
      expect(pop(closed)).to be(true)
      canceller.join
    end

    it 'stops a request that waits for its whole response' do
      stay_silent
      canceller = cancel_once_requested

      expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::CancelledError)
      expect(pop(closed)).to be(true)
      canceller.join
    end

    it 'leaves the chat usable' do
      stay_silent
      canceller = cancel_once_requested
      expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::CancelledError)
      canceller.join

      llm = chat.respond_to?(:to_llm) ? chat.to_llm : chat
      allow(llm.provider).to receive(:complete)
        .and_return(RubyLLM::Message.new(role: :assistant, content: 'Hello', input_tokens: 1, output_tokens: 1))

      expect(chat.ask('Still there?').content).to eq('Hello')
    end
  end

  context 'with a plain chat' do
    let(:chat) { context.chat(model: model_for(:openai), provider: :openai) }

    def cancel_chat
      chat.cancel
    end

    it_behaves_like 'a request waiting on the server'

    it 'leaves a request in an Async task to stop at its next chunk, and the tasks beside it alone' do
      needs_async
      require 'async'
      Thread.new do
        socket = accept_request
        requests << true
        Queue.new.pop(timeout: 1) # time for a watcher to interrupt the wait, as it must not here
        socket.write("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n#{streamed_reply}")
        socket.read
      rescue IOError, SystemCallError
        nil
      end
      canceller = cancel_once_requested
      gate = Thread::Queue.new

      outcome = Timeout.timeout(10) do
        Sync do |task|
          beside = task.async { gate.pop }
          begin
            chat.ask('Hi') { |_chunk| nil }
          rescue RubyLLM::CancelledError => e
            gate << :released
            [e.class, beside.wait]
          end
        end
      end

      expect(outcome).to eq([RubyLLM::CancelledError, :released])
      canceller.join
    end

    it 'leaves a chat nobody cancelled to wait for its reply' do
      stay_silent(streamed_reply)

      expect { Timeout.timeout(1) { chat.ask('Hi') { |_chunk| nil } } }.to raise_error(Timeout::Error)
    end
  end

  context 'with a record cancelled from elsewhere' do
    let(:chat) { Chat.create!(model: model_for(:openai)).with_context(context) }

    def cancel_chat
      Chat.connection_pool.with_connection { Chat.where(id: chat.id).update_all(cancelled: true) }
    end

    it_behaves_like 'a request waiting on the server'

    it 'records the usage of a reply cancelled while it is saved' do
      stub_const('RubyLLM::ActiveRecord::ChatMethods::CANCELLATION_POLL_INTERVAL', 0.1)
      answer(id: 'resp_1', object: 'response', status: 'completed', model: model_for(:openai),
             output: [{ type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'Hello' }] }],
             usage: { input_tokens: 3, output_tokens: 2 })
      allow(chat).to receive(:persist_usage_entry).and_wrap_original do |original, entry|
        cancel_chat
        Queue.new.pop(timeout: 2) # blocking: the watcher's cancel lands here within 0.2 s, if at all
        original.call(entry)
      end

      expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::CancelledError)
      expect(chat.ruby_llm_usages.sole).to have_attributes(input_tokens: 3, output_tokens: 2)
    end
  end
end
