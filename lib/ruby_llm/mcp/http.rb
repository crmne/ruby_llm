# frozen_string_literal: true

module RubyLLM
  class MCP
    # Streamable HTTP. Every message is its own POST, answered with a JSON
    # body or with an event stream that carries the request's notifications
    # before its response. Plain HTTP is only allowed on loopback addresses
    # unless +allow_http+ opts in, URLs cannot carry credentials, and redirects
    # are never followed. A cancelled chat closes the stream,
    # which is how 2026-07-28 cancels a request. Servers that predate it may
    # keep a session, which ends with a DELETE when the transport closes.
    #
    # When a stream ends before the response, 2026-07-28 sends the request
    # again with a new ID, unless it is a tool call that +idempotent+ does
    # not vouch for, since the server may have run it. Older servers resume
    # the stream from its last event ID after the wait they ask for. Either
    # happens a few times at most.
    #
    # A subscription's stream stays open, so it gets a connection of its
    # own: callbacks it runs can make requests of their own, even through
    # adapters that keep one connection per thread. Servers need not send
    # anything while nothing changes, so that connection waits a day for
    # the next byte instead of the request timeout, which is how long a
    # connection that died silently goes unnoticed. async-http-faraday
    # reads that wait from its own options, and limits a whole response
    # to the request timeout, so its subscriptions have no such limit.
    # Older servers send changes on the session's event stream instead.
    #
    # A server's own requests, on any stream, are answered right away on
    # another connection: pings with a result, the rest with method not
    # found, so a server never waits on RubyLLM.
    class HTTP # :nodoc:
      LOOPBACK_HOSTS = %w[localhost 127.0.0.1 ::1].freeze
      DISCOVERY_HEADERS = %w[x-account x-team x-workspace x-mcp-toolsets x-mcp-readonly].freeze
      HEADER_SAFE = /\A[\x21-\x7E](?:[\x20-\x7E]*[\x21-\x7E])?\z/
      ENCODED_HEADER = /\A=\?base64\?.*\?=\z/
      CLOSE_TIMEOUT = 5
      LISTEN_TIMEOUT = 86_400
      RECONNECTS = 3
      RECONNECT_DELAY = 1
      CHECK_INTERVAL = 0.1

      # Only resolve routing and tool selection for an unauthenticated
      # challenge. Other header blocks may read credentials.
      def self.discovery_headers(headers, &)
        headers.select { |name, _| DISCOVERY_HEADERS.include?(name.downcase) }.transform_values(&)
      end

      def self.parse(url)
        URI(url.to_s)
      rescue URI::InvalidURIError
        raise ArgumentError, 'The MCP server URL is malformed', cause: nil
      end

      def self.secure?(url)
        uri = URI(url.to_s)
        return false if uri.userinfo

        uri.scheme == 'https' || (uri.scheme == 'http' && loopback?(uri))
      end

      def self.loopback?(url)
        LOOPBACK_HOSTS.include?(URI(url.to_s).hostname)
      end

      # Returns whether +url+ is a web page's address, an +http+ or +https+
      # one. A server's page to visit must be, since anything else, such as
      # a javascript: address, would run in the app that links to it.
      def self.web?(url)
        URI(url.to_s).is_a?(URI::HTTP)
      rescue URI::InvalidURIError
        false
      end

      # The session of a server that predates 2026-07-28: the ID the server gave its session, or +nil+.
      def session
        @active_session&.id
      end

      # The header is optional, so its value alone cannot identify the
      # handshake a subscription belongs to. Never send this key on the wire.
      def session_key
        @active_session&.key
      end

      def session_server
        @active_session&.server
      end

      def subscription_options
        active = @active_session or raise SessionExpired, "#{@url.host} closed the session"
        { session: active.id, subscription: active.key }
      end

      Session = Struct.new(:id, :authorization, :calls, :retired, :server, :key) do
        def version
          server&.fetch('protocolVersion')
        end
      end
      private_constant :Session

      def initialize(url, allow_http: false, headers: {}, timeout: nil, oauth: nil, on_challenge: nil,
                     idempotent: nil, config: RubyLLM.config)
        @url = self.class.parse(url)
        check_url(allow_http)

        @headers = headers
        @session_lock = Mutex.new
        @oauth = oauth
        @on_challenge = on_challenge
        @idempotent = idempotent
        @timeout = timeout || config.request_timeout
        @adapter = config.faraday_adapter
        @connect = lambda do |**adapter_options|
          Transport::Connection.basic(config) do |faraday|
            faraday.options.timeout = timeout if timeout
            faraday.adapter @adapter, **adapter_options
          end
        end
        @connection = @connect.call
      end

      # The client may retry an RPC after the server replaces its session
      # or negotiates a protocol version. Keep those sends in the same grant.
      def request_options
        { authorization: @oauth&.authorization }
      end

      def switching?(authorization:, active: @active_session)
        return false unless active && active.authorization&.grant_id != authorization&.grant_id
        raise UnauthorizedError, 'MCP session belongs to a later sign-in' unless authorization&.current?

        true
      end

      # Keep the actual session alive through cancellation. A sign-in can
      # start a successor while this call is still waiting for its answer.
      def with_session(authorization:)
        active = @session_lock.synchronize do
          current = session_for(authorization)
          current.calls += 1 if current
          current
        end
        yield active&.id, active&.version, active&.key
      rescue SessionExpired => e
        raise unless active

        raise SessionExpired.new(e.message, session: active.key)
      ensure
        release_session(active) if active
      end

      def request(message, version:, timeout: nil, headers: {}, initialized: nil, authorization: @oauth&.authorization,
                  session: (session_for(authorization)&.id unless message[:method] == 'initialize'), &)
        timeout ||= @timeout
        stream = post(message, version:, timeout:, authorization:, session:, params: headers, &)
        RECONNECTS.times do
          if version == Client::VERSION
            break unless resend?(stream, message)

            retry_message = message.merge(id: SecureRandom.uuid)
            stream = post(retry_message, version:, timeout:, authorization:, session:, params: headers, &)
          else
            break unless resumable?(stream, timeout)

            stream = resume(stream, version:, timeout:, authorization:, session:, &)
          end
        end
        remember(stream, authorization, initialized) if message[:method] == 'initialize'
        stream.answer || raise(Error, "#{@url.host} did not answer #{message[:method]}")
      end

      def notify(message, version:, **)
        post(message, version:, **)
        nil
      end

      def cancel(notification, version:, initialized: nil, **options)
        options[:session] = nil if initialized
        notify(notification, version:, **options) unless version == Client::VERSION
      end

      def listen(message, version:, authorization: @oauth&.authorization, session: session_for(authorization)&.id,
                 subscription: @active_session&.key, &)
        return read_session(session, subscription, version:, authorization:, &) unless message

        stream = post(message, version:, authorization:, session:, connection: streams, &)
        stream.answer || raise(Error, "#{@url.host} closed the subscription")
      end

      def close
        replace_session(nil)
      end

      private

      def release_session(active)
        finished = @session_lock.synchronize do
          active.calls -= 1
          active.retired && active.calls.zero?
        end
        delete_session(active) if finished
      end

      def replace_session(replacement)
        finished = @session_lock.synchronize do
          previous = @active_session
          @active_session = replacement
          retire(previous, replacement) if previous&.id
        end
        delete_session(finished) if finished
      end

      # An explicit close ends the remote session immediately. Only
      # an account handoff waits for outstanding calls to finish.
      def retire(previous, replacement)
        return previous unless replacement
        # A fresh handshake with the same grant follows a 404. The
        # server already ended that session.
        return if previous.authorization&.grant_id == replacement.authorization&.grant_id

        previous.retired = true
        previous if previous.calls.zero?
      end

      def delete_session(active)
        response = @connection.delete(@url) do |request|
          request.headers.update({ 'MCP-Protocol-Version' => active.version, 'Mcp-Session-Id' => active.id }.compact)
          request.headers.update(custom_headers('DELETE', active.authorization, cleanup: true))
          request.options.timeout = CLOSE_TIMEOUT
        end
        responded(response.headers)
      rescue UnauthorizedError, ConnectionError
        RubyLLM.logger.debug { "The session at #{@url.host} can no longer be deleted with its original sign-in" }
      rescue Faraday::Error => e
        responded(e.response[:headers]) if e.response
      end

      def check_url(allow_http)
        raise ArgumentError, 'MCP server URLs cannot carry credentials' if @url.userinfo
        return if self.class.secure?(@url) || (allow_http && @url.scheme == 'http')

        raise ArgumentError, 'MCP servers must use HTTPS, or plain HTTP on a loopback address. ' \
                             'For a server on a network you trust, pass allow_http: true with the url'
      end

      def post(message, version:, timeout: nil, params: {}, connection: @connection, recovered: [],
               authorization: @oauth&.authorization, session: session_for(authorization)&.id, &on_notification)
        stream = Stream.new(message[:id], &receiver(version, on_notification, authorization:, session:))
        stream.read do
          connection.post(@url) do |request|
            request.headers.update(headers(message, version, session, authorization))
            params.each { |name, value| request.headers["Mcp-Param-#{name}"] = header_value(value) }
            request.body = JSON.generate(message)
            stream.attach(request, timeout)
          end
        end
        responded(stream.headers)
        stream
      rescue Faraday::Error => e
        raise unanswered(e, stream) unless e.response

        responded(e.response[:headers])
        return stream.finish(e.response[:headers]) if answered?(stream)
        raise SessionExpired.new("#{@url.host} ended the session", session:) if expired?(e.response, message, session)

        recovery = recover(e.response, recovered, authorization)
        if recovery
          return post(message, version:, timeout:, params:, connection:, authorization:, session:,
                               recovered: [*recovered, recovery], &on_notification)
        end

        raise failure(e.response, stream)
      end

      def resume(stream, version:, timeout:, authorization:, session:, &on_notification)
        wait(stream.retry_after || RECONNECT_DELAY)
        resumed = Stream.new(stream.id, stream, &receiver(version, on_notification, authorization:, session:))
        get(resumed, version:, timeout:, authorization:, session:, last_event_id: stream.last_event_id)
      rescue Faraday::Error
        resumed
      end

      # Unlike finite RPCs a GET can stay open indefinitely. Let close
      # send DELETE immediately, and ignore buffered events from then on.
      def read_session(session, subscription, version:, authorization:, &on_notification)
        unless current_subscription?(subscription)
          raise SessionExpired.new("#{@url.host} changed the session", session: subscription)
        end

        receive = receiver(version, on_notification, authorization:, session:)
        stream = Stream.new do |event|
          raise Stream::Abandoned unless current_subscription?(subscription)

          receive.call(event)
        end
        get(stream, version:, connection: streams, session:, authorization:)
        nil
      rescue Faraday::Error => e
        raise unanswered(e, stream) unless e.response
        if e.response[:status] == 404 && session
          raise SessionExpired.new("#{@url.host} ended the session", session: subscription)
        end
        raise Error.new("#{@url.host} sends no events", code: Client::METHOD_NOT_FOUND) if e.response[:status] == 405

        raise failure(e.response, stream)
      end

      def current_subscription?(subscription)
        subscription.equal?(@active_session&.key)
      end

      def get(stream, version:, authorization:, session:, timeout: nil, last_event_id: nil, connection: @connection)
        stream.read do
          connection.get(@url) do |request|
            request.headers.update({ 'Accept' => 'text/event-stream', 'MCP-Protocol-Version' => version,
                                     'Mcp-Session-Id' => session, 'Last-Event-ID' => last_event_id }.compact)
            request.headers.update(custom_headers('GET', authorization))
            stream.attach(request, timeout)
          end
        end
        responded(stream.headers)
        stream
      rescue Faraday::Error => e
        responded(e.response[:headers]) if e.response
        raise
      end

      def streams
        @streams ||= begin
          async = @adapter == :async_http
          @connect.call(**(async ? { read_timeout: LISTEN_TIMEOUT } : {})).tap do |connection|
            connection.options.read_timeout = LISTEN_TIMEOUT
            connection.options.timeout = nil if async
          end
        end
      end

      def receiver(version, on_notification, **)
        ->(message) { message.key?('id') ? answer(message, version:, **) : on_notification&.call(message) }
      end

      def answer(request, version:, **)
        post(Client.reply(request), version:, connection: answers, **)
      rescue RubyLLM::Error => e
        RubyLLM.logger.debug { "#{@url.host} did not take the answer to #{request['method']}: #{e.message}" }
      end

      def answers
        @answers ||= @connect.call
      end

      def resend?(stream, message)
        stream.interrupted? && (message[:method] != 'tools/call' || @idempotent&.call(message.dig(:params, :name)))
      end

      def resumable?(stream, limit)
        stream.interrupted? && stream.last_event_id && (limit.nil? || (stream.retry_after || 0) <= limit)
      end

      def wait(seconds)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        loop do
          Support::Cancellation.check
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break unless remaining.positive?

          sleep [remaining, CHECK_INTERVAL].min
        end
      end

      def remember(stream, authorization, initialized)
        return unless stream.answer&.key?('result')

        revision = stream.answer.dig('result', 'protocolVersion')
        id = stream.headers['mcp-session-id']
        if Client::LEGACY_VERSIONS.include?(revision)
          candidate = Session.new(id, authorization, 0, false, stream.answer.fetch('result'), Object.new)
          confirm_session(candidate, initialized) if initialized
          replace_session(candidate)
        elsif id
          # Free an allocation the client cannot use, without adopting
          # the unsupported revision or the associated session.
          delete_session(Session.new(id, authorization))
        end
      end

      # Keep the old session and its listeners live until the replacement
      # accepts the final notification. A failed handoff owns only its own allocation.
      def confirm_session(candidate, initialized)
        notify(initialized, version: candidate.version, authorization: candidate.authorization, session: candidate.id)
      rescue StandardError
        Support::Cancellation.watch(nil) { delete_session(candidate) } if candidate.id
        raise
      end

      # A legacy session belongs to its original account. Negotiate a fresh
      # one before sending anything with another sign-in.
      def session_for(authorization)
        active = @active_session
        return active unless switching?(authorization:, active:)

        raise SessionExpired.new("#{@url.host} needs a new session", session: active.key)
      end

      def expired?(response, message, session)
        session && message[:id] && response[:status] == 404
      end

      # Some servers, such as Google's Drive preview, send a complete
      # JSON-RPC result with an error status. The result is the answer.
      def answered?(stream)
        stream.answer&.key?('result')
      end

      # Returns how a rejected request recovered, such as with a new token
      # or a nonce for its proof, unless it already recovered that way.
      def recover(response, recovered, authorization)
        status = response[:status]
        return unless [401, 403].include?(status)

        headers = response[:headers] || {}
        challenge = OAuth.challenge(headers['www-authenticate'])
        @on_challenge&.call(challenge)
        authorization&.recover(challenge, nonce: headers['dpop-nonce'], recovered:) if status == 401
      end

      def responded(headers)
        @oauth&.remember_nonce(headers&.[]('dpop-nonce'))
      end

      def headers(message, version, session, authorization)
        {
          'Content-Type' => 'application/json',
          'Accept' => 'application/json, text/event-stream',
          'MCP-Protocol-Version' => version,
          'Mcp-Session-Id' => session,
          'Mcp-Method' => message[:method],
          'Mcp-Name' => header_value(message.dig(:params, :name) || message.dig(:params, :uri) ||
                                     message.dig(:params, :taskId))
        }.compact.merge(custom_headers('POST', authorization, cleanup: cleanup?(message)))
      end

      def cleanup?(message)
        %w[notifications/cancelled resources/unsubscribe].include?(message[:method])
      end

      def custom_headers(verb, authorization, cleanup: false)
        headers = @headers.respond_to?(:call) ? @headers.call(verb) : @headers
        authorization ? headers.merge(authorization.headers(verb, cleanup:)) : headers
      end

      def header_value(value)
        return if value.nil?

        value = value.to_s
        return value if value.empty? || (value.match?(HEADER_SAFE) && !value.match?(ENCODED_HEADER))

        "=?base64?#{Base64.strict_encode64(value)}?="
      end

      def failure(response, stream)
        case response[:status]
        when 401 then UnauthorizedError.new("#{@url.host} requires authorization", response: response_for(response))
        when 403 then forbidden(response)
        else
          error = stream.replies.first&.fetch('error', nil) || {}
          fallback = "#{@url.host} answered HTTP #{response[:status]}" unless error['message']
          Error.new(fallback, provider_message: error['message'], provider: @url.host,
                              code: error['code'], data: error['data'], response: response_for(response))
        end
      end

      def forbidden(response)
        challenges = OAuth.challenge(response[:headers]&.[]('WWW-Authenticate')).values.select { |c| c[:error] }
        challenge = challenges.find { |c| c[:error] == 'insufficient_scope' } || challenges.first || {}
        details = { response: response_for(response), provider: @url.host, error_code: challenge[:error],
                    provider_message: challenge[:error_description] || challenge[:error] }
        message = "#{@url.host} refused the request"
        return ForbiddenError.new(message, **details) unless challenge[:error] == 'insufficient_scope'

        InsufficientScopeError.new(message, scopes: challenge[:scope].to_s.split, **details)
      end

      def unanswered(error, stream)
        return error if stream.raised?(error)

        ConnectionError.new(error.message, provider: @url.host)
      end

      def response_for(response)
        Faraday::Response.new(status: response[:status], response_headers: response[:headers],
                              body: response[:body])
      end

      # Collects the answers in one response and yields the messages the
      # server sends of its own, notifications and requests, as they arrive.
      # The body is either a single JSON value or a server-sent event
      # stream; the first character tells them apart. An event stream stops
      # being read once it carries the answer to request +id+, since servers
      # may keep it open, and one that breaks midway counts as ended. The
      # stop raises so adapters that pool sockets can discard the connection
      # instead of returning it with unread bytes. Only answers are kept, so
      # a stream that stays open does not grow. A stream that resumes another
      # starts from its last event ID and reconnection time, as an event
      # source keeps both across reconnections. Faraday 2 passes the response
      # headers with each chunk; Faraday 1 has them only once the response ends,
      # so there it reads on, and a stream that stays open ends at the timeout.
      class Stream # :nodoc:
        class Abandoned < StandardError # :nodoc:
        end

        attr_reader :id, :headers

        def initialize(id = nil, resumed = nil, &on_message)
          @id = id
          @last_event_id = resumed&.last_event_id
          @retry_after = resumed&.retry_after
          @on_message = on_message
          @parser = Transport::EventStreamParser.new
          @body = +''
          @replies = []
          @headers = {}
        end

        def attach(request, timeout)
          @timeout = timeout
          extend_deadline
          request.options.timeout = timeout if timeout
          request.options.on_data = method(:feed).to_proc
        end

        # Faraday 1 passes no headers to on_data. The only copy can
        # arrive on the final response, including an HTTP error.
        def finish(headers)
          @headers = headers || @headers
          self
        end

        def read(&)
          response = yield
          finish(response.respond_to?(:headers) ? response.headers : nil)
        rescue Abandoned
          self
        rescue Faraday::ConnectionFailed => e
          raise if raised?(e) || !events?

          self
        rescue Faraday::TimeoutError => e
          raise if raised?(e) || !answer

          self
        end

        def raised?(error)
          @raised.equal?(error)
        end

        def feed(chunk, _size = nil, env = nil)
          Support::Cancellation.check
          @headers = env.response_headers if env&.response_headers
          return @body << chunk if @events == false

          arrived = monotonic_now
          if @events.nil?
            @body << chunk
            classify
            return check_unclassified_deadline(arrived) if @events.nil?

            chunk = @body
          end
          return unless @events

          check_deadline(arrived)
          @parser.feed(chunk) { |_type, data| receive_event(data, arrived) }
          abandon_if_answered
        end

        def replies
          receive(@body.slice!(0..)) if @events == false && !@body.empty?
          @replies
        end

        def answer
          replies.find { |reply| !reply.key?('method') && reply['id'] == id }
        end

        def interrupted?
          events? && answer.nil?
        end

        def last_event_id
          @parser.last_event_id.empty? ? @last_event_id : @parser.last_event_id
        end

        def retry_after
          @parser.reconnection_time ? @parser.reconnection_time / 1000.0 : @retry_after
        end

        private

        def events?
          @events.nil? ? !@body.strip.empty? : @events
        end

        # JSON may start with a byte order mark, which the event stream
        # parser drops itself, so the first bytes wait until they can be
        # told apart from one.
        def classify
          bom = Transport::EventStreamParser::BOM
          return if bom.start_with?(@body.b)

          text = @body.b.start_with?(bom) ? @body.byteslice(bom.bytesize..) : @body
          return if text.strip.empty?

          @events = !text.lstrip.start_with?('{', '[')
          @body = text unless @events
        end

        def check_unclassified_deadline(now)
          check_deadline(now) if @headers['content-type'].to_s.downcase.start_with?('text/event-stream')
        end

        def check_deadline(now)
          return unless @deadline && now > @deadline

          raise Faraday::TimeoutError, 'The server did not answer in time'
        end

        def extend_deadline(from = monotonic_now)
          @deadline = from + @timeout if @timeout
        end

        def monotonic_now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        def abandon_if_answered
          raise Abandoned if answer && !@headers.empty?
        end

        def receive_event(data, arrived)
          receive(data, arrived) unless data.empty?
        end

        def receive(data, arrived = monotonic_now)
          parsed = JSON.parse(data.dup.force_encoding(Encoding::UTF_8).scrub)
          messages = (parsed.is_a?(Array) ? parsed : [parsed]).grep(Hash)
          extend_deadline(arrived) if messages.any?
          messages.each { |message| message['method'] ? deliver(message) : @replies << message }
        rescue JSON::ParserError
          RubyLLM.logger.debug { 'MCP server sent a message that is not JSON' }
        end

        def deliver(message)
          @on_message&.call(message)
        rescue StandardError => e
          @raised = e
          raise
        end
      end
    end
  end
end
