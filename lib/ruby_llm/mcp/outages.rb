# frozen_string_literal: true

require 'digest'

module RubyLLM
  class MCP
    # The servers that could not be reached lately, for this whole process.
    # A server waits this long, or as long as its Retry-After asks, before
    # anyone tries it again, since a server that never answers would
    # otherwise hold up every request, and each request in a job builds its
    # MCP objects anew. A server that answers that it is unavailable, with
    # HTTP 429 or a 5xx status, counts as one that can't be reached; one
    # that refuses the credentials or the request does not, since trying
    # again won't fix that. A 429 counts only against the credentials that
    # got it.
    module Outages # :nodoc:
      BACKOFF = 60
      MAX_RETRY_AFTER = 3600
      CREDENTIAL_HEADER = /key|token|secret|auth|cookie|credential/i
      PARTLY_RUN = 'The call may have partly run, so check before trying it again.'

      # The tool error of a call the server failed, which a chat gives the
      # model like any tool error.
      class Failure < Hash # :nodoc:
      end
      UNAVAILABLE = [ConnectionError, RateLimitError, ServerError, ServiceUnavailableError, OverloadedError,
                     Stdio::Unavailable].freeze

      @lock = Mutex.new
      @retry_at = {}

      class << self
        def tools(server)
          return [] if down?(server)

          server.tools
        rescue RubyLLM::Error => e
          raise unless unavailable?(e)

          report(server, e) if record(server, e)
          []
        end

        # Yields to call one of +server+'s tools, and returns the tool error
        # when the server fails the call, or right away while the server
        # sits out. A handler declared on the server's class or on MCP::Tool
        # takes the error instead, but not one every Tool inherits, so a
        # catch-all on RubyLLM::Tool keeps the outage handling. Checking on
        # a task still raises, since the task may still be running. A task
        # that already raised its failure returns the tool error.
        def calling(server, tool, input, &)
          return checking(server, tool, input, &) if input&.key?('task')
          return Failure[error: "The #{server.name} MCP server can't be reached right now"] if down?(server)

          begin
            yield
          rescue StandardError => e
            raise if rescued?(server, tool, e)

            failed_call(server, tool, e) || raise
          end
        end

        # Returns the tool error for a call +server+ failed, or +nil+ for an
        # error the call should raise: one that is not the server's, or a
        # refusal such as missing credentials or an unknown endpoint. A
        # server that is unavailable sits out until its backoff ends. The
        # model reads what the server wrote, even with redacted error
        # messages, since it is the one deciding what to do next.
        def failed_call(server, tool, error)
          return unless error.is_a?(Error) || (error.is_a?(RubyLLM::Error) && unavailable?(error))
          return if refused_status?(error.response&.status)

          if unavailable?(error)
            report(server, error) if record(server, error)
            server.send(:forget_tools)
          end
          Failure[error: failure_text(server, tool, error)]
        end

        def down?(server)
          return false if server.tools_listed? || @lock.synchronize { prune.empty? }

          retrying?(key(server)) || retrying?(limited_key(server))
        end

        def clear
          @lock.synchronize { @retry_at.clear }
        end

        private

        def checking(server, tool, input)
          return yield unless %w[failed cancelled].include?(input.dig('task', 'status'))

          error = Task.load(server, input).error
          raise error if rescued?(server, tool, error)

          Failure[error: failure_text(server, tool, error)]
        end

        def rescued?(server, tool, error)
          server.class.rescue_handler_for(error) || tool.class.rescue_handler_for(error, within: MCP::Tool)
        end

        # Names the error by its class and status, never its message, since
        # a connection error's message can carry the server's host or URL.
        def report(server, error)
          status = error.response&.status
          RubyLLM.logger.warn("MCP server #{server.name} is unreachable, so its tools sit out: " \
                              "#{[error.class, ("HTTP #{status}" if status)].compact.join(', ')}")
          payload = { server: server.name, error: error.class.name, status: }.compact
          RubyLLM.instrument('mcp_unreachable.ruby_llm', payload, config: server.send(:config))
        end

        # What the server wrote, or the error's own message when it wrote
        # nothing, as an empty message would tell the model nothing.
        def failure_text(server, tool, error)
          detail = [error.provider_message, error.message].find { |candidate| candidate.to_s.strip != '' }
          text = "The #{server.name} MCP server failed: #{detail}"
          partly_run?(tool, error) ? "#{text.delete_suffix('.')}. #{PARTLY_RUN}" : text
        end

        # A call that broke off, or that the server failed with a 5xx
        # status, may have done some of its work before it stopped, unless
        # the tool says it has no effect or the same call again has none.
        def partly_run?(tool, error)
          return false if tool.read_only? || (tool.idempotent? && !tool.destructive?)

          unavailable?(error) && error.response&.status != 429
        end

        def unavailable?(error)
          UNAVAILABLE.any? { |kind| error.is_a?(kind) } || unavailable_status?(error.response&.status)
        end

        def refused_status?(status)
          (400..499).cover?(status) && !unavailable_status?(status)
        end

        def unavailable_status?(status)
          status == 429 || (500..599).cover?(status)
        end

        def backoff(error)
          value = error.response&.headers&.[]('Retry-After').to_s
          seconds = Float(value, exception: false) || seconds_until(value)
          bounded_retry_after(seconds) || BACKOFF
        end

        def bounded_retry_after(seconds)
          return unless seconds&.finite? && seconds.positive?

          [seconds, MAX_RETRY_AFTER].min
        end

        def seconds_until(date)
          Time.httpdate(date) - Time.now
        rescue ArgumentError
          nil
        end

        # Returns whether this caller started the backoff.
        def record(server, error)
          key = backoff_key(server, error) or return false
          @lock.synchronize do
            next false if prune.key?(key)

            @retry_at[key] = monotonic_now + backoff(error)
            true
          end
        end

        # A 429 whose credentials can't be resolved starts no backoff, since
        # the server-wide key would sit the server out for every tenant.
        def backoff_key(server, error)
          return key(server) unless error.response&.status == 429

          limited_key(server)
        rescue StandardError
          nil
        end

        def retrying?(key)
          @lock.synchronize { (@retry_at[key] || 0) > monotonic_now }
        end

        def prune
          now = monotonic_now
          @retry_at.delete_if { |_key, retry_at| retry_at <= now }
        end

        # Settings, not classes, since RubyLLM.mcp builds a class per call.
        # Settings that depend on runtime state can differ per object, and so
        # can the connection settings of an object's context, so one tenant's
        # server never sidelines another's.
        def key(server)
          settings = server.class
          endpoint = [settings.url, *settings.command, directory(settings), path(settings)]
          return server if settings.transport || !endpoint.compact.all?(String)
          return server if runtime_env?(settings)

          config = server.send(:config)
          ssl = Transport::Connection.ssl_snapshot(config.ssl) if config.ssl
          [*endpoint, config.http_proxy, ssl, config.faraday_adapter, config.request_timeout]
        end

        def directory(settings)
          value = settings.directory
          value ||= Dir.pwd if settings.command
          value = value.to_path if value.respond_to?(:to_path)
          return value unless value.is_a?(String)

          File.absolute_path?(value) ? value : File.join(Dir.pwd, value)
        end

        def runtime_env?(settings)
          settings.command && settings.env.each_value.any? { |value| value.is_a?(Proc) || value.is_a?(Symbol) }
        end

        def path(settings)
          variables = settings.env.transform_keys(&:to_s)
          variables.key?('PATH') ? variables['PATH'] || '' : ENV.fetch('PATH', nil)
        end

        # Hashes only the credentials, so secrets are not kept for the backoff
        # and a per-request header such as X-Request-Id keeps the same key.
        def limited_key(server)
          [key(server), Digest::SHA256.hexdigest(credentials(server).inspect)]
        end

        def credentials(server)
          settings = server.class
          headers = settings.headers.filter_map do |name, value|
            [name.to_s.downcase, server.send(:resolve, value)] if name.to_s.match?(CREDENTIAL_HEADER)
          end
          headers = headers.sort_by { |name, value| [name, value.to_s] }
          return [headers, server.send(:oauth).identity] if settings.oauth_settings

          [headers, server.send(:resolve, settings.bearer_token)]
        end

        def monotonic_now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
    end
  end
end
