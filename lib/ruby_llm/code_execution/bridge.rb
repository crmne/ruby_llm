# frozen_string_literal: true

require 'json'
require 'socket'

module RubyLLM
  class CodeExecution
    # The socket a sandboxed program calls the chat's tools through. It
    # needs no network, only a directory the program can write to. Each
    # request becomes an event for the Program that supervises the run, and
    # its connection waits for the reply.
    class Bridge # :nodoc:
      MAX_REQUEST = 1024 * 1024
      MAX_PATH = 100
      SOCKET = 'tools'

      Request = Struct.new(:name, :arguments, :replies) do
        def reply(reply)
          replies << reply
        end
      end

      attr_reader :path

      def initialize(directory, events)
        @path = File.join(directory, SOCKET)
        verify
        @events = events
        @connections = []
        @lock = Mutex.new
        @server = UNIXServer.new(@path)
        File.chmod(0o600, @path)
        @acceptor = quiet_thread { accept }
      end

      def close
        @acceptor.kill.join
        @server.close
        connections = @lock.synchronize { @connections.dup }
        connections.each { |thread| thread.kill.join }
      end

      private

      def verify
        raise ConfigurationError, 'Code cannot call tools on this platform' unless defined?(UNIXServer)
        return if @path.bytesize <= MAX_PATH

        raise ConfigurationError, "The temporary directory #{Dir.tmpdir} has too long a path for code to call " \
                                  'tools from. Set TMPDIR to a shorter one'
      end

      def accept
        loop do
          socket = @server.accept
          @lock.synchronize do
            @connections.select!(&:alive?)
            @connections << quiet_thread { serve(socket) }
          end
        end
      end

      def serve(socket)
        line = socket.gets("\n", MAX_REQUEST)
        return unless line

        request = read(line)
        reply = { 'error' => 'A tool call takes a name and named arguments, in at most 1 MB of JSON' }
        if request
          @events << request
          reply = request.replies.pop
        end
        socket.puts(JSON.generate(reply))
      rescue SystemCallError, IOError
        nil
      ensure
        socket.close
      end

      def read(line)
        name, arguments = JSON.parse(line).values_at('name', 'arguments')
        Request.new(name, arguments, Queue.new) if name.is_a?(String) && arguments.is_a?(Hash)
      rescue JSON::ParserError, TypeError, NoMethodError, ArgumentError
        nil
      end

      def quiet_thread(&)
        Thread.new(&).tap { |thread| thread.report_on_exception = false }
      end
    end
  end
end
