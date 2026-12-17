# frozen_string_literal: true

require 'open3'
require 'tmpdir'
require 'timeout'

module RubyLLM
  module Providers
    class Copilot
      # One isolated CLI per step. Only the session.create frame contains the token.
      class Runtime # :nodoc: all
        COMMAND = %w[copilot --headless --stdio --no-auto-login --no-auto-update --log-level none].freeze
        MAX_BYTES = 4 * 1024 * 1024

        def initialize(config)
          @config = config
          @budget = MAX_BYTES
        end

        def call(payload, &block)
          Dir.mktmpdir('ruby-llm-copilot-') do |dir|
            env = { 'HOME' => dir, 'TMPDIR' => dir, 'PATH' => ENV.fetch('PATH'), 'COPILOT_HOME' => dir }
            options = { chdir: dir, unsetenv_others: true, err: File::NULL, pgroup: true }
            Open3.popen2(env, *COMMAND, **options) do |input, output, child|
              @input = input.binmode
              @output = output.binmode
              Timeout.timeout(@config.request_timeout) { exchange(dir, payload, &block) }
            ensure
              stop(child)
            end
          end
        rescue Errno::ENOENT
          raise ConfigurationError, 'Install the standalone GitHub Copilot CLI'
        rescue Timeout::Error => e
          raise ConnectionError, 'Copilot timed out', cause: Faraday::TimeoutError.new(e)
        rescue EOFError, Errno::EPIPE
          raise ConnectionError, 'Copilot disconnected'
        end

        private

        def stop(child)
          Process.kill('KILL', -child.pid)
        rescue Errno::ESRCH
          # The CLI already exited.
        end

        def exchange(dir, payload, &block)
          unless request(1, 'connect', {})['protocolVersion'] == 4
            raise ConfigurationError, 'Copilot CLI must support protocol version 4'
          end

          session = Session.new(payload)
          created = request(2, 'session.create', session.settings(dir, @config.copilot_token, payload))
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
          header = @output.readline("\r\n\r\n", 128)
          size = header[/\AContent-Length: (\d+)\r\n\r\n\z/, 1].to_i
          @budget -= size + header.bytesize
          raise Error, 'Invalid Copilot frame size' if size.zero? || @budget.negative?

          frame = JSON.parse(@output.read(size) || '')
          raise Error, 'Invalid Copilot frame' unless frame.is_a?(Hash) && frame['jsonrpc'] == '2.0'

          frame
        rescue JSON::ParserError
          raise Error, 'Invalid Copilot frame', cause: nil
        end
      end
    end
  end
end
