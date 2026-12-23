# frozen_string_literal: true

module RubyLLM
  class Chat
    module ToolConcurrency # :nodoc: all
      MODES = %i[threads fibers].freeze
      Result = Struct.new(:index, :tool_call, :value, :error, keyword_init: true)

      class << self
        attr_writer :worker_context
      end

      module_function

      # Runs +tool_calls+ in rounds split by the calls +exclusive+ picks
      # out. A round with a result +paused+ picks out stops the rounds
      # after it, which wait for that call to finish. +workers+ threads or
      # fibers share a round's calls; without it each call gets its own.
      def run(mode, tool_calls, exclusive: nil, paused: nil, workers: nil, on_result: nil, config: nil, &)
        rounds = rounds(tool_calls, exclusive)
        case mode
        when :threads
          run_with_threads(rounds, paused:, workers:, on_result:, config:, &)
        when :fibers
          run_with_fibers(rounds, paused:, workers:, on_result:, config:, &)
        end
      end

      # Groups the calls in the order the model gave them, so an exclusive
      # call waits for the calls before it and the calls after it wait for
      # it, as with a fair read-write lock.
      def rounds(tool_calls, exclusive)
        indexed = tool_calls.each_value.with_index.to_a
        return [indexed] unless exclusive

        indexed.chunk_while { |(first, _), (second, _)| !exclusive.call(first) && !exclusive.call(second) }.to_a
      end

      def run_with_threads(rounds, paused:, workers:, on_result:, config:, &execute)
        caller_context = capture_context
        workflow_context = Support::Instrumentation.current_workflow
        instrumentation_context = Support::Instrumentation.capture_context(config:)
        results = Array.new(rounds.sum(&:size))
        rounds.each do |round|
          queue = Queue.new
          threads = []
          jobs = jobs(round)
          pool_size(round, workers).times do
            thread = Thread.new do
              work_through(jobs, queue, workers) do |tool_call, index|
                capture_result(index, tool_call, caller_context, execute, workflow_context:, instrumentation_context:)
              end
            end
            thread.report_on_exception = false
            threads << thread
          end

          collect_results(queue.method(:pop), round.size, results, on_result:)
          break if paused?(round, results, paused)
        rescue Support::Cancellation::Expired => e
          Array(threads).each { |thread| thread.raise(e.class, e.message) }
          raise
        ensure
          threads&.each(&:join)
        end
        results
      end

      def run_with_fibers(rounds, paused:, workers:, on_result:, config:, &execute)
        require_async
        caller_context = capture_context
        contexts = { workflow_context: Support::Instrumentation.current_workflow,
                     instrumentation_context: Support::Instrumentation.capture_context(config:) }
        results = Array.new(rounds.sum(&:size))
        # Inside a reactor, Sync runs the block in the calling fiber, so
        # results persist with the caller's execution state and connection.
        Sync do |task|
          isolated(caller_context) do
            rounds.each do |round|
              run_fiber_round(task, round, results, caller_context, contexts, workers:, on_result:, &execute)
              break if paused?(round, results, paused)
            end
          end
        end
        results
      end

      def run_fiber_round(task, round, results, caller_context, contexts, workers:, on_result:, &execute)
        queue = Async::Queue.new
        tasks = []
        jobs = jobs(round)
        pool_size(round, workers).times do
          task.async do |child|
            tasks << child
            work_through(jobs, queue, workers) do |tool_call, index|
              capture_result(index, tool_call, caller_context, execute, **contexts)
            end
          end
        end

        collect_results(queue.method(:dequeue), round.size, results, on_result:)
      rescue Async::Stop, Support::Cancellation::Expired
        tasks&.each(&:stop)
        raise
      ensure
        tasks&.each(&:wait)
      end

      # Yields a callable that starts one call at once, beside those already
      # running, for calls that arrive one by one. Each finished call goes to
      # +done+ as a Result. Returns once every call started has finished.
      def open(mode, done:, config: nil, &)
        contexts = { workflow_context: Support::Instrumentation.current_workflow,
                     instrumentation_context: Support::Instrumentation.capture_context(config:) }
        mode == :fibers ? open_fibers(done, contexts, &) : open_threads(done, contexts, &)
      end

      def open_threads(done, contexts)
        threads = []
        caller_context = capture_context
        yield(lambda do |tool_call, &execute|
          threads << Thread.new do
            report(tool_call, done) { capture_result(0, tool_call, caller_context, execute, **contexts) }
          end
          threads.last.report_on_exception = false
        end)
      rescue Support::Cancellation::Expired => e
        threads.each { |thread| thread.raise(e.class, e.message) }
        raise
      ensure
        threads.each(&:join)
      end

      def report(tool_call, done)
        result = yield
      ensure
        done.call(result || Result.new(index: 0, tool_call:, error: thread_exited_error(tool_call)))
      end

      def open_fibers(done, contexts)
        require_async
        caller_context = capture_context
        Sync do |task|
          tasks = []
          isolated(caller_context) do
            yield(lambda do |tool_call, &execute|
              tasks << task.async { done.call(capture_result(0, tool_call, caller_context, execute, **contexts)) }
            end)
          end
        rescue Async::Stop, Support::Cancellation::Expired
          tasks.each(&:stop)
          raise
        ensure
          tasks.each(&:wait)
        end
      end

      def jobs(round)
        Queue.new.tap do |jobs|
          round.each { |job| jobs << job }
          jobs.close
        end
      end

      def pool_size(round, workers)
        [workers || round.size, round.size].min
      end

      # Takes one call, or with a pool every call it can get. A pool has
      # nobody left to run the calls behind one that raised or whose thread
      # exited, so they fail with the same error and the round still ends.
      def work_through(jobs, queue, pooled)
        while (job = jobs.pop)
          result = nil
          begin
            result = yield(*job)
          ensure
            result ||= Result.new(index: job.last, tool_call: job.first, error: thread_exited_error(job.first))
            queue << result
            fail_remaining(jobs, queue, result.error) if pooled && result.error
          end
          break unless pooled
        end
      end

      def fail_remaining(jobs, queue, error)
        while (job = jobs.pop)
          queue << Result.new(index: job.last, tool_call: job.first, error:)
        end
      end

      def require_async
        begin
          require 'async'
          require 'async/queue'
        rescue LoadError
          raise LoadError, "The 'async' gem is required for concurrent tool execution with fibers. " \
                           "Add `gem 'async', '>= 2.0'` to your Gemfile or use `concurrency: :threads`."
        end
        return if Gem.loaded_specs.fetch('async').version >= Gem::Version.new('2.0')

        raise LoadError, "The 'async' gem version 2.0 or newer is required for concurrent tool execution with fibers."
      end

      def paused?(round, results, paused)
        paused && round.any? { |_tool_call, index| paused.call(results[index].last) }
      end

      def collect_results(take, count, results, on_result:)
        errors = []

        count.times do
          result = take.call
          if result.error
            errors << result.error
          else
            results[result.index] = [result.tool_call, result.value]
            begin
              on_result&.call(result.tool_call, result.value)
            rescue StandardError => e
              errors << e
            end
          end
        end

        raise errors.first if errors.any?
      end

      def capture_result(index, tool_call, caller_context, execute, workflow_context:, instrumentation_context:)
        value = nil
        Support::Instrumentation.with_workflow(workflow_context) do
          Support::Instrumentation.with_context(instrumentation_context) do
            value = isolated(caller_context) { execute.call(tool_call) }
          end
        end
        Result.new(index:, tool_call:, value:)
      rescue Exception => e # rubocop:disable Lint/RescueException
        Result.new(index:, tool_call:, error: e)
      end

      def thread_exited_error(tool_call)
        Error.new("Tool #{tool_call.name} exited its thread without a result")
      end

      def capture_context
        [execution_context, @worker_context&.call]
      end

      # Rails gives a thread, and a fiber under fiber isolation, execution
      # state of its own: the block runs as its own unit of work, so its
      # connections return to the pool. A fiber sharing the caller's state
      # must not start one, whose completion resets the caller's Current
      # attributes. Unlike wrap, run! reports no errors: they reach the
      # caller, whose own executor reports what nothing rescues.
      def isolated((caller_context, wrap), &work)
        return yield if execution_context.equal?(caller_context)
        return with_executor(&work) unless wrap

        wrap.call { with_executor(&work) }
      end

      def with_executor
        executor = rails_executor
        return yield unless executor

        execution = executor.run!
        begin
          yield
        ensure
          execution.complete!
        end
      end

      def execution_context
        defined?(ActiveSupport::IsolatedExecutionState) ? ActiveSupport::IsolatedExecutionState.context : Thread.current
      end

      def rails_executor
        defined?(Rails) && Rails.respond_to?(:application) && Rails.application&.executor
      end

      private_class_method :rounds, :paused?, :open_threads, :report, :open_fibers, :run_with_threads, :run_with_fibers,
                           :run_fiber_round, :require_async,
                           :jobs, :pool_size, :work_through, :fail_remaining,
                           :collect_results, :capture_result, :thread_exited_error, :isolated,
                           :capture_context, :execution_context, :with_executor, :rails_executor
    end
  end
end
