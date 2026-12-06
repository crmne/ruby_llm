# frozen_string_literal: true

module RubyLLM
  module Support
    # Lets work that runs inside a chat operation, such as a tool waiting on
    # a remote server, stop when the chat is cancelled. The chat installs a
    # checkpoint for the current fiber; #check raises CancelledError once
    # the chat has been cancelled.
    module Cancellation # :nodoc:
      KEY = :ruby_llm_cancellation_checkpoint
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
      # With +interruptible: true+, the checkpoint is also read on a timer,
      # so a request that waits on a server stops before its next chunk.
      def nest(checkpoint, interruptible: false, &)
        around = Fiber[KEY]
        active = true
        nested = lambda do
          next unless active

          around&.call
          checkpoint.call
        end
        if interruptible
          supervise(nested) { watch(nested, &) }
        else
          watch(nested, &)
        end
      ensure
        active = false
      end

      # Reads +checkpoint+ every CHECK_INTERVAL seconds in a thread of its
      # own and raises CancelledError in the thread running the block, so
      # work blocked on a server stops before its next chunk.
      # ::uninterrupted defers the raise where that work must finish first.
      # A fiber scheduler leaves the checkpoint to the work itself, as a
      # raise cannot be aimed at the fiber that waits.
      def supervise(checkpoint)
        return yield if Fiber.scheduler

        thread = Thread.current
        active = true
        watcher = Thread.new do
          while active
            sleep CHECK_INTERVAL
            checkpoint.call
          end
        rescue CancelledError
          thread.raise(CancelledError) if active
        rescue StandardError
          nil
        end
        watcher.report_on_exception = false
        yield
      ensure
        Thread.handle_interrupt(CancelledError => :never) do
          active = false
          watcher&.kill
          watcher&.join
        end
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
