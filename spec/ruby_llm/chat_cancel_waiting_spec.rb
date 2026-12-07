# frozen_string_literal: true

require 'rails_helper'
require 'socket'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  before { skip 'interrupting a waiting request needs MRI' unless RUBY_ENGINE == 'ruby' }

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

  def watcher_sql(polls = Queue.new, &)
    statements = []
    note = lambda do |*, payload|
      next unless Thread.current.name == 'ruby_llm cancellation watcher'

      statements << payload[:sql]
      polls << true if payload[:sql].start_with?('SELECT 1 AS one FROM "chats"')
    end
    ActiveSupport::Notifications.subscribed(note, 'sql.active_record', &)
    statements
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

  def streamed_text(text)
    "data: #{{ type: 'response.output_text.delta', output_index: 0, content_index: 0, delta: text }.to_json}\n\n"
  end

  shared_examples 'a request waiting on the server' do
    it 'stops a stream that went quiet after its first chunk' do
      stay_silent(streamed_text('Hel'))
      chunks = Queue.new
      canceller = Thread.new do
        pop(chunks)
        cancel_chat
      end

      expect { Timeout.timeout(10) { chat.ask('Hi') { |chunk| chunks << chunk } } }
        .to raise_error(RubyLLM::CancelledError)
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
      cancelled = Queue.new
      Thread.new do
        socket = accept_request
        requests << true
        pop(cancelled)
        Queue.new.pop(timeout: 0.3) # a watcher, were there one, interrupts within 0.1 s
        socket.write("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n#{streamed_text('Hel')}")
        socket.read
      rescue IOError, SystemCallError
        nil
      end
      canceller = Thread.new do
        requests.pop
        cancel_chat
        cancelled << true
      end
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
      stay_silent(streamed_text('Hel'))

      expect { Timeout.timeout(1) { chat.ask('Hi') { |_chunk| nil } } }.to raise_error(Timeout::Error)
    end
  end

  context 'with a record cancelled from elsewhere' do
    let(:chat) { Chat.create!(model: model_for(:openai)).with_context(context) }

    def cancel_chat
      Chat.connection_pool.with_connection { Chat.where(id: chat.id).update_all(cancelled: true) }
    end

    it_behaves_like 'a request waiting on the server'

    it 'records and reports the usage of a reply cancelled while it is saved' do
      stub_const('RubyLLM::ActiveRecord::ChatMethods::CANCELLATION_POLL_INTERVAL', 0.1)
      answer(id: 'resp_1', object: 'response', status: 'completed', model: model_for(:openai),
             output: [{ type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'Hello' }] }],
             usage: { input_tokens: 3, output_tokens: 2 })
      allow(chat).to receive(:persist_usage_entry).and_wrap_original do |original, entry|
        cancel_chat
        Timeout.timeout(5) { Thread.pass until Thread.pending_interrupt? } # the watcher's cancel, held back
        Queue.new.pop(timeout: 0.01) # a wait, where a cancel not held back would land
        original.call(entry)
      end

      reported = []
      billing = lambda do |*, payload|
        Queue.new.pop(timeout: 0.2) # a subscriber that writes somewhere, as one that bills would
        reported << payload[:status]
      end

      ActiveSupport::Notifications.subscribed(billing, 'usage.ruby_llm') do
        expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::CancelledError)
      end

      expect(chat.ruby_llm_usages.sole).to have_attributes(input_tokens: 3, output_tokens: 2)
      expect(reported).to eq([:succeeded])
    end

    it 'streams on while the pool has no connection to spare' do
      pool = Chat.connection_pool
      llm = chat.to_llm
      chunks = Queue.new
      more = Queue.new
      Thread.new do
        socket = accept_request
        socket.write("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n#{streamed_text('Hel')}")
        more.pop
        socket.write(streamed_text('l') + streamed_text('o'))
        socket.read
      rescue IOError, SystemCallError
        nil
      end
      holder = Thread.new do
        pop(chunks)
        held = []
        loop { held << pool.checkout(0.1) }
      rescue ActiveRecord::ConnectionTimeoutError
        more << true
        streamed = [chunks.pop(timeout: 3), chunks.pop(timeout: 3)] # before a connection frees up, 5 s on
        llm.cancel
        streamed
      ensure
        held&.each { |connection| pool.checkin(connection) }
      end

      requester = Thread.new do # holding no connection between queries
        Timeout.timeout(10) { chat.ask('Hi') { |chunk| chunks << chunk.content } }
      rescue RubyLLM::CancelledError => e
        e
      end

      expect(holder.value).to eq(%w[l o])
      expect(requester.value).to be_a(RubyLLM::CancelledError)
    end

    context 'when its watcher polls' do
      before { stub_const('RubyLLM::ActiveRecord::ChatMethods::CANCELLATION_POLL_INTERVAL', 0.1) }
      after { Chat.reset_callbacks(:claim_renewal) }

      it 'leaves the claim to lapse at the run time, since waiting is no progress' do
        allow(context.config).to receive(:max_run_time).and_return(2)
        polls = Queue.new
        claimed_until = nil
        seen = 0
        cancelled_at = nil
        stay_silent
        started = Time.current
        canceller = Thread.new do
          30.times { pop(polls) && seen += 1 } # 3 s of polls, past the 2 s run time
          claimed_until = Chat.connection_pool.with_connection { Chat.where(id: chat.id).pick(:claimed_until) }
          cancel_chat
          cancelled_at = Time.current - started
        end

        outcome = nil
        watcher_sql(polls) do
          Timeout.timeout(10) { chat.ask('Hi') }
        rescue RubyLLM::CancelledError, Timeout::Error => e
          outcome = e
        end

        # Says which step failed, should this ever time out again.
        expect(outcome).to be_a(RubyLLM::CancelledError),
                           "got #{outcome.inspect} after #{seen} of 30 polls, with the cancel " \
                           "#{cancelled_at ? "written at #{cancelled_at.round(2)} s" : 'never written'}; " \
                           "watcher connected: #{!chat.instance_variable_get(:@watch_connected_to).nil?}, " \
                           "pool: #{Chat.connection_pool.stat.slice(:connections, :busy, :idle, :waiting)}"
        expect(claimed_until).to be <= started + 3.seconds # the run time, rounded up to a whole second
        canceller.join
      end

      it 'polls as the run is connected, inside around_claim_renewal' do
        stacks = Queue.new
        Chat.around_claim_renewal do |_chat, renew|
          stacks << ActiveRecord::Base.connected_to_stack.map { |entry| entry[:shard] } if
            Thread.current.name == 'ruby_llm cancellation watcher'
          renew.call
        end
        stay_silent
        canceller = Thread.new do
          requests.pop
          polled = pop(stacks)
          cancel_chat
          polled
        end

        ActiveRecord::Base.connected_to(role: :writing, shard: :default) do
          expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::CancelledError)
        end

        expect(canceller.value).to eq([:default])
      end

      it 'keeps a stop it read when around_claim_renewal fails after its block' do
        Chat.around_claim_renewal do |_chat, renew|
          renew.call
          raise 'tenant reset failed' if Thread.current.name == 'ruby_llm cancellation watcher'
        end
        stay_silent
        canceller = cancel_once_requested

        expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::CancelledError)
        canceller.join
      end

      it 'leaves the stop of a run that took the chat over' do
        polls = Queue.new
        stay_silent
        canceller = Thread.new do
          requests.pop
          Chat.connection_pool.with_connection do
            Chat.where(id: chat.id).update_all(claim_token: 'another run', cancelled: true)
          end
          polls.clear
          3.times { pop(polls) }
          sockets.each(&:close) # ends the request, which nothing stopped
        end

        watcher_sql(polls) do
          expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::ConnectionError)
        end

        expect(Chat.where(id: chat.id).pick(:cancelled)).to be(true)
        canceller.join
      end

      it 'leaves the stop of a run that took the chat over after the watcher read its own' do
        Chat.around_claim_renewal do |record, renew|
          renew.call
          next unless Thread.current.name == 'ruby_llm cancellation watcher' && record[:cancelled]

          Chat.where(id: record.id).update_all(claim_token: 'another run', claimed_until: 1.minute.from_now,
                                               cancelled: true)
        end
        stay_silent
        canceller = cancel_once_requested

        expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::CancelledError)
        expect(Chat.where(id: chat.id).pick(:claim_token, :cancelled)).to eq(['another run', true])
        canceller.join
      end

      it 'stops a run that took a write lock after the watcher noted its connection' do
        pool = Chat.connection_pool
        held = nil
        chat.before_request do |payload|
          cancel_chat
          held = pool.respond_to?(:lease_connection) ? pool.lease_connection : pool.connection
          held.begin_transaction(joinable: true)
          held.execute("UPDATE chats SET updated_at = updated_at WHERE id = #{chat.id}")
          payload
        end
        stay_silent

        expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::CancelledError)
      ensure
        held&.rollback_transaction if held&.transaction_open?
      end

      it 'stops for a cancel in this process while the pool has no connection to spare' do
        pool = Chat.connection_pool
        llm = chat.to_llm
        stay_silent
        canceller = Thread.new do
          requests.pop
          held = []
          loop { held << pool.checkout(0.1) }
        rescue ActiveRecord::ConnectionTimeoutError
          llm.cancel
          closed.pop(timeout: 3) # before a connection frees up, 5 s on
        ensure
          held&.each { |connection| pool.checkin(connection) }
        end

        expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::CancelledError)
        expect(canceller.value).to be(true)
      end

      it 'leaves the database alone inside a transaction, and still stops for a cancel in this process' do
        stay_silent
        canceller = Thread.new do
          requests.pop
          chat.to_llm.cancel
        end

        statements = watcher_sql do
          Chat.transaction do
            expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::CancelledError)
          end
        end

        expect(statements).to be_empty
        canceller.join
      end
    end
  end

  context 'with a record cancelled in this process' do
    let(:chat) { Chat.create!(model: model_for(:openai)).with_context(context) }

    def cancel_chat
      chat.cancel
    end

    it_behaves_like 'a request waiting on the server'
  end

  context 'with a record that keeps no claims' do
    let(:chat) { Chat.create!(model: model_for(:openai)).with_context(context) }

    before { allow(chat).to receive(:run_claims?).and_return(false) }

    def cancel_chat
      Chat.connection_pool.with_connection { Chat.where(id: chat.id).update_all(cancelled: true) }
    end

    it_behaves_like 'a request waiting on the server'
  end

  context 'with a record that keeps no claims, cancelled in this process' do
    let(:chat) { Chat.create!(model: model_for(:openai)).with_context(context) }

    before { allow(chat).to receive(:run_claims?).and_return(false) }

    def cancel_chat
      chat.cancel
    end

    it_behaves_like 'a request waiting on the server'

    it 'leaves the chat usable when its watcher could not poll' do
      allow(chat).to receive(:connection_free?).and_return(false)
      stay_silent
      canceller = cancel_once_requested
      expect { Timeout.timeout(10) { chat.ask('Hi') } }.to raise_error(RubyLLM::CancelledError)
      canceller.join

      allow(chat.to_llm.provider).to receive(:complete)
        .and_return(RubyLLM::Message.new(role: :assistant, content: 'Hello', input_tokens: 1, output_tokens: 1))

      expect(chat.ask('Still there?').content).to eq('Hello')
    end
  end
end
