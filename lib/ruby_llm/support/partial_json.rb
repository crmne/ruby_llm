# frozen_string_literal: true

require 'json'
require 'strscan'

module RubyLLM
  module Support
    # Reads JSON that a stream has cut off part way through. Open objects,
    # arrays, and strings close where the text ends, a number keeps the
    # digits that arrived, and a key whose value hasn't started, or a
    # literal half written, is left out. Returns +nil+ for text that is not
    # JSON, has no value yet, or nests deeper than JSON.parse allows.
    #
    #   PartialJSON.parse('{"name": "Ali') # => {"name" => "Ali"}
    #
    class PartialJSON # :nodoc:
      class Invalid < StandardError; end

      MISSING = Object.new.freeze
      MAX_NESTING = 100
      LITERALS = { 'true' => true, 'false' => false, 'null' => nil }.freeze
      STRING = /"(?:[^"\\]|\\.)*"/m
      OPEN_STRING = /"(?:[^"\\]|\\.)*/m
      EXPONENT_PREFIX = /[eE][+-]?\d*/
      NUMBER_PREFIX = /-?(?:\d+(?:\.(?:\d+#{EXPONENT_PREFIX}?)?|#{EXPONENT_PREFIX})?)?/
      NUMBER = /\A-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/
      WHOLE_NUMBER = /#{NUMBER}\z/
      UNFINISHED_ESCAPE = /(?:\A|[^\\])(?:\\\\)*\K(?:\\u[dD][89abAB]\h\h)?(?:\\u\h{0,3})?\z/

      def self.parse(text)
        new(text).parse if text.valid_encoding? && text.encoding.ascii_compatible?
      end

      def initialize(text)
        @scanner = StringScanner.new(text)
        @depth = 0
      end

      def parse
        value = read_value
        value unless value.equal?(MISSING) || !at_end?
      rescue Invalid, JSON::ParserError
        nil
      end

      private

      def read_value
        skip_space
        case @scanner.peek(1)
        when '{' then read_container({}, /\}/) { |object| read_member(object) }
        when '[' then read_container([], /\]/) { |array| read_into(array, array.length) }
        when '"' then read_string
        when '-', '0'..'9' then read_number
        else read_literal
        end
      end

      def read_container(container, close)
        @scanner.getch
        @depth += 1
        raise Invalid if @depth > MAX_NESTING
        return container if at_end? || @scanner.skip(close)

        loop do
          yield container
          return container if at_end? || @scanner.skip(close)
          raise Invalid unless @scanner.skip(/,/)
        end
      ensure
        @depth -= 1
      end

      def read_member(object)
        return if at_end?
        raise Invalid unless @scanner.peek(1) == '"'

        key = read_string
        return if at_end?
        raise Invalid unless @scanner.skip(/:/)

        read_into(object, key)
      end

      def read_into(container, key)
        value = read_value
        container[key] = value unless value.equal?(MISSING)
      end

      def read_string
        return JSON.parse(@scanner.matched) if @scanner.scan(STRING)

        text = @scanner.scan(OPEN_STRING).sub(UNFINISHED_ESCAPE, '')
        @scanner.terminate
        JSON.parse("#{text}\"")
      end

      def read_number
        token = @scanner.scan(NUMBER_PREFIX)
        return JSON.parse(token) if token.match?(WHOLE_NUMBER)
        raise Invalid unless @scanner.eos?

        digits = token[NUMBER]
        digits ? JSON.parse(digits) : MISSING
      end

      def read_literal
        token = @scanner.scan(/[a-z]*/)
        return LITERALS[token] if LITERALS.key?(token)
        raise Invalid unless @scanner.eos? && LITERALS.keys.any? { |word| word.start_with?(token) }

        MISSING
      end

      def at_end?
        skip_space
        @scanner.eos?
      end

      def skip_space
        @scanner.skip(/[ \t\r\n]*/)
      end
    end
  end
end
