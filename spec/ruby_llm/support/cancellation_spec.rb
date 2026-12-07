# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Support::Cancellation do
  it 'passes checkpoints to child fibers' do
    checks = []

    described_class.watch(-> { checks << :checked }) do
      Fiber.new { described_class.check }.resume
    end

    expect(checks).to eq([:checked])
  end

  it 'passes checkpoints to async child tasks' do
    checks = []

    in_reactor do |task|
      described_class.watch(-> { checks << :checked }) do
        task.async { described_class.check }.wait
      end
    end

    expect(checks).to eq([:checked])
  end

  it 'checks the current cancellation signal after a child has started' do
    cancelled = false
    child = nil

    in_reactor do |task|
      task.with_timeout(2) do
        require 'async/queue'
        release = Async::Queue.new
        described_class.watch(-> { raise RubyLLM::CancelledError if cancelled }) do
          child = task.async do
            release.dequeue
            described_class.check
          end
          cancelled = true
          release << true

          expect { child.wait }.to raise_error(RubyLLM::CancelledError)
        end
      end
    end

    expect(child).not_to be_alive
  end

  it 'restores nested checkpoints after errors and clears the outer scope' do
    checks = []

    described_class.watch(-> { checks << :outer }) do
      expect do
        described_class.watch(-> { checks << :inner }) do
          described_class.check
          raise 'failure'
        end
      end.to raise_error(RuntimeError, 'failure')
      described_class.check
    end
    described_class.check

    expect(checks).to eq(%i[inner outer])
  end

  it 'isolates checkpoint overrides in sibling fibers' do
    checks = []

    described_class.watch(-> { checks << :parent }) do
      first = Fiber.new do
        described_class.watch(-> { checks << :first }) do
          Fiber.yield
          described_class.check
        end
        described_class.check
      end
      second = Fiber.new { described_class.check }
      first.resume
      second.resume
      first.resume
      described_class.check
    end

    expect(checks).to eq(%i[parent first parent parent])
  end

  it 'respects children that explicitly disable storage inheritance' do
    checks = []

    described_class.watch(-> { checks << :parent }) do
      Fiber.new(storage: nil) { described_class.check }.resume
    end

    expect(checks).to be_empty
  end

  it 'keeps the checkpoint inherited when a fiber was created' do
    checks = []
    child = described_class.watch(-> { checks << :parent }) { Fiber.new { described_class.check } }

    child.resume
    described_class.check

    expect(checks).to eq([:parent])
  end

  describe '.nest' do
    it 'checks the outer checkpoint before its own' do
      checks = []

      described_class.nest(-> { checks << :outer }) do
        described_class.nest(-> { checks << :inner }) { described_class.check }
      end

      expect(checks).to eq(%i[outer inner])
    end

    it 'checks nothing in a thread that outlives the block' do
      checks = []
      finished = Queue.new
      thread = described_class.nest(-> { checks << :outer }) do
        Thread.new { finished.pop.then { described_class.check } }
      end
      finished << true
      thread.join

      expect(checks).to be_empty
    end
  end

  describe '.interrupting' do
    before { skip 'interrupting needs MRI' unless RUBY_ENGINE == 'ruby' }

    it 'raises CancelledError where the block waits, once the checkpoint does' do
      cancelled = false
      waiting = Queue.new
      canceller = Thread.new do
        waiting.pop
        cancelled = true
      end

      expect do
        Timeout.timeout(5) do
          described_class.watch(-> { raise RubyLLM::CancelledError if cancelled }) do
            described_class.interrupting do
              waiting << true
              Queue.new.pop
            end
          end
        end
      end.to raise_error(RubyLLM::CancelledError)
      canceller.join
    end

    # Whether the block turned true within +seconds+, passing the thread
    # between tries without blocking it.
    def within?(seconds = 5)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      Thread.pass until (met = yield) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      met ? true : false
    end

    it 'returns what the block returned when the checkpoint raises after it returns' do
      requester = Thread.current
      entered = Queue.new
      returned = Queue.new
      finished = nil
      checkpoint = lambda do
        entered << true
        # parked on the watcher, so the block is finished
        finished = returned.pop(timeout: 5) && within? { requester.stop? }
        raise RubyLLM::CancelledError
      end

      result = described_class.watch(checkpoint) do
        described_class.interrupting do
          entered.pop(timeout: 5)
          returned << true
          :answered
        end
      end

      expect(finished).to be(true)
      expect(result).to eq(:answered)
      expect(Thread.pending_interrupt?).to be(false)
    end

    it 'drops a cancellation queued as the block returns' do
      queued = nil
      result = described_class.watch(-> { raise RubyLLM::CancelledError }) do
        described_class.interrupting do
          queued = within? { Thread.pending_interrupt? } # queued, not delivered: the block never blocks
          :answered
        end
      end

      expect(queued).to be(true)
      expect(result).to eq(:answered)
      expect(Thread.pending_interrupt?).to be(false)
    end

    it 'stops its watcher when an error from another thread lands as the watcher starts' do
      watchers = []
      allow(Thread).to receive(:new).and_wrap_original do |original, *args, &body|
        original.call(*args, &body).tap do |thread|
          watchers << thread
          Thread.current.raise(Timeout::Error) # as an enclosing Timeout.timeout would
        end
      end

      expect do
        described_class.watch(-> {}) { described_class.interrupting { :answered } }
      end.to raise_error(Timeout::Error)
      expect(watchers.sole.join(5)).to eq(watchers.sole)
    ensure
      watchers.each(&:kill)
    end

    it 'stops its watcher when an error from another thread lands as the block ends' do
      watchers = []
      allow(Thread).to receive(:new).and_wrap_original do |original, *args, &body|
        original.call(*args, &body).tap { |thread| watchers << thread }
      end
      requester = Thread.current
      allow(Mutex).to receive(:new).and_wrap_original do |original|
        original.call.tap do |lock|
          allow(lock).to receive(:synchronize).and_wrap_original do |synchronize, &body|
            Thread.current.raise(Timeout::Error) if Thread.current == requester # as Timeout.timeout would
            synchronize.call(&body)
          end
        end
      end

      expect do
        described_class.watch(-> {}) { described_class.interrupting { :answered } }
      end.to raise_error(Timeout::Error)
      expect(watchers.sole.join(5)).to eq(watchers.sole)
    ensure
      watchers.each(&:kill)
    end

    it 'passes on an error from another thread that lands before its watcher starts' do
      landed = false
      allow(Thread).to receive(:handle_interrupt).and_wrap_original do |original, masks, &body|
        if masks == { Object => :never } && !landed
          landed = true
          raise Timeout::Error # as an enclosing Timeout.timeout would
        end

        original.call(masks, &body)
      end
      allow(Thread).to receive(:new).and_call_original

      expect do
        described_class.watch(-> {}) { described_class.interrupting { :answered } }
      end.to raise_error(Timeout::Error)
      expect(Thread).not_to have_received(:new)
    end

    it 'keeps watching after the checkpoint raises another error' do
      calls = 0
      checkpoint = lambda do
        calls += 1
        raise(calls == 1 ? 'database busy' : RubyLLM::CancelledError)
      end

      expect do
        Timeout.timeout(5) { described_class.watch(checkpoint) { described_class.interrupting { Queue.new.pop } } }
      end.to raise_error(RubyLLM::CancelledError)
      expect(calls).to eq(2)
    end
  end

  describe '.uninterrupted' do
    it 'finishes the block before CancelledError raised in its thread' do
      steps = Queue.new
      release = Queue.new
      thread = Thread.new do
        described_class.uninterrupted do
          steps << :started
          sleep 0.01 while release.empty?
          steps << :finished
        end
        steps << :after
      rescue RubyLLM::CancelledError
        steps << :cancelled
      end
      steps.pop
      thread.raise(RubyLLM::CancelledError)
      release << true
      thread.join

      expect(Array.new(steps.size) { steps.pop }).to eq(%i[finished cancelled])
    end

    it 'finishes the block before its Async task stops' do
      steps = []
      in_reactor do |reactor|
        if Gem.loaded_specs.fetch('async').version < described_class::DEFERRABLE_ASYNC
          skip 'async defers a stop reliably from 2.15.3'
        end

        task = reactor.async do
          described_class.uninterrupted do
            steps << :started
            sleep 0.1
            steps << :finished
          end
          steps << :after
        end
        task.stop
        task.wait
      end

      expect(steps).to eq(%i[started finished])
    end
  end
end
