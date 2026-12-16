# frozen_string_literal: true

require 'open3'
require 'tmpdir'
require 'timeout'

module RubyLLM
  module Providers
    class Copilot
      # One SDK process per call. Pass the token only on stdin. The SDK
      # has no access to the caller's login, environment or session files.
      class Runtime # :nodoc: all
        SCRIPT = File.expand_path('step.mjs', __dir__)
        SETUP_ERROR = 'Install Node.js 22.12 or later and @microsoft/copilot-sdk v2 to use Copilot'
        MAX_BYTES = 4 * 1024 * 1024

        def initialize(config)
          @config = config
        end

        def call(payload, &block)
          Dir.mktmpdir('ruby-llm-copilot-') do |dir|
            env = { 'HOME' => dir, 'TMPDIR' => dir, 'PATH' => ENV.fetch('PATH') }
            args = ['node', SCRIPT, Dir.pwd]
            Open3.popen2(env, *args, chdir: dir, unsetenv_others: true, err: File::NULL) do |input, output, child|
              exchange(input, output, child, payload, &block)
            end
          end
        rescue Errno::ENOENT
          raise ConfigurationError, SETUP_ERROR
        end

        private

        def exchange(input, output, child, payload, &block)
          Timeout.timeout(@config.request_timeout) do
            input.write(JSON.generate(payload.merge(token: @config.copilot_token)))
            input.close
            answer = read_events(output, &block)
            status = child.value
            raise ConfigurationError, SETUP_ERROR if answer == { 'setup_error' => true }

            unless status.success? && answer
              raise Error,
                    'Copilot failed to answer. Check your authorization and plan.'
            end

            answer
          end
        rescue Timeout::Error => e
          raise ConnectionError, 'Copilot timed out', cause: Faraday::TimeoutError.new(e)
        ensure
          terminate(child) if child.alive?
        end

        def terminate(child)
          Process.kill('KILL', child.pid)
        rescue Errno::ESRCH
          # The SDK exited between the liveness check and the signal.
        end

        def read_events(output)
          size = 0
          answer = nil
          output.each_line(MAX_BYTES + 1) do |line|
            size += line.bytesize
            raise Error, 'Invalid Copilot event stream' if size > MAX_BYTES || answer

            event = JSON.parse(line)
            if event.is_a?(Hash) && event['delta'].is_a?(String)
              yield event['delta']
            else
              answer = event
            end
          end
          answer
        rescue JSON::ParserError
          raise Error, 'Invalid Copilot event', cause: nil
        end
      end
    end
  end
end
