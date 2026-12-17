# frozen_string_literal: true

module RubyLLM
  class MCP
    # Keeps a subscription to a server's changes open in a thread of its
    # own, or with +concurrency: :fibers+ in an Async task that is a child
    # of the caller's, so the notifications reach the MCP while chats and
    # requests go on. #start returns once the server acknowledges the
    # subscription. #listen keeps it open in the caller's thread or fiber
    # instead, and returns when the server ends the subscription for good.
    # When a stream ends, the listener subscribes again after a delay that
    # starts at a second and doubles up to a minute, and gives up when the
    # server agrees to send nothing or does not know the method. Changes
    # made in between are lost, so once the server acknowledges again, the
    # +resumed+ callable receives what the listener listens to, one list,
    # resource or task at a time, so one that fails does not keep the rest
    # from catching up.
    #
    # Stopping raises CancelledError in the listener's thread, or stops
    # its task. A listener in the caller stops only from there: after the
    # callback that stopped it, or when the caller unwinds. Callbacks run
    # with that deferred, so a stop never cuts one short, and inside the
    # Rails executor when Rails is loaded. The listener reports no
    # progress to a chat that started it. A forked child does not inherit
    # it, so it listens again only when started again.
    class Listener # :nodoc:
      RETRY_DELAY = 1
      MAX_RETRY_DELAY = 60
      STOP_TIMEOUT = 5
      MODES = %i[threads fibers].freeze
      class StopTimeout < StandardError # :nodoc:
      end

      # Returns the subscriptions/listen filter for the lists a server with
      # +capabilities+ announces changes to, +resources+ as URIs or
      # MCP::Resource objects, and +tasks+ as MCP::Task objects or IDs.
      def self.filter(capabilities, resources, tasks)
        lists = %w[tools prompts resources].select { |list| capabilities.dig(list, 'listChanged') }
        lists.to_h { |list| [:"#{list}ListChanged", true] }
             .merge(resourceSubscriptions: named(resources, :uri), taskIds: named(tasks, :id))
             .reject { |_change, listened| listened == [] }
      end

      def self.named(items, reader)
        items.map { |item| item.respond_to?(reader) ? item.public_send(reader) : item.to_s }
      end

      # Returns the mode +concurrency+ names: +true+ or +:threads+ for a
      # thread, +:fibers+ for an Async task, and +false+ for the caller.
      def self.concurrency(concurrency)
        return false if concurrency == false

        mode = concurrency == true ? :threads : concurrency.to_s.to_sym
        return mode if MODES.include?(mode)

        raise ArgumentError, "Unknown listen concurrency: #{concurrency.inspect}. " \
                             "Available modes: #{MODES.join(', ')}, false"
      end

      # The block #start received, which the MCP yields each change to.
      attr_reader :heard

      def initialize(client, name:, timeout:, resumed: nil, &on_notification)
        @client = client
        @name = name
        @timeout = timeout
        @resumed = resumed
        @on_notification = on_notification
        @control = Mutex.new
        @lock = Mutex.new
        @acknowledged = ConditionVariable.new
      end

      # Listens for +changes+, a subscriptions/listen filter, in
      # +concurrency+, instead of whatever the listener heard before, and
      # keeps +heard+ for the MCP. Returns the changes the server agreed to
      # send, or +nil+ when there is nothing to listen for. Raises Error
      # when the server will not send updates for a resource or task among
      # them, and ArgumentError for +:fibers+ outside an Async task.
      def start(changes, options = {}, concurrency: :threads, &heard)
        parent = reactor_task if concurrency == :fibers
        @control.synchronize do
          if running? && changes == @changes && concurrency == @concurrency && same_sign_in?(options) && !refuse(@state)
            @heard = heard
            next @state
          end

          replace(heard, options)
          launch(changes, concurrency, parent) unless changes.empty?
        end
      end

      def stop
        @control.synchronize { halt }
      end

      # Listens for +changes+ where it is called, instead of whatever the
      # listener heard before, until the server agrees to send nothing or
      # does not know the method, or a callback stops the listener. Raises
      # as #start does, and what kept the server from acknowledging.
      # Nothing but the caller can interrupt its wait, so unlike #start it
      # waits for the acknowledgment as long as the transport does.
      def listen(changes, options = {}, &heard)
        installed = @control.synchronize do
          replace(heard, options)
          return if changes.empty?

          prepare(changes, false)
          @caller = @worker = Fiber.current
        end
        here
      ensure
        @control.synchronize { release } if installed
      end

      private

      def running?
        @pid == Process.pid && @worker&.alive?
      end

      def reactor_task
        begin
          require 'async'
        rescue LoadError
          raise LoadError, "The 'async' gem is required to listen in fibers. " \
                           "Add `gem 'async', '>= 2.15.3'` to your Gemfile or use `concurrency: :threads`."
        end
        unless Gem.loaded_specs.fetch('async').version >= Support::Cancellation::DEFERRABLE_ASYNC
          raise LoadError, "The 'async' gem version 2.15.3 or newer is required to listen in fibers."
        end

        Async::Task.current? ||
          raise(ArgumentError, "#{@name} listens in fibers inside an Async task: " \
                               'call listen in Sync or Async, or use `concurrency: :threads`.')
      end

      def same_sign_in?(options)
        @options[:authorization]&.grant_id == options[:authorization]&.grant_id && current_sign_in?
      end

      def current_sign_in?
        authorization = @options[:authorization]
        !authorization || authorization.current?
      end

      def replace(heard, options)
        raise Error, "#{@name} listens in its caller: end that listen first" if @caller&.alive? && @pid == Process.pid

        halt
        @options = options
        @heard = heard
      end

      def prepare(changes, concurrency)
        @changes = changes
        @concurrency = concurrency
        @state = nil
        @pid = Process.pid
        @reactor = Thread.current
      end

      def launch(changes, concurrency, parent)
        prepare(changes, concurrency)
        @worker = parent ? parent.async { detached { run } } : thread
        listened = acknowledgment
      ensure
        halt if @worker && !listened
      end

      def inline?
        @worker.equal?(Fiber.current)
      end

      def release
        @worker = nil if inline?
        @caller = nil
      end

      def here
        begin
          cycle(inline: true)
        rescue CancelledError
          raise unless @state.is_a?(Exception) || !inline?
        end
        raise @state if @state.is_a?(Exception)
      end

      def thread
        Thread.new { detached { run } }.tap do |thread|
          thread.name = 'ruby_llm-mcp-listener'
          thread.report_on_exception = false
        end
      end

      def detached(&)
        Support::Cancellation.watch(nil) do
          Support::Instrumentation.with_workflow(nil) do
            Support::ProgressReporter.listen(nil) { Accounting::Usage.with_owner(nil, &) }
          end
        end
      end

      def acknowledgment
        settled = settle_within(@timeout)
        return @state if @state.is_a?(Hash)

        settled ? finish : halt
        raise @state if settled

        raise Error, "#{@name} did not acknowledge the subscription"
      end

      def settle_within(timeout)
        deadline = monotonic_now + timeout
        @lock.synchronize do
          until @state
            remaining = deadline - monotonic_now
            return false unless remaining.positive?

            @acknowledged.wait(@lock, remaining)
          end
          true
        end
      end

      def run
        cycle
      rescue CancelledError
        nil
      end

      def cycle(inline: false)
        delay = RETRY_DELAY
        loop do
          opened = monotonic_now
          ending = subscribe(inline)
          break if inline && !inline?
          break unless again?(ending) && current_sign_in?

          delay = RETRY_DELAY if monotonic_now - opened >= MAX_RETRY_DELAY
          pause(delay * (1 + rand) / 2, ending)
          break unless current_sign_in?

          delay = [delay * 2, MAX_RETRY_DELAY].min
        end
      end

      def pause(seconds, ending)
        reason = ending ? "stopped sending changes: #{ending.message}" : 'ended the subscription'
        RubyLLM.logger.warn { "#{@name} #{reason}; listening again in #{seconds.round(1)}s" }
        sleep(seconds)
      end

      def subscribe(inline)
        @client.listen(@changes, **@options) do |notification|
          receive(notification)
          raise CancelledError if inline && !inline?
        end
        nil
      rescue CancelledError
        raise
      rescue StandardError => e
        raise if inline && deadline?(e)

        e
      end

      def deadline?(error)
        defined?(Async::TimeoutError) && error.is_a?(Async::TimeoutError)
      end

      def ending?(error)
        error.is_a?(CancelledError) || deadline?(error)
      end

      def receive(notification)
        acknowledged = notification['method'] == Client::ACKNOWLEDGED
        listened = notification.dig('params', 'notifications') || {}
        resumed = acknowledged && @resumed && @state.is_a?(Hash)
        worker = @worker
        Support::Cancellation.uninterrupted do
          dispatch(@on_notification, notification)
          each_listened(listened) { |one| @worker.equal?(worker) && dispatch(@resumed, one) } if resumed
        end
        acknowledge(listened) if acknowledged
      end

      def each_listened(listened)
        listened.each do |kind, heard|
          heard.is_a?(Array) ? heard.each { |item| yield({ kind => [item] }) } : yield({ kind => heard })
        end
      end

      def acknowledge(listened)
        refusal = refuse(listened) unless @state.is_a?(Hash)
        settle(refusal || listened)
        raise CancelledError if refusal
      end

      def refuse(listened)
        missing = (Array(@changes[:resourceSubscriptions]) - Array(listened['resourceSubscriptions'])) +
                  (Array(@changes[:taskIds]) - Array(listened['taskIds']))
        Error.new("#{@name} does not send updates for #{missing.join(', ')}") unless missing.empty?
      end

      def dispatch(callback, argument)
        executor = defined?(Rails) && Rails.respond_to?(:application) && Rails.application&.executor
        executor ? executor.wrap { callback.call(argument) } : callback.call(argument)
      rescue StandardError => e
        raise if inline? && ending?(e)

        RubyLLM.logger.error { "#{@name} after_change callback failed: #{e.class}: #{e.message}" }
      end

      def again?(ending)
        unless @state.is_a?(Hash)
          settle(ending || Error.new("#{@name} ended the subscription before acknowledging it"))
          return false
        end

        !@state.empty? && !(ending.is_a?(Error) && ending.code == Client::METHOD_NOT_FOUND)
      end

      def settle(state)
        @lock.synchronize do
          @state = state
          @acknowledged.broadcast
        end
      end

      def halt
        worker = @worker
        return @worker = nil unless worker&.alive? && @pid == Process.pid
        raise Error, "#{@name} #{elsewhere(worker)}: stop it there" unless stoppable?(worker)

        @worker = nil
        case worker
        when Thread then interrupt(worker)
        when Fiber then nil
        else cancel(worker)
        end
      end

      def finish
        worker = @worker
        @worker = nil
        worker.is_a?(Thread) ? worker.join(STOP_TIMEOUT) : await(worker)
      end

      def stoppable?(worker)
        case worker
        when Thread then true
        when Fiber then worker.equal?(Fiber.current)
        else @reactor == Thread.current
        end
      end

      def elsewhere(worker)
        worker.is_a?(Fiber) ? 'listens in its caller' : "listens in another thread's Async task"
      end

      def interrupt(thread)
        thread.raise(CancelledError)
        thread.join(STOP_TIMEOUT) unless thread == Thread.current
      end

      def cancel(task)
        task.stop
        await(task) unless task.current?
      end

      def await(task)
        Async::Task.current?&.with_timeout(STOP_TIMEOUT, StopTimeout) { task.wait }
      rescue StopTimeout
        nil
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
