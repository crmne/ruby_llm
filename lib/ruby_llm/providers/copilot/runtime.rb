# frozen_string_literal: true

require 'open3'
require 'tmpdir'

module RubyLLM
  module Providers
    class Copilot
      # One isolated CLI per step. Only the session.create frame contains the token.
      class Runtime # :nodoc: all
        COMMAND = %w[copilot --headless --stdio --no-auto-login --no-auto-update --log-level none].freeze

        def initialize(config)
          @config = config
        end

        def call(payload, &block)
          Dir.mktmpdir('ruby-llm-copilot-') do |dir|
            env = { 'HOME' => dir, 'TMPDIR' => dir, 'PATH' => ENV.fetch('PATH'), 'COPILOT_HOME' => dir }
            options = { chdir: dir, unsetenv_others: true, err: File::NULL, pgroup: true }
            Open3.popen2(env, *COMMAND, **options) do |input, output, child|
              exchange = Protocols::Copilot::Exchange.new(input, output)
              watch(child) do |deadline|
                exchange.call(dir, @config.copilot_token, payload) do |text|
                  block&.call(text)
                  deadline.call
                end
              end
            ensure
              stop(child)
            end
          end
        rescue Errno::ENOENT
          raise ConfigurationError, 'Install the standalone GitHub Copilot CLI'
        rescue EOFError, Errno::EPIPE
          raise ConnectionError, 'Copilot disconnected'
        end

        private

        def watch(child)
          timeout = @config.request_timeout
          expired = false
          if timeout&.positive?
            watchdog = Thread.new do
              sleep timeout
              expired = true
              stop(child)
            end
          end
          deadline = -> { time_out if expired }
          begin
            yield(deadline).tap { deadline.call }
          rescue Error, IOError, SystemCallError
            raise unless expired

            time_out
          ensure
            watchdog&.kill
          end
        end

        def time_out
          raise ConnectionError, 'Copilot timed out', cause: Faraday::TimeoutError.new('Copilot timed out')
        end

        def stop(child)
          Process.kill('KILL', -child.pid)
        rescue Errno::ESRCH
          # The CLI already exited.
        end
      end
    end
  end
end
