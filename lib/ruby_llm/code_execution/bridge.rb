# frozen_string_literal: true

require 'json'

module RubyLLM
  class CodeExecution
    # Carries the tool calls of a sandboxed program to the chat as files:
    # the program writes each request into a directory of its own, and
    # finds the reply in one it can only read. Files work in every sandbox,
    # where Landlock refuses sockets on Linux before 7.1.
    #
    # The program is not trusted, so a request is opened without following
    # links or waiting on a pipe, and replies are never written where the
    # program could have placed a link.
    class Bridge # :nodoc:
      MAX_REQUEST = 1024 * 1024
      MAX_BATCH = 1000
      INTERVAL = 0.005
      NAME = /\A(\h{32})\.json\z/
      OPEN_FLAGS = %i[RDONLY BINARY NOFOLLOW NONBLOCK].sum do |flag|
        File.const_defined?(flag) ? File.const_get(flag) : 0
      end
      MALFORMED = { 'error' => 'A tool call takes a name and named arguments, in at most 1 MB of JSON' }.freeze
      UNWRITABLE = { 'error' => "The tool's result cannot be written as JSON" }.freeze

      Request = Struct.new(:id, :name, :arguments, :bridge) do
        def reply(reply) = bridge.reply(id, reply)
      end

      attr_reader :requests, :replies

      def initialize(requests, replies, events)
        @requests = requests
        @replies = replies
        @events = events
        @seen = []
        @reader = Thread.new { read_requests }
        @reader.report_on_exception = false
      end

      def reply(id, reply)
        path = File.join(replies, "#{id}.json")
        File.write("#{path}.new", json(reply))
        File.rename("#{path}.new", path)
      end

      def close
        @reader.kill.join
      end

      private

      def read_requests
        loop do
          arrived.each { |name| receive(name) }
          sleep INTERVAL
        end
      rescue StandardError => e
        @events << [:failed, e]
      end

      # A name that cannot be deleted, such as a directory's, is read once.
      def arrived
        names = Dir.each_child(requests).lazy.grep(NAME).first(MAX_BATCH)
        fresh = names - @seen
        @seen = names
        fresh.sort_by { |name| [written_at(name), name] }
      end

      def written_at(name)
        File.lstat(File.join(requests, name)).mtime
      rescue SystemCallError
        Time.at(0)
      end

      def receive(name)
        id = name[NAME, 1]
        call = parse(read(File.join(requests, name)))
        call ? @events << Request.new(id, *call, self) : reply(id, MALFORMED)
      end

      def read(path)
        File.open(path, OPEN_FLAGS) { |file| file.read(MAX_REQUEST + 1) if file.stat.file? }
      rescue SystemCallError
        nil
      ensure
        delete(path)
      end

      def delete(path)
        File.unlink(path)
      rescue SystemCallError
        nil
      end

      def parse(text)
        return if text.nil? || text.bytesize > MAX_REQUEST

        name, arguments = JSON.parse(text.force_encoding(Encoding::UTF_8)).values_at('name', 'arguments')
        [name, arguments] if name.is_a?(String) && arguments.is_a?(Hash)
      rescue JSON::ParserError, TypeError, NoMethodError, ArgumentError
        nil
      end

      def json(reply)
        JSON.generate(reply)
      rescue JSON::GeneratorError
        JSON.generate(UNWRITABLE)
      end
    end
  end
end
