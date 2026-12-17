# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Copilot
      # One version 4 JSON-RPC conversation with the CLI.
      class Exchange # :nodoc: all
        MAX_BYTES = 4 * 1024 * 1024

        def initialize(input, output)
          @input = input.binmode
          @output = output.binmode
          @budget = MAX_BYTES
        end

        def call(dir, token, payload, &block)
          unless request(1, 'connect', {})['protocolVersion'] == 4
            raise ConfigurationError, 'Copilot CLI must support protocol version 4'
          end

          session = Session.new(payload)
          created = request(2, 'session.create', session.settings(dir, token, payload))
          raise Error, 'Unexpected Copilot session' unless created['sessionId'] == session.id

          request(3, 'session.options.update', session.options)
          send_frame(4, 'session.send', sessionId: session.id, prompt: payload.fetch(:transcript))
          loop do
            frame = read_frame
            if frame['method'] == 'session.event'
              outcome = session.receive(frame.fetch('params'), &block)
              return outcome if outcome
            elsif frame.key?('id')
              result(frame, 4)
            end
          end
        end

        private

        def request(id, method, params)
          send_frame(id, method, params)
          loop do
            frame = read_frame
            return result(frame, id) if frame.key?('id')
          end
        end

        def result(frame, id)
          return frame['result'] if frame['id'] == id && frame['result'].is_a?(Hash) && !frame.key?('error')

          raise Error, 'Copilot rejected the request'
        end

        def send_frame(id, method, params)
          body = JSON.generate(jsonrpc: '2.0', id: id, method: method, params: params)
          @input.write("Content-Length: #{body.bytesize}\r\n\r\n", body)
          @input.flush
        end

        def read_frame
          header = @output.gets("\r\n\r\n", 128) || raise(EOFError)
          size = header[/\AContent-Length: (\d+)\r\n\r\n\z/, 1].to_i
          @budget -= size + header.bytesize
          raise Error, 'Invalid Copilot frame size' if size.zero?
          raise Error, 'Copilot exceeded the 4 MiB response limit for this step' if @budget.negative?

          body = @output.read(size).to_s
          raise Error, 'Invalid Copilot frame' unless body.bytesize == size

          frame = JSON.parse(body)
          raise Error, 'Invalid Copilot frame' unless frame.is_a?(Hash) && frame['jsonrpc'] == '2.0'

          frame
        rescue JSON::ParserError
          raise Error, 'Invalid Copilot frame', cause: nil
        end
      end
    end
  end
end
