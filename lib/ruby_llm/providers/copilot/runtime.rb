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
                  deadline.call
                  relay(block, text)
                  deadline.call
                end
              end
            ensure
              stop(child)
            end
          end
        rescue Errno::ENOENT => e
          raise if e.equal?(@callback_error)

          raise ConfigurationError, 'Install the standalone GitHub Copilot CLI'
        rescue EOFError, Errno::EPIPE => e
          raise if e.equal?(@callback_error)

          raise ConnectionError, 'Copilot disconnected'
        end

        private

        def relay(block, text)
          block&.call(text)
        rescue StandardError => e
          @callback_error = e
          raise
        end

        def watch(child)
          timeout = @config.request_timeout
          return yield(-> {}) unless timeout&.positive?

          expires_at = now + timeout
          deadline = -> { time_out if now >= expires_at }
          watchdog = Thread.new do
            sleep timeout
            stop(child)
          end
          begin
            yield(deadline).tap { deadline.call }
          rescue Error, IOError, SystemCallError => e
            raise if now < expires_at || e.equal?(@callback_error)

            time_out
          ensure
            watchdog.kill
          end
        end

        def now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        def time_out
          raise ConnectionError, 'Copilot timed out', cause: Faraday::TimeoutError.new('Copilot timed out')
        end

        def stop(child)
          Process.kill('KILL', -child.pid)
        rescue Errno::ESRCH, Errno::EPERM
          # ESRCH: the group is gone. EPERM: on macOS it may hold only exited processes, not reaped yet.
        end
      end
    end
  end
end
