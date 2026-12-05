# frozen_string_literal: true

require 'spec_helper'
require 'websocket/driver'

RSpec.describe RubyLLM::Transport::WebsocketConnection do
  let(:config) { RubyLLM::Configuration.new }

  it 'blocks accidental external connections in non-live specs' do
    expect { described_class.open('wss://example.com', headers: {}, config:) { nil } }
      .to raise_error(RuntimeError, /External socket connections require a :live spec/)
  end

  def with_server(echo: true)
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    worker = Thread.new { run_server(server.accept, echo:) }
    yield "ws://127.0.0.1:#{port}", worker
  ensure
    server&.close
    worker&.join(1)
    worker&.kill if worker&.alive?
  end

  def run_server(socket, echo:)
    driver = WebSocket::Driver.server(socket)
    driver.on(:connect) { driver.start }
    if echo
      driver.on(:message) do |event|
        event.data.encoding == Encoding::BINARY ? driver.binary(event.data) : driver.text(event.data)
      end
    end
    driver.on(:close) { socket.close }
    driver.parse(socket.readpartial(16_384)) until socket.closed?
  rescue IOError, Errno::ECONNRESET
    nil
  ensure
    socket.close unless socket.closed?
  end

  it 'performs a real WebSocket handshake and exchanges frames' do
    with_server do |url, _worker|
      described_class.open(url, headers: {}, config:) do |connection|
        connection.send_text('Hello Ruby')
        expect(connection.read).to eq('Hello Ruby')
      end
    end
  end

  it 'closes the socket when the caller raises' do
    with_server do |url, worker|
      expect do
        described_class.open(url, headers: {}, config:) { raise 'Stopped' }
      end.to raise_error(RuntimeError, 'Stopped')
      expect(worker.join(1)).to eq(worker)
    end
  end

  it 'preserves arbitrary binary frame bytes' do
    with_server do |url, _worker|
      described_class.open(url, headers: {}, config:) do |connection|
        connection.send_binary("\xFF\x00\x80".b)
        expect(connection.read).to eq("\xFF\x00\x80".b)
      end
    end
  end

  it 'stops the writer when the connection closes before an acknowledgement' do
    skip 'JRuby misses a read while another thread writes the socket' unless RUBY_ENGINE == 'ruby'

    writer = nil
    with_server do |url, _worker|
      expect do
        described_class.open(url, headers: {}, config:) do |connection|
          write = lambda do |socket|
            writer = Thread.current
            socket.send_text('Waiting for an acknowledgement')
            Queue.new.pop
          end
          connection.each_message(write:) { connection.close }
        end
      end.to raise_error(RubyLLM::Error, /before outgoing messages finished/)
    end
    expect(writer).not_to be_alive
  end

  it 'rejects an untrusted TLS certificate' do
    server = TCPServer.new('127.0.0.1', 0)
    key = OpenSSL::PKey::RSA.new(2048)
    certificate = OpenSSL::X509::Certificate.new
    certificate.subject = certificate.issuer = OpenSSL::X509::Name.parse('/CN=localhost')
    certificate.public_key = key.public_key
    certificate.not_before = Time.now - 60
    certificate.not_after = Time.now + 60
    certificate.sign(key, OpenSSL::Digest.new('SHA256'))
    context = OpenSSL::SSL::SSLContext.new
    context.cert = certificate
    context.key = key
    worker = Thread.new do
      socket = OpenSSL::SSL::SSLSocket.new(server.accept, context)
      socket.sync_close = true
      socket.accept
    rescue OpenSSL::SSL::SSLError, SystemCallError
      nil
    ensure
      socket&.close
    end

    expect do
      described_class.open("wss://127.0.0.1:#{server.addr[1]}", headers: {}, config:) { nil }
    end.to raise_error(RubyLLM::ConnectionError, /certificate verify failed/)
  ensure
    server&.close
    worker&.join(1)
  end

  it 'delivers messages received before a close frame that carries an error' do
    server = TCPServer.new('127.0.0.1', 0)
    thread = Thread.new { run_abnormal_close(server.accept) }
    received = []

    expect do
      described_class.open("ws://127.0.0.1:#{server.addr[1]}", headers: {}, config:) do |connection|
        while (message = connection.read(timeout: 2))
          received << message
        end
      end
    end.to raise_error(RubyLLM::Error, /closed with code 1011/)
    expect(received).to eq(['the last transcript'])
  ensure
    thread&.join(2)
    server&.close
  end

  def run_abnormal_close(socket)
    request = +''
    request << socket.readpartial(4096) until request.include?("\r\n\r\n")
    key = request[/Sec-WebSocket-Key: (.+)\r/i, 1]
    accept = Base64.strict_encode64(Digest::SHA1.digest("#{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
    socket.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                 "Sec-WebSocket-Accept: #{accept}\r\n\r\n")
    frame = ->(opcode, payload) { [0x80 | opcode, payload.bytesize].pack('CC') + payload.b }
    socket.write(frame.call(1, 'the last transcript') + frame.call(8, "#{[1011].pack('n')}done"))
    socket.read
  rescue IOError, SystemCallError
    nil
  ensure
    socket.close
  end

  it 'delivers a queued message when answering the close frame fails' do
    connection = described_class.new('ws://127.0.0.1:9/', headers: {}, config:)
    connection.instance_variable_set(:@socket, instance_double(Socket))
    allow(connection).to receive(:read_frame) do
      connection.instance_variable_get(:@messages) << 'the last transcript'
      raise Errno::EPIPE
    end

    expect(connection.read(timeout: 1)).to eq('the last transcript')
  end

  it 'connects to an IPv6 address without its URL brackets' do
    connection = described_class.new('ws://[::1]:9/', headers: {}, config:)
    allow(Socket).to receive(:tcp).and_return(instance_double(Socket))

    connection.send(:open_socket, Float::INFINITY)

    expect(Socket).to have_received(:tcp).with('::1', 9, connect_timeout: anything, resolv_timeout: anything)
  end

  def connect_timeout_within(seconds_to_deadline)
    connection = described_class.new('ws://127.0.0.1:9/', headers: {}, config:)
    allow(Socket).to receive(:tcp).and_return(instance_double(Socket))

    connection.send(:open_socket, Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds_to_deadline)

    timeout = nil
    expect(Socket).to have_received(:tcp) { |*, connect_timeout:, **| timeout = connect_timeout }
    timeout
  end

  it 'waits connect_timeout for the socket to connect' do
    config.connect_timeout = 2

    expect(connect_timeout_within(60)).to be_within(0.5).of(2)
  end

  it 'waits request_timeout for the socket to connect without a connect_timeout' do
    config.request_timeout = 7

    expect(connect_timeout_within(7)).to be_within(0.5).of(7)
  end

  it 'never waits past the request deadline for the socket to connect' do
    config.connect_timeout = 5

    expect(connect_timeout_within(0.2)).to be_within(0.15).of(0.2)
  end

  it 'gives up before connecting when the opening deadline has passed' do
    connection = described_class.new('ws://127.0.0.1:9/', headers: {}, config:)
    allow(Socket).to receive(:tcp)
    expired = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 1

    expect { connection.send(:open_socket, expired) }.to raise_error(RubyLLM::Error, /timed out/)
    expect(Socket).not_to have_received(:tcp)
  end

  it 'gives a slow host lookup only what is left of connect_timeout' do
    config.request_timeout = 40
    config.connect_timeout = 0.2
    allow(Socket).to receive(:tcp) { sleep 30 }

    expect(seconds_to_fail_opening('ws://127.0.0.1:9/')).to be < 2
  end

  it 'holds every address of a host to one connect_timeout' do
    config.request_timeout = 40
    config.connect_timeout = 0.2
    allow(Socket).to receive(:tcp) do |*, connect_timeout:, **|
      20.times { sleep connect_timeout }
    end

    expect(seconds_to_fail_opening('ws://127.0.0.1:9/')).to be < 2
  end

  it 'never lets a stalled connect outlive the request deadline' do
    config.request_timeout = 0.2
    config.connect_timeout = 30
    allow(Socket).to receive(:tcp) { sleep 30 }

    expect(seconds_to_fail_opening('ws://127.0.0.1:9/')).to be < 2
  end

  def with_silent_tls_server
    server = TCPServer.new('127.0.0.1', 0)
    accepted = []
    acceptor = Thread.new { loop { accepted << server.accept } }
    yield "wss://127.0.0.1:#{server.addr[1]}"
  ensure
    acceptor&.kill&.join
    accepted&.each(&:close)
    server&.close
  end

  def seconds_to_fail_opening(url)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect { described_class.open(url, headers: {}, config:) { nil } }.to raise_error(RubyLLM::Error, /timed out/)
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  it 'waits connect_timeout for the TLS handshake' do
    config.request_timeout = 5
    config.connect_timeout = 0.2

    with_silent_tls_server { |url| expect(seconds_to_fail_opening(url)).to be < 2 }
  end

  it 'never waits past request_timeout for the TLS handshake' do
    config.request_timeout = 0.2
    config.connect_timeout = 5

    with_silent_tls_server { |url| expect(seconds_to_fail_opening(url)).to be < 2 }
  end

  it 'bounds a read when the peer sends no frames' do
    config.request_timeout = 0.5
    with_server(echo: false) do |url, _worker|
      described_class.open(url, headers: {}, config:) do |connection|
        expect { connection.read }.to raise_error(RubyLLM::Error, /timed out/)
      end
    end
  end

  it 'keeps waiting for a frame when a socket wait returns early without one' do
    early = nil
    allow(Socket).to receive(:tcp).and_wrap_original do |original, *arguments, **options|
      original.call(*arguments, **options).tap do |socket|
        socket.define_singleton_method(:wait_readable) do |timeout|
          return super(timeout) unless early

          early.call
          early = nil
        end
      end
    end

    with_server do |url, _worker|
      described_class.open(url, headers: {}, config:) do |connection|
        early = -> { connection.send_text('Hello Ruby') }
        expect(connection.read).to eq('Hello Ruby')
      end
    end
  end

  it 'ends a blocked read when another thread closes the connection' do
    skip 'JRuby misses a read while another thread writes the socket' unless RUBY_ENGINE == 'ruby'

    with_server(echo: false) do |url, _worker|
      described_class.open(url, headers: {}, config:) do |connection|
        entered = Queue.new
        allow(connection).to receive(:wait_for_socket).and_wrap_original do |original, *args|
          entered << true
          original.call(*args)
        end
        reader = Thread.new { connection.read }
        entered.pop
        connection.close

        expect(reader.join(1)).to eq(reader)
        expect(reader.value).to be_nil
      ensure
        reader&.kill&.join
      end
    end
  end

  it 'rejects a configured proxy before opening a socket' do
    config.http_proxy = 'socks5://localhost:1080'
    allow(Socket).to receive(:tcp)

    expect { described_class.open('wss://example.com', headers: {}, config:) { nil } }
      .to raise_error(ArgumentError, /do not support HTTP proxies/)
    expect(Socket).not_to have_received(:tcp)
  end

  it 'rejects configured TLS options before opening a socket' do
    config.ssl = { ca_file: '/certs/internal-ca.pem' }
    allow(Socket).to receive(:tcp)

    expect { described_class.open('wss://example.com', headers: {}, config:) { nil } }
      .to raise_error(ArgumentError, /do not support TLS options/)
    expect(Socket).not_to have_received(:tcp)
  end

  it 'requires the optional driver with an actionable error' do
    connection = described_class.new('wss://example.com', headers: {}, config:)
    allow(connection).to receive(:require).with('websocket/driver').and_raise(LoadError)

    expect { connection.connect }.to raise_error(LoadError, /Add gem "websocket-driver"/)
  end

  it 'rejects unsupported URL schemes and URL credentials' do
    expect { described_class.new('https://example.com', headers: {}, config:) }
      .to raise_error(ArgumentError, /must use ws or wss/)
    expect { described_class.new('wss://secret@example.com', headers: {}, config:) }
      .to raise_error(ArgumentError, /must not contain credentials/)
  end

  it 'fails if the peer closes without a WebSocket close frame' do
    server = TCPServer.new('127.0.0.1', 0)
    worker = Thread.new { server.accept.close }

    expect do
      described_class.open("ws://127.0.0.1:#{server.addr[1]}", headers: {}, config:) { nil }
    end.to raise_error(RubyLLM::Error, /without a close frame/)
  ensure
    server&.close
    worker&.join(1)
  end

  describe 'failures an HTTP request reports as RubyLLM errors' do
    def open_refused(status)
      server = TCPServer.new('127.0.0.1', 0)
      worker = Thread.new do
        socket = server.accept
        socket.gets("\r\n\r\n")
        socket.write("HTTP/1.1 #{status} Refused\r\nRetry-After: 7\r\nContent-Length: 0\r\n\r\n")
        socket.close
      end
      described_class.open("ws://127.0.0.1:#{server.addr[1]}", headers: {}, config:) { nil }
    ensure
      server&.close
      worker&.join(1)
    end

    { 400 => RubyLLM::BadRequestError, 401 => RubyLLM::UnauthorizedError, 429 => RubyLLM::RateLimitError,
      503 => RubyLLM::ServiceUnavailableError }.each do |status, error_class|
      it "raises #{error_class} when the handshake answers #{status}" do
        expect { open_refused(status) }.to raise_error(error_class) { |error|
          expect(error.response).to have_attributes(status:, headers: include('Retry-After' => '7'))
        }
      end
    end

    it 'raises ConnectionError when the connection is refused' do
      port = TCPServer.open('127.0.0.1', 0) { |server| server.addr[1] }

      expect { described_class.open("ws://127.0.0.1:#{port}", headers: {}, config:) { nil } }
        .to raise_error(RubyLLM::ConnectionError) { |error|
          expect(error.cause).to be_a(Errno::ECONNREFUSED)
          expect(error).not_to be_timeout
        }
    end

    it 'tells a timeout apart' do
      config.request_timeout = 0.2
      with_server(echo: false) do |url, _worker|
        described_class.open(url, headers: {}, config:) do |connection|
          expect { connection.read }.to raise_error(RubyLLM::ConnectionError) { |error| expect(error).to be_timeout }
        end
      end
    end

    it 'tells a connect timeout apart' do
      allow(Socket).to receive(:tcp).and_raise(Errno::ETIMEDOUT)

      expect { described_class.open('ws://127.0.0.1:9/', headers: {}, config:) { nil } }
        .to raise_error(RubyLLM::ConnectionError) { |error| expect(error).to be_timeout }
    end

    it 'times out a read whose deadline has already passed' do
      with_server(echo: false) do |url, _worker|
        described_class.open(url, headers: {}, config:) do |connection|
          expect { connection.read(timeout: 0) }
            .to raise_error(RubyLLM::ConnectionError) { |error| expect(error).to be_timeout }
        end
      end
    end

    it 'raises ConnectionError when a read fails with IOError' do
      connection = described_class.new('ws://127.0.0.1:9/', headers: {}, config:)
      allow(connection).to receive(:read_frame).and_raise(IOError, 'stream closed')

      expect { connection.read(timeout: 1) }.to raise_error(RubyLLM::ConnectionError, 'stream closed')
    end

    it 'raises ConnectionError when a send fails with IOError' do
      connection = described_class.new('ws://127.0.0.1:9/', headers: {}, config:)
      driver = instance_double(WebSocket::Driver::Client)
      allow(driver).to receive(:text).and_raise(IOError, 'closed stream')
      allow(driver).to receive(:binary).and_raise(IOError, 'closed stream')
      connection.instance_variable_set(:@driver, driver)
      allow(connection).to receive(:ensure_open)

      expect { connection.send_text('hello') }.to raise_error(RubyLLM::ConnectionError, 'closed stream')
      expect { connection.send_binary('hello') }.to raise_error(RubyLLM::ConnectionError, 'closed stream')
    end

    it 'ends a read quietly when it fails after the connection closed' do
      connection = described_class.new('ws://127.0.0.1:9/', headers: {}, config:)
      allow(connection).to receive(:read_frame) do
        connection.instance_variable_set(:@closed, true)
        raise IOError, 'closed stream'
      end

      expect(connection.read(timeout: 1)).to be_nil
    end

    it 'keeps the driver error when the handshake fails with a successful status' do
      server = TCPServer.new('127.0.0.1', 0)
      worker = Thread.new do
        socket = server.accept
        socket.gets("\r\n\r\n")
        socket.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                     "Sec-WebSocket-Accept: wrong\r\n\r\n")
        socket.read
      rescue IOError, SystemCallError
        nil
      ensure
        socket&.close
      end

      expect { described_class.open("ws://127.0.0.1:#{server.addr[1]}", headers: {}, config:) { nil } }
        .to raise_error(RubyLLM::Error, /Sec-WebSocket-Accept/) { |error| expect(error.response).to be_nil }
    ensure
      server&.close
      worker&.join(1)
    end

    it 'raises ConnectionError when a write fails' do
      with_server do |url, _worker|
        described_class.open(url, headers: {}, config:) do |connection|
          allow(connection).to receive(:write).and_raise(Errno::EPIPE)

          expect { connection.send_text('hello') }.to raise_error(RubyLLM::ConnectionError)
          expect { connection.send_binary('hello') }.to raise_error(RubyLLM::ConnectionError)
        end
      end
    end
  end
end
