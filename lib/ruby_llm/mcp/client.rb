# frozen_string_literal: true

module RubyLLM
  class MCP
    # Speaks JSON-RPC to one MCP server over a transport. It speaks the
    # 2026-07-28 revision and falls back to the initialize handshake for
    # servers that predate it, declaring only its extensions so those
    # servers never call back. A server that rejects 2026-07-28 while
    # listing it gets the request once more; one that rejects it while
    # listing a revision from LEGACY_VERSIONS, or without listing any,
    # gets the handshake instead; one that answers the handshake with a
    # revision missing from LEGACY_VERSIONS is disconnected.
    #
    # Servers that predate 2026-07-28 may announce that their tools,
    # prompts, or resources changed on the stream of any request. Those
    # notifications reach the block given to ::new once the request is
    # answered and the client connected, so the block can make requests of
    # its own. #listen opens a subscription for them instead:
    # subscriptions/listen on newer servers, resources/subscribe and the
    # session's own stream on older ones, which never announce the status
    # of tasks. Their subscription counts as acknowledged once a ping
    # confirms the session, starting a new one if it ended.
    #
    # An MCP builds its own client. Applications use one only to read
    # #meta, when they send a server requests of their own.
    class Client
      # :stopdoc:
      VERSION = '2026-07-28'
      LEGACY_VERSIONS = %w[2025-11-25 2025-06-18 2025-03-26 2024-11-05].freeze
      UNSUPPORTED_VERSION = -32_022
      MODERN_ERRORS = [-32_020, -32_021, UNSUPPORTED_VERSION].freeze
      METHOD_NOT_FOUND = -32_601
      DISCOVERY_TIMEOUT = 10
      PAGE_LIMIT = 1_000
      ACKNOWLEDGED = 'notifications/subscriptions/acknowledged'
      CHANGES = %w[
        notifications/tools/list_changed notifications/prompts/list_changed
        notifications/resources/list_changed notifications/resources/updated
      ].freeze
      # :startdoc:

      # The answer to a request the server sends: RubyLLM only answers pings.
      def self.reply(request) # :nodoc:
        if request['method'] == 'ping'
          { jsonrpc: '2.0', id: request['id'], result: {} }
        else
          { jsonrpc: '2.0', id: request['id'], error: { code: METHOD_NOT_FOUND, message: 'Method not found' } }
        end
      end

      attr_reader :version # :nodoc:

      def initialize(transport, capabilities: {}, &on_change) # :nodoc:
        @transport = transport
        @capabilities = capabilities
        @on_change = on_change
        @connecting = Mutex.new
        @subscribed = []
      end

      # Discovery, pagination and reconnections of a subscription must
      # all use the sign-in that started the operation.
      def request_options # :nodoc:
        @transport.is_a?(HTTP) ? @transport.request_options : {}
      end

      def server(options = request_options) # :nodoc:
        connecting do
          @server = handshake(**options) if @server && @transport.is_a?(HTTP) && @transport.switching?(**options)
          @server ||= discover(**options) || handshake(**options)
        end
      end

      def request(method, params = {}, headers: {}, options: request_options, &) # :nodoc:
        server(options)
        call(method, params, headers:, **options, &)
      rescue SessionExpired => e
        reconnect(e.session, **options)
        call(method, params, headers:, **options, &)
      end

      def list(method, key) # :nodoc:
        options = request_options
        page = request(method, options:)
        items = page.fetch(key, [])
        PAGE_LIMIT.times do
          cursor = page['nextCursor'] or break
          page = request(method, { cursor: }, options:)
          items += page.fetch(key, [])
        end
        raise Error, "The server did not finish #{method} in #{PAGE_LIMIT} pages" if page['nextCursor']

        items
      end

      # Subscribes to +changes+, a subscriptions/listen filter, and yields
      # each notification of the subscription, starting with the server's
      # acknowledgment. Returns when the server ends the subscription and
      # raises Error when it refuses one or the stream breaks.
      def listen(changes, options = request_options, &) # :nodoc:
        server(options)
        raise ConfigurationError, 'The MCP transport does not respond to listen' unless @transport.respond_to?(:listen)

        modern? ? subscribe(changes, options, &) : listen_to_session(changes, options, &)
      end

      def modern? # :nodoc:
        version == VERSION
      end

      def close # :nodoc:
        @connecting.synchronize do
          @transport.close
          @server = nil
          @version = nil
          @subscribed = []
        end
      end

      # Returns the +_meta+ the client adds to every request it sends a
      # server on the 2026-07-28 revision: the revision, the client's name
      # and version, and its capabilities. Merge it into requests you send
      # the server yourself, so they describe the client the same way:
      #
      #   meta = RubyLLM::MCP::Client.new(transport).meta
      #   # => { "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      #   #      "io.modelcontextprotocol/clientInfo" => { name: "ruby_llm", version: "2.2.0" },
      #   #      "io.modelcontextprotocol/clientCapabilities" => {} }
      #   params = { name: "roots", arguments: {}, _meta: meta }
      #
      # Servers on an older revision get none of these fields: they learn
      # the same from the initialize handshake.
      def meta
        {
          'io.modelcontextprotocol/protocolVersion' => VERSION,
          'io.modelcontextprotocol/clientInfo' => client_info,
          'io.modelcontextprotocol/clientCapabilities' => @capabilities
        }
      end

      private

      def connecting
        result, changes = @connecting.synchronize do
          @changes = []
          [yield, @changes]
        end
        announce(changes)
        result
      end

      def announce(changes)
        changes.each { |change| @on_change&.call(change) }
      end

      def discover(**)
        @version = VERSION
        result = call('server/discover', timeout: DISCOVERY_TIMEOUT, **)
        result if Array(result['supportedVersions']).include?(VERSION)
      rescue Error => e
        raise if MODERN_ERRORS.include?(e.code) && !predates_revision?(e)
      end

      def handshake(**)
        http = @transport.is_a?(HTTP)
        @server = nil unless http
        @version = nil unless @server
        params = { protocolVersion: LEGACY_VERSIONS.first, capabilities: @capabilities.slice(:extensions),
                   clientInfo: client_info }
        initialized = message('notifications/initialized')
        result = if http
                   initialize_http(params, initialized, **)
                 else
                   call('initialize', params, version: nil, **)
                 end
        unless LEGACY_VERSIONS.include?(result['protocolVersion'])
          # HTTP already discarded any allocation from this response. Its
          # active session may still be serving an earlier account.
          @transport.close unless http
          raise Error, "The server answered with protocol version #{result['protocolVersion']}, " \
                       'which RubyLLM does not speak'
        end

        @version = result['protocolVersion']
        @subscribed = []
        finish_handshake(initialized, **) unless http
        result
      end

      def initialize_http(params, initialized, **)
        previous = @transport.session_key
        call('initialize', params, version: nil, initialized:, **)
      rescue StandardError
        # The old session's DELETE can raise after the new handshake
        # succeeded. Keep the metadata of the session HTTP actually owns.
        unless previous.equal?(@transport.session_key)
          @server = @transport.session_server
          @version = @server.fetch('protocolVersion')
          @subscribed = []
        end
        raise
      end

      # The server may have allocated a session already. Do not retain it
      # for discovery or overwrite it on another attempt if the last send fails.
      def finish_handshake(initialized, **)
        @transport.notify(initialized, version:, **)
      rescue StandardError
        @version = nil
        Support::Cancellation.watch(nil) { @transport.close }
        raise
      end

      def call(method, params = {}, retried: false, **, &on_notification)
        request = message(method, params, id: SecureRandom.uuid)
        answer(exchange(request, **, &on_notification))
      rescue Error => e
        raise if retried || !offers_version?(e)

        call(method, params, retried: true, **, &on_notification)
      end

      def exchange(request, subscription: nil, **options, &)
        return transmit(request, **options, &) unless @transport.is_a?(HTTP) && request[:method] != 'initialize'

        @transport.with_session(authorization: options[:authorization]) do |session, revision, key|
          if options.key?(:session) && !subscription.equal?(key)
            raise SessionExpired.new('MCP session changed', session: options[:session])
          end

          transmit(request, **options, session:, version: revision || version, &)
        end
      end

      def transmit(request, version: self.version, timeout: nil, headers: {}, **options, &on_notification)
        changes = []
        @transport.request(request, version:, timeout:, headers:, **options) do |notification|
          CHANGES.include?(notification['method']) ? changes << notification : on_notification&.call(notification)
        end
      rescue CancelledError
        abandon(request, version:, **options)
        raise
      ensure
        @connecting.owned? ? @changes.concat(changes) : announce(changes)
      end

      def subscribe(changes, options)
        revision = version
        request = message('subscriptions/listen', { notifications: changes }, id: SecureRandom.uuid)
        abandoned = true
        ending = catch(request) do
          @transport.listen(request, version: revision, **options) do |notification|
            throw request, notification if cancels?(notification, request)
            yield notification
          end
        rescue RubyLLM::Error, Faraday::Error
          abandoned = false
          raise
        end
        abandoned = false
        answer(ending)
      ensure
        abandon(request, version: revision, **options) if abandoned
      end

      def abandon(request, version:, **)
        Support::Cancellation.uninterrupted do
          @transport.cancel(message('notifications/cancelled', { requestId: request[:id] }), version:, **)
        end
      rescue RubyLLM::Error, Faraday::Error => e
        RubyLLM.logger.debug { "Could not cancel #{request[:method]}: #{e.message}" }
      end

      # Subscriptions belong to one legacy session. Restart all of the
      # setup if it expires before acknowledgment, including earlier URIs.
      def listen_to_session(changes, options, retried: false, &)
        abandoned = true
        subscribed = @subscribed
        setup = subscription_options(options)
        subscribe_resources(subscribed, Array(changes[:resourceSubscriptions]), setup)
        listened = changes.except(:taskIds).transform_keys(&:to_s)
        acknowledged = true
        yield({ 'method' => ACKNOWLEDGED, 'params' => { 'notifications' => listened } })
        streaming = true
        @transport.listen(nil, version:, **setup, &)
        abandoned = false
      rescue SessionExpired => e
        abandoned = false
        recover_subscription(e, subscribed, options)
        raise if acknowledged || retried

        retried = true
        retry
      rescue RubyLLM::Error, Faraday::Error
        abandoned = !streaming
        raise
      ensure
        unsubscribe(subscribed, setup) if abandoned && @subscribed.equal?(subscribed)
      end

      def recover_subscription(error, subscribed, options)
        # Wait for any handoff to finish before checking whether the
        # expired subscription still belongs to the active session.
        connecting do
          raise error if @server.nil?

          @server = handshake(**options) if @subscribed.equal?(subscribed) && session_key.equal?(error.session)
        end
      end

      def subscription_options(options)
        @transport.is_a?(HTTP) ? options.merge(@transport.subscription_options) : options
      end

      def subscribe_resources(subscribed, uris, setup)
        (subscribed - uris).each do |uri|
          call('resources/unsubscribe', { uri: }, **setup)
          subscribed.delete(uri)
        end
        uris.each do |uri|
          call('resources/subscribe', { uri: }, **setup)
          subscribed << uri unless subscribed.include?(uri)
        end
        call('ping', **setup)
      end

      def unsubscribe(subscribed, setup)
        Support::Cancellation.watch(nil) do
          subscribed.delete_if do |uri|
            if setup.key?(:subscription)
              call('resources/unsubscribe', { uri: }, **setup)
            else
              request('resources/unsubscribe', { uri: })
            end
            true
          rescue RubyLLM::Error, Faraday::Error => e
            RubyLLM.logger.debug { "Could not unsubscribe from resources: #{e.message}" }
            false
          end
        end
      end

      def session_key
        @transport.is_a?(HTTP) ? @transport.session_key : @transport.session
      end

      def reconnect(expired, **options)
        connecting { @server = handshake(**options) if @server.nil? || session_key.equal?(expired) }
      end

      def cancels?(notification, request)
        notification['method'] == 'notifications/cancelled' && notification.dig('params', 'requestId') == request[:id]
      end

      def answer(response)
        error = response['error']
        raise Error.new(provider_message: error['message'], code: error['code'], data: error['data']) if error

        response['result']
      end

      def offers_version?(error)
        modern? && error.code == UNSUPPORTED_VERSION && supported_versions(error).include?(VERSION)
      end

      def predates_revision?(error)
        return false unless error.code == UNSUPPORTED_VERSION

        supported = supported_versions(error)
        supported.empty? || supported.intersect?(LEGACY_VERSIONS)
      end

      def supported_versions(error)
        supported = error.data['supported'] if error.data.is_a?(Hash)
        Array(supported)
      end

      def message(method, params = {}, id: nil)
        params = params.merge(_meta: meta.merge(params.fetch(:_meta, {}))) if modern?
        { jsonrpc: '2.0', id:, method:, params: }.compact
      end

      def client_info
        { name: 'ruby_llm', version: RubyLLM::VERSION }
      end
    end
  end
end
