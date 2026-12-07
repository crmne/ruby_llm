# frozen_string_literal: true

module RubyLLM
  module Support
    # Lets work that runs inside a chat operation, such as a tool waiting on
    # a remote server, stop when the chat is cancelled. The chat installs a
    # checkpoint for the current fiber; #check raises CancelledError once
    # the chat has been cancelled.
    module Cancellation # :nodoc:
      KEY = :ruby_llm_cancellation_checkpoint
      WATCHER = :ruby_llm_cancellation_watcher
      CHECK_INTERVAL = 0.1
      DEFERRABLE_ASYNC = Gem::Version.new('2.15.3')

      module_function

      def watch(checkpoint)
        previous = Fiber[KEY]
        Fiber[KEY] = checkpoint
        yield
      ensure
        Fiber[KEY] = previous
      end

      # Watches +checkpoint+ along with the one around it until the block
      # returns, after which a thread that outlives it stops for neither.
      def nest(checkpoint, &)
        around = Fiber[KEY]
        active = true
        nested = lambda do
          next unless active

          around&.call
          checkpoint.call
        end
        watch(nested, &)
      ensure
        active = false
      end

      def check
        Fiber[KEY]&.call
      end

      # Runs the block to its end even when CancelledError is raised in its
      # thread, or its Async task is stopped, and lets either happen after.
      # Async defers a stop reliably from DEFERRABLE_ASYNC on.
      def uninterrupted(&block)
        task = defined?(Async::Task) && Gem.loaded_specs.fetch('async').version >= DEFERRABLE_ASYNC &&
               Async::Task.current?
        Thread.handle_interrupt(CancelledError => :never) { task ? task.defer_stop(&block) : yield }
      end

      # Calls the checkpoint from a thread of its own while the block runs,
      # since a request waiting on a server calls none, and raises
      # CancelledError where the calling thread blocks: never after the block
      # returns, nor inside #uninterrupted. Under a fiber scheduler the error
      # would reach the event loop, not the request's fiber, and off MRI it
      # ignores #uninterrupted, so a request there waits for its next
      # checkpoint.
      def interrupting(&block)
        checkpoint = Fiber[KEY]
        return yield unless checkpoint && interruptible?

        requester = Thread.current
        lock = Mutex.new
        finished = false
        stop = Queue.new # stopped, not killed: a database poll under way finishes
        watcher = nil
        Thread.handle_interrupt(CancelledError => :never) do
          # An error another thread raises waits until the watcher is in hand,
          # so the ensure below always stops it.
          Thread.handle_interrupt(Object => :never) do
            watcher = Thread.new do
              Thread.handle_interrupt(Object => :immediate) do
                check_until(stop, checkpoint) { lock.synchronize { requester.raise(CancelledError) unless finished } }
              end
            end
            watcher.name = 'ruby_llm cancellation watcher'
          end
          Thread.handle_interrupt(CancelledError => :on_blocking, &block)
        ensure
          Thread.handle_interrupt(Object => :never) do
            lock.synchronize { finished = true }
            stop << true
          end
          watcher&.join
          discard_pending_cancellation
        end
      end

      # Calls +checkpoint+ every CHECK_INTERVAL until +stop+ has an entry, and
      # yields once it raises CancelledError.
      def check_until(stop, checkpoint)
        Fiber[WATCHER] = true
        until stop.pop(timeout: CHECK_INTERVAL)
          begin
            checkpoint.call
          rescue CancelledError
            yield
            break
          rescue StandardError
            nil # the calling thread meets it at its own checkpoints
          end
        end
      end

      def interruptible?
        RUBY_ENGINE == 'ruby' && !(Fiber.scheduler && !Fiber.blocking?)
      end

      # Whether the caller runs in the thread that #interrupting starts, which
      # polls without the connection settings of the work it watches.
      def watcher?
        Fiber[WATCHER] == true
      end

      def discard_pending_cancellation
        Thread.handle_interrupt(CancelledError => :immediate) { Thread.pass } if Thread.pending_interrupt?
      rescue CancelledError
        nil
      end

      def pause(seconds)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        loop do
          check
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break unless remaining.positive?

          sleep [remaining, CHECK_INTERVAL].min
        end
      end
    end
  end
end
