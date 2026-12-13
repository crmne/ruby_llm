# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::MCP::Listener do
  let(:callback) { ->(_notification) {} }
  let(:client) { scripted_client(script) }
  let(:listener) { described_class.new(client, name: 'files', timeout: 2, &callback) }
  let(:script) do
    lambda do |_attempt, notify|
      notify[acknowledgment]
      sleep
    end
  end

  after { listener.stop }

  def tools
    { toolsListChanged: true }
  end

  def acknowledgment(honored = { 'toolsListChanged' => true })
    { 'method' => 'notifications/subscriptions/acknowledged', 'params' => { 'notifications' => honored } }
  end

  # A client whose subscriptions each play out +script+ with their number,
  # counted from 1, and a way to send the listener notifications.
  def scripted_client(script)
    Class.new do
      attr_reader :attempts, :cancelled

      define_method(:initialize) do
        @attempts = []
        @cancelled = []
      end

      define_method(:listen) do |changes, &on_notification|
        @attempts << changes
        completed = false
        script.call(@attempts.size, on_notification).tap { completed = true }
      rescue StandardError => e
        completed = !e.is_a?(RubyLLM::CancelledError)
        raise
      ensure
        @cancelled << @attempts.size unless completed
      end
    end.new
  end

  def eventually
    Timeout.timeout(5) { sleep 0.01 until yield }
  end

  def within_reactor
    Async::Task.current.with_timeout(5) { sleep 0.01 until yield }
  end

  it 'returns once the server acknowledges, with what it agreed to send' do
    expect(listener.start(tools)).to eq('toolsListChanged' => true)
    expect(client.attempts).to eq([tools])
  end

  it 'keeps a subscription for the same changes and replaces it for others' do
    lists = tools.merge(promptsListChanged: true)

    2.times { listener.start(tools) }
    listener.start(lists)

    expect(client.attempts).to eq([tools, lists])
    expect(client.cancelled).to eq([1])
  end

  context 'when the server watches less once it subscribes again' do
    let(:resource) { { resourceSubscriptions: ['file:///a'] } }
    let(:script) do
      lambda do |attempt, notify|
        notify[acknowledgment(attempt == 1 ? { 'resourceSubscriptions' => ['file:///a'] } : {})]
        sleep if attempt == 2
      end
    end

    it 'subscribes again when asked for the same changes, and raises' do
      allow(listener).to receive(:sleep)
      allow(RubyLLM.logger).to receive(:warn)
      listener.start(resource)
      eventually { client.attempts.size == 2 }

      expect { listener.start(resource) }
        .to raise_error(RubyLLM::MCP::Error, 'files does not send updates for file:///a')
      expect(client.attempts.size).to eq(3)
    end
  end

  it 'does nothing when there is nothing to listen for' do
    expect(listener.start({})).to be_nil
    expect(client.attempts).to be_empty
  end

  context 'when a callback is running' do
    let(:steps) { Queue.new }
    let(:script) do
      lambda do |_attempt, notify|
        notify[acknowledgment]
        notify['method' => 'notifications/tools/list_changed']
        sleep
      end
    end
    let(:callback) do
      lambda do |notification|
        next unless notification['method'] == 'notifications/tools/list_changed'

        steps << :started
        sleep 0.2
        steps << :finished
      end
    end

    it 'lets it finish before stopping' do
      listener.start(tools)
      Timeout.timeout(5) { steps.pop }

      listener.stop

      expect(steps.size).to eq(1)
      expect(steps.pop).to eq(:finished)
      expect(client.cancelled).to eq([1])
    end
  end

  context 'when started while a chat follows tool progress' do
    let(:listeners) { Queue.new }
    let(:callback) { ->(_notification) { listeners << RubyLLM::Support::ProgressReporter.listener } }

    it 'reports nothing to that chat' do
      RubyLLM::Support::ProgressReporter.listen(->(_progress) {}) { listener.start(tools) }

      expect(listeners.pop).to be_nil
    end
  end

  context 'when started on behalf of a usage owner' do
    let(:owners) { Queue.new }
    let(:callback) { ->(_notification) { owners << RubyLLM::Accounting::Usage.owner } }

    it 'attributes nothing to that owner' do
      RubyLLM.with_owner('alice') { listener.start(tools) }

      expect(owners.pop).to be_nil
    end
  end

  context 'when started inside a cancellable operation' do
    let(:observed) { Queue.new }
    let(:callback) do
      lambda do |_notification|
        RubyLLM::Support::Cancellation.check
        observed << Fiber[:listener_spec_context]
        RubyLLM::Support::Cancellation.watch(-> { observed << :local }) do
          RubyLLM::Support::Cancellation.check
        end
      end
    end

    it 'clears the inherited checkpoint and preserves unrelated storage' do
      Fiber[:listener_spec_context] = :preserved
      RubyLLM::Support::Cancellation.watch(-> { observed << :inherited }) { listener.start(tools) }
      listener.stop

      expect(Array.new(observed.size) { observed.pop }).to eq(%i[preserved local])
      expect(client.cancelled).to eq([1])
    ensure
      Fiber[:listener_spec_context] = nil
    end
  end

  context 'with Rails loaded' do
    let(:executor) do
      Class.new do
        def runs = @runs ||= []

        def wrap
          runs << :wrapped
          yield
        end
      end.new
    end

    before do
      application = Struct.new(:executor).new(executor)
      stub_const('Rails', Class.new { define_singleton_method(:application) { application } })
    end

    it 'runs callbacks in the executor' do
      listener.start(tools)

      expect(executor.runs).to eq([:wrapped])
    end
  end

  context 'when started inside a workflow' do
    let(:workflows) { Queue.new }
    let(:callback) { ->(_notification) { workflows << RubyLLM::Support::Instrumentation.current_workflow } }

    it 'clears the inherited workflow on every start' do
      RubyLLM.workflow('Request', id: 'request-1') do
        listener.start(tools)
        listener.stop
        listener.start(tools)
      end

      expect(Array.new(2) { Timeout.timeout(2) { workflows.pop } }).to eq([nil, nil])
      expect(client.attempts.size).to eq(2)
    end
  end

  context 'with a server that refuses the subscription' do
    let(:script) { ->(*) { raise RubyLLM::MCP::Error, 'Unauthorized' } }

    it 'raises why' do
      expect { listener.start(tools) }.to raise_error(RubyLLM::MCP::Error, 'Unauthorized')
      expect(client.attempts.size).to eq(1)
    end
  end

  context 'with a server that never acknowledges' do
    let(:listener) { described_class.new(client, name: 'files', timeout: 0.2, &callback) }
    let(:script) { ->(*) { sleep } }

    it 'raises and cancels the subscription' do
      expect { listener.start(tools) }.to raise_error(RubyLLM::MCP::Error, /did not acknowledge/)
      expect(client.cancelled).to eq([1])
    end
  end

  context 'when the caller stops waiting for the first acknowledgment' do
    let(:workers) { Queue.new }
    let(:script) do
      lambda do |attempt, notify|
        workers << Thread.current if attempt == 1
        notify[acknowledgment] if attempt > 1
        sleep
      end
    end

    it 'cancels the subscription before propagating the interruption and can start again' do
      interruption = RubyLLM::CancelledError.new('cancelled while starting')
      starting = Thread.new do
        listener.start(tools)
      rescue RubyLLM::CancelledError => e
        e
      end
      worker = Timeout.timeout(5) { workers.pop }
      eventually { starting.status == 'sleep' }
      starting.raise(interruption)

      expect(starting.value).to equal(interruption)
      expect(worker).not_to be_alive
      expect(client.cancelled).to eq([1])
      expect(listener.start(tools)).to eq('toolsListChanged' => true)
      expect(client.attempts).to eq([tools, tools])
    ensure
      starting&.join(5)
    end

    it 'cancels a fiber subscription when its caller times out and can start again' do
      in_reactor do |task|
        needs_deferrable_async
        expect { task.with_timeout(0.05) { listener.start(tools, concurrency: :fibers) } }
          .to raise_error(Async::TimeoutError)
        expect(client.cancelled).to eq([1])
        expect(listener.start(tools, concurrency: :fibers)).to eq('toolsListChanged' => true)
        expect(client.attempts).to eq([tools, tools])
      ensure
        listener.stop
      end
    end
  end

  context 'when the server will not watch a resource' do
    it 'raises and cancels the subscription' do
      expect { listener.start(tools.merge(resourceSubscriptions: ['file:///notes.md'])) }
        .to raise_error(RubyLLM::MCP::Error, 'files does not send updates for file:///notes.md')
      expect(client.cancelled).to eq([1])
    end
  end

  context 'when the server will not watch a resource and the client takes a moment to cancel' do
    let(:client) do
      Class.new do
        attr_reader :cancelled

        def initialize
          @cancelled = []
        end

        def listen(_changes)
          yield({ 'method' => 'notifications/subscriptions/acknowledged', 'params' => { 'notifications' => {} } })
        ensure
          Thread.handle_interrupt(RubyLLM::CancelledError => :never) do
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.2
            Thread.pass until Thread.pending_interrupt? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          end
          @cancelled << 1
        end
      end.new
    end

    it 'lets the client cancel the subscription before raising' do
      expect { listener.start({ resourceSubscriptions: ['file:///notes.md'] }) }
        .to raise_error(RubyLLM::MCP::Error, 'files does not send updates for file:///notes.md')
      expect(client.cancelled).to eq([1])
    end
  end

  context 'when a resource and a task share a name and the server watches only one' do
    let(:script) { ->(_attempt, notify) { notify[acknowledgment('resourceSubscriptions' => ['report'])] } }

    it 'raises for the other' do
      expect { listener.start({ resourceSubscriptions: ['report'], taskIds: ['report'] }) }
        .to raise_error(RubyLLM::MCP::Error, 'files does not send updates for report')
    end
  end

  it 'keeps the subscription and takes the new block when only the block changes' do
    listener.start(tools) { :first }
    expect(listener.heard.call).to eq(:first)
    listener.start(tools) { :second }

    expect(listener.heard.call).to eq(:second)
    expect(client.attempts).to eq([tools])
  end

  describe '.concurrency' do
    it 'names threads for true and :threads, fibers for :fibers, as tool calls do, and the caller for false' do
      expect([true, :threads, 'threads', :fibers, 'fibers', false].map { |value| described_class.concurrency(value) })
        .to eq([:threads, :threads, :threads, :fibers, :fibers, false])
    end

    it 'rejects anything else' do
      [nil, 'false', :processes].each do |value|
        expect { described_class.concurrency(value) }
          .to raise_error(ArgumentError, "Unknown listen concurrency: #{value.inspect}. " \
                                         'Available modes: threads, fibers, false')
      end
    end
  end

  describe '#listen' do
    before do
      allow(listener).to receive(:sleep)
      allow(RubyLLM.logger).to receive(:warn)
    end

    context 'when the server ends the subscription for good' do
      let(:script) do
        lambda do |attempt, notify|
          notify[acknowledgment(attempt == 1 ? { 'toolsListChanged' => true } : {})]
        end
      end

      it 'listens in the calling thread until then, and keeps the block' do
        threads = Thread.list.size

        expect(listener.listen(tools) { :heard }).to be_nil
        expect(Thread.list.size).to eq(threads)
        expect(client.attempts.size).to eq(2)
        expect(listener.heard.call).to eq(:heard)
      end

      it 'lets the listener start again afterwards' do
        listener.listen(tools)

        expect(listener.start(tools)).to eq({})
        expect(client.attempts.size).to eq(3)
      end
    end

    it 'does nothing when there is nothing to listen for' do
      expect(listener.listen({})).to be_nil
      expect(client.attempts).to be_empty
    end

    context 'when the server never acknowledges' do
      let(:script) { ->(*) { raise RubyLLM::MCP::Error, 'Unauthorized' } }

      it 'raises why' do
        expect { listener.listen(tools) }.to raise_error(RubyLLM::MCP::Error, 'Unauthorized')
        expect(client.attempts.size).to eq(1)
      end
    end

    context 'when the server will not watch a resource' do
      it 'raises and cancels the subscription' do
        expect { listener.listen(tools.merge(resourceSubscriptions: ['file:///notes.md'])) }
          .to raise_error(RubyLLM::MCP::Error, 'files does not send updates for file:///notes.md')
        expect(client.cancelled).to eq([1])
      end
    end

    context 'when a resource and a task share a name and the server watches only one' do
      let(:script) { ->(_attempt, notify) { notify[acknowledgment('resourceSubscriptions' => ['report'])] } }

      it 'raises for the other' do
        expect { listener.listen(resourceSubscriptions: ['report'], taskIds: ['report']) }
          .to raise_error(RubyLLM::MCP::Error, 'files does not send updates for report')
      end
    end

    context 'when the caller is cancelled' do
      let(:script) { ->(*) { raise RubyLLM::CancelledError } }

      it 'raises the cancellation' do
        expect { listener.listen(tools) }.to raise_error(RubyLLM::CancelledError)
        expect(client.cancelled).to eq([1])
      end
    end

    context 'when the caller is cancelled while a change is delivered' do
      let(:script) do
        lambda do |_attempt, notify|
          notify[acknowledgment]
          notify['method' => 'notifications/tools/list_changed']
          sleep
        end
      end
      let(:callback) do
        lambda do |notification|
          raise RubyLLM::CancelledError if notification['method'] == 'notifications/tools/list_changed'
        end
      end

      it 'stops listening and raises the cancellation' do
        expect { Timeout.timeout(5) { listener.listen(tools) } }.to raise_error(RubyLLM::CancelledError)
        expect(client.cancelled).to eq([1])
      end
    end

    context 'when a callback stops the listener' do
      let(:steps) { Queue.new }
      let(:script) do
        lambda do |_attempt, notify|
          notify[acknowledgment]
          notify['method' => 'notifications/tools/list_changed']
          notify['method' => 'notifications/prompts/list_changed']
          sleep
        end
      end
      let(:callback) do
        lambda do |notification|
          next unless notification['method'] == 'notifications/tools/list_changed'

          listener.stop
          steps << :finished
        end
      end

      it 'finishes the callback, then returns' do
        expect(Timeout.timeout(5) { listener.listen(tools) }).to be_nil
        expect(Array.new(steps.size) { steps.pop }).to eq([:finished])
        expect(client.cancelled).to eq([1])
      end
    end

    context 'when the subscription ends after a callback stopped the listener' do
      let(:script) do
        lambda do |_attempt, notify|
          notify[acknowledgment]
          Thread.current.thread_variable_get(:listener_spec_stop)&.call
        end
      end

      it 'does not subscribe again' do
        Thread.current.thread_variable_set(:listener_spec_stop, -> { listener.stop })

        expect(Timeout.timeout(5) { listener.listen(tools) }).to be_nil
        expect(client.attempts.size).to eq(1)
      ensure
        Thread.current.thread_variable_set(:listener_spec_stop, nil)
      end
    end

    context 'when it listens in another thread' do
      let(:script) do
        lambda do |attempt, notify|
          notify[acknowledgment(attempt == 1 ? { 'toolsListChanged' => true } : {})]
          Timeout.timeout(5) { release.pop } if attempt == 1
        end
      end
      let(:release) { Queue.new }

      def listen_elsewhere
        Thread.new { listener.listen(tools) }.tap do
          Timeout.timeout(5) { sleep 0.01 until client.attempts.any? }
        end
      end

      it 'refuses to stop or start from there, and keeps listening' do
        listening = listen_elsewhere

        expect { listener.stop }.to raise_error(RubyLLM::MCP::Error, 'files listens in its caller: stop it there')
        expect { listener.start(tools) }
          .to raise_error(RubyLLM::MCP::Error, 'files listens in its caller: end that listen first')
        expect { listener.listen(tools) }.to raise_error(RubyLLM::MCP::Error, /end that listen first/)
        expect(listening).to be_alive
        expect(client.attempts.size).to eq(1)
      ensure
        release << :done
        listening&.join(5)
      end
    end

    context 'when a callback tries to listen again' do
      let(:errors) { [] }
      let(:script) do
        lambda do |_attempt, notify|
          notify[acknowledgment]
          notify['method' => 'notifications/tools/list_changed']
          notify['method' => 'notifications/prompts/list_changed']
          sleep
        end
      end
      let(:callback) do
        lambda do |notification|
          case notification['method']
          when 'notifications/tools/list_changed'
            begin
              listener.listen(tools)
            rescue RubyLLM::MCP::Error => e
              errors << e.message
            end
          when 'notifications/prompts/list_changed'
            errors << :prompts
            listener.stop
          end
        end
      end

      it 'refuses, and keeps listening' do
        expect(Timeout.timeout(5) { listener.listen(tools) }).to be_nil
        expect(errors).to eq(['files listens in its caller: end that listen first', :prompts])
        expect(client.attempts.size).to eq(1)
      end
    end

    context 'when a callback stops the listener and starts another' do
      let(:errors) { [] }
      let(:script) do
        lambda do |_attempt, notify|
          notify[acknowledgment]
          notify['method' => 'notifications/tools/list_changed']
          sleep
        end
      end
      let(:callback) do
        lambda do |notification|
          next unless notification['method'] == 'notifications/tools/list_changed'

          listener.stop
          begin
            listener.start(tools)
          rescue RubyLLM::MCP::Error => e
            errors << e.message
          end
        end
      end

      it 'refuses until the listen in the caller ends' do
        expect(Timeout.timeout(5) { listener.listen(tools) }).to be_nil
        expect(errors).to eq(['files listens in its caller: end that listen first'])
        expect(client.attempts.size).to eq(1)
      end
    end

    context 'when a callback stops the listener and another thread starts one' do
      let(:errors) { [] }
      let(:script) do
        lambda do |_attempt, notify|
          notify[acknowledgment]
          notify['method' => 'notifications/tools/list_changed']
          sleep
        end
      end
      let(:callback) do
        lambda do |notification|
          next unless notification['method'] == 'notifications/tools/list_changed'

          listener.stop
          Thread.new do
            listener.start(tools)
          rescue RubyLLM::MCP::Error => e
            errors << e.message
          end.join
        end
      end

      it 'refuses until the listen in the caller ends' do
        expect(Timeout.timeout(5) { listener.listen(tools) }).to be_nil
        expect(errors).to eq(['files listens in its caller: end that listen first'])
        expect(client.attempts.size).to eq(1)
      end
    end

    context 'when a deadline in the caller fires in a callback' do
      let(:script) do
        lambda do |_attempt, notify|
          notify[acknowledgment]
          notify['method' => 'notifications/tools/list_changed']
          sleep
        end
      end
      let(:callback) do
        lambda do |notification|
          raise Async::TimeoutError if notification['method'] == 'notifications/tools/list_changed'
        end
      end

      it 'ends the listen' do
        in_reactor do
          expect { Timeout.timeout(5) { listener.listen(tools) } }.to raise_error(Async::TimeoutError)
        end

        expect(client.attempts.size).to eq(1)
      end
    end

    it 'lets a deadline in the caller end it after the server acknowledges' do
      in_reactor do |task|
        expect { Timeout.timeout(5) { task.with_timeout(0.2) { listener.listen(tools) } } }
          .to raise_error(Async::TimeoutError)
      end

      expect(client.attempts.size).to eq(1)
    end

    it 'stops a listener in a thread of its own first' do
      listener.start(tools)
      allow(client).to receive(:listen).and_wrap_original do |original, changes, &notify|
        original.call(changes) do |notification|
          notify.call(notification)
          raise RubyLLM::CancelledError if notification['method'] == 'notifications/subscriptions/acknowledged'
        end
      end

      expect { listener.listen(tools) }.to raise_error(RubyLLM::CancelledError)
      expect(client.cancelled).to eq([1, 2])
    end
  end

  context 'with concurrency: :fibers' do
    before do
      next unless RUBY_ENGINE == 'ruby'

      require 'async'
      needs_deferrable_async
    end

    it 'raises outside an Async task, leaving the listener it has' do
      needs_async
      listener.start(tools)

      expect { listener.start(tools, concurrency: :fibers) }
        .to raise_error(ArgumentError, /files listens in fibers inside an Async task/)
      expect(client.attempts).to eq([tools])
      expect(client.cancelled).to be_empty
    end

    it 'raises when the async gem is too old to defer a stop reliably' do
      in_reactor do
        allow(Gem.loaded_specs['async']).to receive(:version).and_return(Gem::Version.new('2.15.2'))

        expect { listener.start(tools, concurrency: :fibers) }
          .to raise_error(LoadError, /version 2.15.3 or newer is required to listen in fibers/)
      end
    end

    it 'accepts async 2.15.3' do
      in_reactor do
        allow(Gem.loaded_specs['async']).to receive(:version).and_return(Gem::Version.new('2.15.3'))

        expect(listener.start(tools, concurrency: :fibers)).to eq('toolsListChanged' => true)
        listener.stop
      end
    end

    it 'raises when the async gem is missing' do
      allow(listener).to receive(:require).with('async').and_raise(LoadError)

      expect { listener.start(tools, concurrency: :fibers) }
        .to raise_error(LoadError, /The 'async' gem is required to listen in fibers/)
    end

    it 'listens in a child task of the caller, starting no thread' do
      threads = Thread.list.size
      in_reactor do |task|
        expect(listener.start(tools, concurrency: :fibers)).to eq('toolsListChanged' => true)
        worker = listener.instance_variable_get(:@worker)
        expect(worker.parent).to be(task)
        expect(Thread.list.size).to eq(threads)
        listener.stop
        expect(worker).to be_finished
      end

      expect(client.cancelled).to eq([1])
    end

    context 'when the server ends the subscription for good' do
      let(:script) do
        lambda do |attempt, notify|
          notify[acknowledgment(attempt == 1 ? { 'toolsListChanged' => true } : {})]
          sleep 0.1 if attempt == 1
        end
      end

      it 'keeps the reactor running until then' do
        allow(listener).to receive(:pause)

        in_reactor { listener.start(tools, concurrency: :fibers) }

        expect(client.attempts.size).to eq(2)
      end
    end

    it 'replaces a thread listener with one in fibers' do
      listener.start(tools)
      thread = listener.instance_variable_get(:@worker)

      in_reactor do
        listener.start(tools, concurrency: :fibers)

        expect(thread).not_to be_alive
        expect(listener.instance_variable_get(:@worker)).to be_a(Async::Task)
        listener.stop
      end

      expect(client.attempts).to eq([tools, tools])
      expect(client.cancelled).to eq([1, 2])
    end

    it 'refuses to stop from another thread' do
      in_reactor do
        listener.start(tools, concurrency: :fibers)

        expect { Thread.new { listener.stop }.value }
          .to raise_error(RubyLLM::MCP::Error, /files listens in another thread's Async task/)
        listener.stop
      end
    end

    context 'when the server will not watch a resource' do
      it 'raises and cancels the subscription' do
        in_reactor do
          expect { listener.start(tools.merge(taskIds: ['task-1']), concurrency: :fibers) }
            .to raise_error(RubyLLM::MCP::Error, 'files does not send updates for task-1')
        end

        expect(client.cancelled).to eq([1])
      end
    end

    context 'when a callback stops the listener' do
      let(:steps) { [] }
      let(:script) do
        lambda do |_attempt, notify|
          notify[acknowledgment]
          notify['method' => 'notifications/tools/list_changed']
          sleep
        end
      end
      let(:callback) do
        lambda do |notification|
          next unless notification['method'] == 'notifications/tools/list_changed'

          steps << :stopping
          listener.stop
          steps << :stopped
        end
      end

      it 'finishes the callback, then stops' do
        worker = nil
        in_reactor do
          listener.start(tools, concurrency: :fibers)
          worker = listener.instance_variable_get(:@worker)
          within_reactor { steps.size == 2 }
        end

        expect(steps).to eq(%i[stopping stopped])
        expect(worker).to be_finished
        expect(client.cancelled).to eq([1])
      end
    end

    it 'stops from a fiber of the reactor thread that is not a task, without waiting' do
      in_reactor do
        listener.start(tools, concurrency: :fibers)
        worker = listener.instance_variable_get(:@worker)

        expect { Fiber.new { listener.stop }.resume }.not_to raise_error
        within_reactor { worker.finished? }
      end

      expect(client.cancelled).to eq([1])
    end

    it 'lets a timeout around stopping it reach the caller' do
      in_reactor do |task|
        listener.start(tools, concurrency: :fibers)
        worker = listener.instance_variable_get(:@worker)
        allow(worker).to receive(:wait) { sleep }

        expect { task.with_timeout(0.05) { listener.stop } }.to raise_error(Async::TimeoutError)
        worker.stop
      end
    end

    context 'when a callback closes the listener while its owner does' do
      let(:steps) { [] }
      let(:script) do
        lambda do |_attempt, notify|
          notify[acknowledgment]
          notify['method' => 'notifications/tools/list_changed']
          sleep
        end
      end
      let(:callback) do
        lambda do |notification|
          next unless notification['method'] == 'notifications/tools/list_changed'

          steps << :started
          sleep 0.1
          listener.stop
          steps << :finished
        end
      end

      it 'waits for the callback only so long, then both finish' do
        stub_const('RubyLLM::MCP::Listener::STOP_TIMEOUT', 0.3)

        in_reactor do |task|
          task.async { listener.start(tools, concurrency: :fibers) }
          within_reactor { steps.any? }

          Timeout.timeout(5) { listener.stop }
          within_reactor { steps.size == 2 }
        end

        expect(steps).to eq(%i[started finished])
        expect(client.cancelled).to eq([1])
      end
    end

    context 'when a callback is running' do
      let(:steps) { [] }
      let(:script) do
        lambda do |_attempt, notify|
          notify[acknowledgment]
          notify['method' => 'notifications/tools/list_changed']
          sleep
        end
      end
      let(:callback) do
        lambda do |notification|
          next unless notification['method'] == 'notifications/tools/list_changed'

          steps << :started
          sleep 0.2
          steps << :finished
        end
      end

      it 'lets it finish before stopping' do
        in_reactor do |task|
          task.async { listener.start(tools, concurrency: :fibers) }
          within_reactor { steps.any? }

          task.with_timeout(5) { listener.stop }
        end

        expect(steps).to eq(%i[started finished])
        expect(client.cancelled).to eq([1])
      end
    end
  end

  context 'when a subscription resumes' do
    let(:resumes) { Queue.new }
    let(:listener) do
      described_class.new(client, name: 'files', timeout: 2, resumed: ->(listened) { resumes << listened }, &callback)
    end
    let(:script) do
      lambda do |attempt, notify|
        notify[acknowledgment]
        sleep if attempt == 2
      end
    end

    it 'reports what it listens to, since changes in between are lost' do
      allow(listener).to receive(:sleep)
      allow(RubyLLM.logger).to receive(:warn)

      listener.start(tools)

      expect(Timeout.timeout(5) { resumes.pop }).to eq('toolsListChanged' => true)
      expect(client.attempts.size).to eq(2)
      expect(resumes).to be_empty
    end

    context 'when catching up stops the listener' do
      let(:script) do
        lambda do |attempt, notify|
          notify[acknowledgment('toolsListChanged' => true, 'resourceSubscriptions' => ['file:///a', 'file:///b'])]
          sleep if attempt == 2
        end
      end
      let(:listener) do
        resumed = lambda do |listened|
          resumes << listened
          listener.stop
        end
        described_class.new(client, name: 'files', timeout: 2, resumed:, &callback)
      end

      it 'catches up with nothing more' do
        allow(listener).to receive(:sleep)
        allow(RubyLLM.logger).to receive(:warn)

        listener.start(tools.merge(resourceSubscriptions: ['file:///a', 'file:///b']))
        eventually { client.cancelled == [2] }

        expect(Array.new(resumes.size) { resumes.pop }).to eq([{ 'toolsListChanged' => true }])
      end
    end

    context 'with several resources, one of which fails to catch up' do
      def watched
        { resourceSubscriptions: ['file:///a', 'file:///b'] }
      end

      let(:script) do
        lambda do |attempt, notify|
          notify[acknowledgment('toolsListChanged' => true, **watched.transform_keys(&:to_s))]
          sleep if attempt == 2
        end
      end
      let(:listener) do
        resumed = lambda do |listened|
          raise 'boom' if listened == { 'resourceSubscriptions' => ['file:///a'] }

          resumes << listened
        end
        described_class.new(client, name: 'files', timeout: 2, resumed:, &callback)
      end

      it 'catches up with the rest' do
        allow(listener).to receive(:sleep)
        allow(RubyLLM.logger).to receive_messages(warn: nil, error: nil)

        listener.start(tools.merge(watched))

        expect(Array.new(2) { Timeout.timeout(5) { resumes.pop } })
          .to eq([{ 'toolsListChanged' => true }, { 'resourceSubscriptions' => ['file:///b'] }])
        expect(RubyLLM.logger).to have_received(:error).once
      end
    end
  end

  context 'when a subscription ends' do
    let(:delays) { [] }

    before do
      allow(listener).to receive(:sleep) { |seconds| delays << seconds }
      allow(RubyLLM.logger).to receive(:warn)
    end

    context 'with a server that ends each subscription' do
      let(:script) do
        lambda do |attempt, notify|
          notify[acknowledgment]
          sleep if attempt == 10
        end
      end

      it 'subscribes again, waiting longer each time up to a minute' do
        listener.start(tools)
        eventually { client.attempts.size == 10 }

        expect(delays.zip([1, 2, 4, 8, 16, 32, 60, 60, 60]))
          .to all(satisfy { |delay, limit| delay.between?(limit / 2.0, limit) })
        expect(RubyLLM.logger).to have_received(:warn).exactly(9).times
      end
    end

    context 'with a server that agrees to send nothing' do
      let(:script) { ->(_attempt, notify) { notify[acknowledgment({})] } }

      it 'stops' do
        expect(listener.start(tools)).to eq({})
        sleep 0.1

        expect(client.attempts.size).to eq(1)
      end
    end

    context 'with a server that does not know the method' do
      let(:script) do
        lambda do |_attempt, notify|
          notify[acknowledgment]
          raise RubyLLM::MCP::Error.new('Method not found', code: -32_601)
        end
      end

      it 'stops' do
        listener.start(tools)
        sleep 0.1

        expect(client.attempts.size).to eq(1)
      end
    end
  end

  context 'with a process that stops reading' do
    let(:client) { RubyLLM::MCP::Client.new(transport) }
    let(:listener) { described_class.new(client, name: 'files', timeout: 20, &callback) }
    let(:transport) do
      script = <<~RUBY
        require 'json'
        $stdout.sync = true
        discover = JSON.parse($stdin.gets)
        puts JSON.generate(id: discover['id'], result: { supportedVersions: ['2026-07-28'] })
        listen = JSON.parse($stdin.gets)
        meta = { 'io.modelcontextprotocol/subscriptionId' => listen['id'] }
        params = { _meta: meta, notifications: { toolsListChanged: true } }
        puts JSON.generate(method: 'notifications/subscriptions/acknowledged', params:)
        sleep
      RUBY
      RubyLLM::MCP::Stdio.new([RbConfig.ruby, '-e', script], timeout: 60)
    end

    before { stub_const('RubyLLM::MCP::Stdio::SHUTDOWN_GRACE', 0.2) }

    after { transport.close }

    it 'stops instead of subscribing again' do
      listener.start(tools)
      thread = listener.instance_variable_get(:@worker)
      stdin = transport.instance_variable_get(:@stdin)
      nil until stdin.write_nonblock('x' * 65_536, exception: false) == :wait_writable
      nil until stdin.write_nonblock('x', exception: false) == :wait_writable

      listener.stop

      expect(thread.join(10)).to be(thread)
    ensure
      process = transport.instance_variable_get(:@process)
      Process.kill('KILL', process.pid) if thread&.alive? && process
      thread&.join(10)
    end
  end
end
