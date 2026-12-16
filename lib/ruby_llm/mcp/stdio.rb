# frozen_string_literal: true

require 'io/wait'
require 'open3'
require 'shellwords'

module RubyLLM
  class MCP
    # stdio. The server is a child process that reads one JSON-RPC message
    # per line on stdin and writes one per line on stdout. Reads and writes
    # never block past the deadline, even on a partial line. A message
    # written only in part ends the process. It starts on the
    # first request, restarts after it exits, and handles one request at a
    # time. Its stderr is the parent's. A server that predates 2026-07-28
    # keeps its session for the life of its process, so after a restart its
    # requests raise SessionExpired until the client initializes it again.
    # The process inherits only INHERITED_ENV from the application, and +env+
    # adds to and overrides those: a Hash, or a callable that returns one,
    # called each time the process starts. Where the platform has process
    # groups the server leads its own, so stopping it reaches the processes
    # it started. Windows has neither groups nor a request to stop, so a
    # server still running after the grace period is killed there.
    #
    # Subscriptions share the channel, so whichever thread reads a message
    # that belongs to one hands it to the subscription's listener: a
    # request waiting for its answer, or the listener itself while no
    # request reads. Handing it over wakes the listener, even one already
    # waiting for output that the request then read. A listener stops when
    # CancelledError is raised in its thread, or its Async task is stopped,
    # so it reads and writes with that deferred.
    class Stdio # :nodoc:
      # Raised when the server's process does not start, exits, or does not
      # answer in time.
      class Unavailable < Error # :nodoc:
      end

      SHUTDOWN_GRACE = 2
      SHUTDOWN_CHECK = 0.05
      CHECK_INTERVAL = 0.5
      WRITE_CHECK = 0.01
      SUBSCRIPTION_ID = 'io.modelcontextprotocol/subscriptionId'
      INHERITED_ENV = %w[
        GEM_HOME GEM_PATH HOME LANG LC_ALL LC_CTYPE LOGNAME PATH SHELL TERM TMPDIR USER
        APPDATA COMSPEC HOMEDRIVE HOMEPATH LOCALAPPDATA PATHEXT PROCESSOR_ARCHITECTURE
        PROGRAMDATA PROGRAMFILES PROGRAMFILES(X86) PROGRAMW6432 SYSTEMDRIVE SYSTEMROOT
        TEMP TMP USERNAME USERPROFILE WINDIR
      ].freeze

      # The messages of the subscription opened by request +id+, or with no
      # +id+, the changes a server that predates subscriptions announces.
      # Each message delivered also writes to +wake+, so +woken+ turns
      # readable for a listener waiting on the server's output.
      Subscription = Struct.new(:id, :messages, :woken, :wake) do
        def self.open(id)
          new(id, Queue.new, *IO.pipe)
        end

        def deliver(message)
          messages.push(message)
          wake.write_nonblock('.', exception: false)
        end

        def close
          woken.close
          wake.close
        end

        def claims?(message)
          return !message.key?('id') && Client::CHANGES.include?(message['method']) if id.nil?

          params = message['params'].is_a?(Hash) ? message['params'] : {}
          params.dig('_meta', SUBSCRIPTION_ID) == id || answer?(message) ||
            (message['method'] == 'notifications/cancelled' && params['requestId'] == id)
        end

        def answer?(message)
          !id.nil? && message['id'] == id && !message.key?('method')
        end
      end

      # The session of a server that predates 2026-07-28: the process it was initialized in, or +nil+.
      attr_reader :session

      def initialize(command, env: {}, directory: nil, timeout: nil, config: RubyLLM.config)
        @command = Array(command).map(&:to_s)
        @env = env
        @directory = directory&.to_s
        @timeout = timeout || config.request_timeout
        @lock = Mutex.new
        @subscriptions = []
      end

      def request(message, version: nil, timeout: nil, **, &)
        @lock.synchronize do
          check_session(version)
          start unless @process&.alive?
          deadline = monotonic_now + (timeout || @timeout)
          write(message, deadline)
          @session = @process if message[:method] == 'initialize'
          await(message[:id], deadline, &)
        end
      end

      def notify(message, **)
        @lock.synchronize do
          write(message)
          route_buffered
        end
        nil
      end

      def cancel(notification, **)
        @lock.synchronize do
          next unless @process&.alive?

          Support::Cancellation.watch(nil) { write(notification, monotonic_now + SHUTDOWN_GRACE) }
        end
        nil
      rescue Unavailable
        nil
      end

      def listen(message, **)
        subscription = Subscription.open(message&.dig(:id))
        begin
          process = uninterrupted { @lock.synchronize { subscribe(subscription, message) } }
          routed = nil
          loop do
            while (reply = routed || subscription.messages.pop(timeout: 0))
              routed = nil
              return reply if subscription.answer?(reply)

              yield reply
            end
            raise Unavailable, "#{name} exited" unless @process.equal?(process)

            routed = receive(subscription)
          end
        ensure
          uninterrupted { @lock.synchronize { @subscriptions.delete(subscription) } }
          subscription.close
        end
      end

      def close
        @lock.synchronize { stop }
      end

      private

      def check_session(version)
        return if version.nil? || version == Client::VERSION || (@process&.alive? && @process.equal?(@session))

        raise SessionExpired.new("#{name} exited", session: @session)
      end

      def subscribe(subscription, message)
        raise Unavailable, "#{name} exited" unless message || @process&.alive?

        @subscriptions << subscription
        write(message) if message
        @process
      end

      def receive(subscription)
        read = uninterrupted do
          next false unless @lock.try_lock

          begin
            drain
          ensure
            @lock.unlock
          end
          true
        end
        return subscription.messages.pop(timeout: CHECK_INTERVAL) unless read

        wait_for_output(subscription)
        nil
      rescue IOError
        raise Unavailable, "#{name} exited"
      end

      def wait_for_output(subscription)
        IO.select([@stdout, subscription.woken], nil, nil, CHECK_INTERVAL)
        subscription.woken.read_nonblock(4096, exception: false)
      end

      def drain
        loop do
          route_buffered
          return unless fill
        end
      end

      def route_buffered
        while (line = @buffer.slice!(/\A[^\n]*\n/))
          message = parse(line)
          handled?(message) if message
        end
      end

      def handled?(message, deadline = nil)
        return true if route(message)
        return false unless message.key?('method') && message.key?('id')

        answer(message, deadline)
        true
      end

      def route(message)
        subscription = @subscriptions.find { |candidate| candidate.claims?(message) }
        subscription&.deliver(message)
        subscription
      end

      def uninterrupted(&)
        Support::Cancellation.uninterrupted(&)
      end

      def await(id, deadline)
        loop do
          reply = read(deadline)
          return reply if reply['id'] == id && !reply.key?('method')

          yield reply if !handled?(reply, deadline) && reply.key?('method') && block_given?
        end
      end

      def write(message, deadline = nil)
        start unless @process&.alive?
        write_line("#{JSON.generate(message)}\n".b, deadline || (monotonic_now + @timeout))
      end

      def write_line(line, deadline)
        written = 0
        while written < line.bytesize
          remaining_wait(deadline) if written.positive?
          written += write_chunk(line.byteslice(written..), deadline)
        end
      rescue Errno::EPIPE, IOError
        exited
      ensure
        stop if written.positive? && written < line.bytesize
      end

      # Reads meanwhile, since a server blocked on a full stdout reads
      # nothing more.
      def write_chunk(line, deadline)
        loop do
          count = @stdin.write_nonblock(line, exception: false)
          return count unless count == :wait_writable

          fill if readable_before_write?(remaining_wait(deadline))
        end
      end

      # Windows reports a full pipe as writable.
      def readable_before_write?(wait)
        return @stdout.wait_readable([wait, WRITE_CHECK].min) if Gem.win_platform?

        readable, = IO.select([@stdout], [@stdin], nil, wait)
        readable&.any?
      end

      def read(deadline)
        loop do
          message = parse(next_line(deadline))
          return message if message
        end
      end

      def parse(line)
        line = line.dup.force_encoding(Encoding::UTF_8).scrub
        return if line.strip.empty?

        message = JSON.parse(line)
        message if message.is_a?(Hash)
      rescue JSON::ParserError
        RubyLLM.logger.debug { "#{name} wrote a line that is not JSON" }
        nil
      end

      def next_line(deadline)
        loop do
          line = @buffer.slice!(/\A[^\n]*\n/)
          return line if line

          fill if @stdout.wait_readable(remaining_wait(deadline))
        end
      end

      def remaining_wait(deadline)
        remaining = deadline - monotonic_now
        raise Unavailable, "#{name} did not answer in time" unless remaining.positive?

        Support::Cancellation.check
        [remaining, CHECK_INTERVAL].min
      end

      def fill
        chunk = @stdout.read_nonblock(65_536, exception: false)
        return if chunk == :wait_readable

        exited unless chunk
        @buffer << chunk
      end

      def exited
        stop
        raise Unavailable, "#{name} exited"
      end

      def answer(request, deadline)
        write(Client.reply(request), deadline)
      end

      def start
        options = @directory ? { chdir: @directory } : {}
        options[:pgroup] = true if groups?
        env = ENV.slice(*INHERITED_ENV).merge(environment)
        spawn(env, options)
        @buffer = +''
      end

      # JRuby raises nothing for a directory that does not exist.
      def spawn(env, options)
        raise Errno::ENOENT, @directory if @directory && !File.directory?(@directory)

        @stdin, @stdout, @process = Open3.popen2(env, *spawn_command, unsetenv_others: true, **options)
      rescue SystemCallError => e
        raise Unavailable, "#{name} could not start: #{e.message}"
      end

      def spawn_command
        return @command unless @command.one? && @command.first.b.match?(/\s/)

        path = executable_path(@command.first)
        return @command unless File.file?(path)

        # JRuby passes a lone executable to the shell even with an argv0 pair.
        return [Shellwords.escape(path)] if RUBY_ENGINE == 'jruby' && !Gem.win_platform?

        [[path, @command.first]]
      end

      def executable_path(path)
        return File.absolute_path(path, @directory) if Gem.win_platform?
        return path if File.absolute_path?(path)

        path = File.join(@directory, path) if @directory
        File.absolute_path?(path) ? path : File.join(Dir.pwd, path)
      end

      def environment
        variables = @env.respond_to?(:call) ? @env.call : @env
        variables.to_h { |key, value| [key.to_s, value.to_s] }
      end

      def stop
        return unless @process

        @stdin.close unless @stdin.closed?
        @stdout.close unless @stdout.closed?
        @process.join(SHUTDOWN_GRACE)
        terminate if groups? || @process.alive?
        @process = nil
        @buffer.clear
      end

      def terminate
        return signal('KILL') unless groups?

        signal('TERM')
        signal('KILL') unless exited?
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      def exited?
        deadline = monotonic_now + SHUTDOWN_GRACE
        while monotonic_now < deadline
          signal(0)
          sleep SHUTDOWN_CHECK
        end
        false
      rescue Errno::ESRCH, Errno::EPERM
        true
      end

      def signal(signal)
        Process.kill(signal, groups? ? -@process.pid : @process.pid)
      end

      def groups?
        !Gem.win_platform?
      end

      def name
        File.basename(@command.first.to_s)
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
