# frozen_string_literal: true

require 'spec_helper'
require 'timeout'
require 'tmpdir'

RSpec.describe RubyLLM::MCP::Stdio do
  let(:server) do
    <<~RUBY
      require 'json'
      $stdout.sync = true
      while (line = $stdin.gets)
        puts JSON.generate(id: JSON.parse(line)['id'], env: ENV.to_h, directory: Dir.pwd)
      end
    RUBY
  end

  around do |example|
    original = ENV.to_h
    example.run
  ensure
    ENV.replace(original)
  end

  def child(command = RbConfig.ruby, **options)
    stdio = described_class.new([command, '-e', server], **options)
    stdio.request({ id: 1, method: 'probe' })
  ensure
    stdio.close
  end

  it 'reports a server that is not running when listening to its session' do
    stdio = described_class.new([RbConfig.ruby, '-e', server])

    expect { stdio.listen(nil) { nil } }.to raise_error(RubyLLM::MCP::Stdio::Unavailable, /exited/)
  end

  it 'passes a single executable path with spaces to the OS as one argument' do
    stub_const('RUBY_ENGINE', 'ruby')
    Dir.mktmpdir do |directory|
      path = 'MCP server.exe'
      File.write(File.join(directory, path), '')
      stdio = described_class.new([path], directory:)
      allow(Open3).to receive(:popen2).and_raise(Errno::ENOENT)

      expect { stdio.request({ id: 1, method: 'probe' }) }.to raise_error(described_class::Unavailable)
      expect(Open3).to have_received(:popen2).with(anything, [File.join(directory, path), path], anything)
    end
  end

  it 'resolves rooted Windows paths against the drive of the server directory' do
    stub_const('RUBY_ENGINE', 'jruby')
    command = '/MCP server.exe'
    directory = 'C:/servers'
    path = 'C:/MCP server.exe'
    allow(Gem).to receive(:win_platform?).and_return(true)
    allow(File).to receive(:absolute_path).and_call_original
    allow(File).to receive(:absolute_path).with(command, directory).and_return(path)
    allow(File).to receive(:file?).and_call_original
    allow(File).to receive(:file?).with(path).and_return(true)

    expect(described_class.new([command], directory:).send(:spawn_command)).to eq([[path, command]])
  end

  it 'resolves a relative working directory before starting the server' do
    Dir.mktmpdir('server', '.') do |folder|
      directory = File.basename(folder)
      command = 'MCP server'
      stdio = described_class.new([command], directory:)

      expect(stdio.send(:executable_path, command)).to eq(File.join(Dir.pwd, directory, command))
    end
  end

  it 'quotes a lone script name for the JRuby shell', skip: Gem.win_platform? do
    stub_const('RUBY_ENGINE', 'jruby')
    Dir.mktmpdir do |directory|
      command = "MCP server's $test"
      path = File.join(directory, command)
      File.write(path, '')

      expect(described_class.new([command], directory:).send(:spawn_command)).to eq([Shellwords.escape(path)])
    end
  end

  it 'starts a spaced executable relative to the server directory', skip: Gem.win_platform? do
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'MCP server')
      File.write(path, <<~SH)
        #!/bin/sh
        read -r request
        echo '{"id":1,"result":"ready"}'
        read -r request
      SH
      File.chmod(0o700, path)
      stdio = described_class.new([File.basename(path)], directory:)

      expect(stdio.request({ id: 1, method: 'probe' })['result']).to eq('ready')
    ensure
      stdio&.close
    end
  end

  it 'starts a script by the name of its symlink', skip: Gem.win_platform? do
    Dir.mktmpdir do |directory|
      target = File.join(directory, 'server')
      path = File.join(directory, 'MCP server')
      File.write(target, <<~SH)
        #!/bin/sh
        read -r request
        [ "${0##*/}" = "MCP server" ] || exit 3
        echo '{"id":1,"result":"ready"}'
        read -r request
      SH
      File.chmod(0o700, target)
      File.symlink(target, path)
      stdio = described_class.new([path], directory:)

      expect(stdio.request({ id: 1, method: 'probe' })['result']).to eq('ready')
    ensure
      stdio&.close
    end
  end

  it 'follows a symlink before traversing its parent', skip: Gem.win_platform? do
    Dir.mktmpdir do |directory|
      Dir.mkdir(File.join(directory, 'other'))
      Dir.mkdir(File.join(directory, 'other/sub'))
      File.symlink('other/sub', File.join(directory, 'link'))
      target = File.join(directory, 'other/MCP server')
      File.write(target, '')
      command = 'link/../MCP server'

      path = described_class.new([command], directory:).send(:executable_path, command)
      expect(File.identical?(path, target)).to be(true)
    end
  end

  it 'checks for spaces even in a path containing invalid UTF-8', skip: Gem.win_platform? do
    stub_const('RUBY_ENGINE', 'ruby')
    command = "MCP server\xFF"
    path = File.join(Dir.pwd, command)
    allow(File).to receive(:file?).and_call_original
    allow(File).to receive(:file?).with(path).and_return(true)

    expect(described_class.new([command]).send(:spawn_command)).to eq([[path, command]])
  end

  it 'leaves a command line alone when it names a directory' do
    Dir.mktmpdir do |directory|
      command = 'npx server'
      Dir.mkdir(File.join(directory, command))

      expect(described_class.new([command], directory:).send(:spawn_command)).to eq([command])
    end
  end

  it 'keeps arguments after a spaced executable and leaves bare commands on PATH' do
    Dir.mktmpdir do |directory|
      [['MCP server', '--stdio'], ['server']].each do |command|
        File.write(File.join(directory, command.first), '')
        stdio = described_class.new(command, directory:)

        expect(stdio.send(:spawn_command)).to eq(command)
      end
    end
  end

  it 'preserves a single command line containing arguments' do
    command = 'npx -y server'
    stdio = described_class.new([command])
    allow(Open3).to receive(:popen2).and_raise(Errno::ENOENT)

    expect { stdio.request({ id: 1, method: 'probe' }) }.to raise_error(described_class::Unavailable)
    expect(Open3).to have_received(:popen2).with(anything, command, anything)
  end

  it 'reports a command that is not installed as unavailable' do
    expect { child('ruby-llm-no-such-command') }
      .to raise_error(described_class::Unavailable, /ruby-llm-no-such-command could not start: No such file/)
  end

  it 'reports a directory that does not exist as unavailable' do
    expect { child(directory: '/no/such/directory') }.to raise_error(described_class::Unavailable, /could not start/)
  end

  it 'waits past a check for a server that is slow to answer' do
    stub_const("#{described_class}::CHECK_INTERVAL", 0.05)
    script = "require 'json'; $stdin.gets; sleep 0.3; puts JSON.generate(id: 1, slow: true); $stdout.flush; $stdin.gets"
    stdio = described_class.new([RbConfig.ruby, '-e', script], timeout: 10)

    expect(stdio.request({ id: 1, method: 'probe' })).to include('slow' => true)
  ensure
    stdio.close
  end

  it 'hears the changes the listener reads itself' do
    stub_const("#{described_class}::CHECK_INTERVAL", 60)
    script = <<~RUBY
      require 'json'
      $stdin.gets
      meta = { 'io.modelcontextprotocol/subscriptionId' => 1 }
      puts
      2.times { puts JSON.generate(method: 'notifications/tools/list_changed', params: { _meta: meta }) }
      puts JSON.generate(id: 1, result: {})
      $stdout.flush
      $stdin.gets
    RUBY
    stdio = described_class.new([RbConfig.ruby, '-e', script])
    heard = []
    reply = Timeout.timeout(20) do
      stdio.listen({ id: 1, method: 'subscriptions/listen' }) { |change| heard << change['method'] }
    end

    expect([heard.size, reply['id']]).to eq([2, 1])
  ensure
    stdio.close
  end

  context 'with an env callable slower than the timeout' do
    let(:clock) { { elapsed: 0 } }
    let(:stdio) do
      described_class.new([RbConfig.ruby, '-e', server], timeout: 20, env: -> { (clock[:elapsed] += 30) && {} })
    end

    before { allow(stdio).to(receive(:monotonic_now).and_wrap_original { |now| now.call + clock[:elapsed] }) }

    after { stdio.close }

    it 'gives a request its whole timeout once the server has started' do
      expect(stdio.request({ id: 1, method: 'probe' })['id']).to eq(1)
    end

    it 'gives a notification its whole timeout once the server has started' do
      expect(stdio.notify({ method: 'probe', text: 'x' * 500_000 })).to be_nil
    end
  end

  it 'holds replies to the server to the deadline of the request' do
    script = "require 'json'; 5000.times { |id| puts JSON.generate(id:, method: 'ping') }; $stdout.flush; sleep"
    stub_const("#{described_class}::SHUTDOWN_GRACE", 0.2)
    stdio = described_class.new([RbConfig.ruby, '-e', script], timeout: 60)
    stdio.send(:start)
    stdio.instance_variable_get(:@stdout).wait_readable(20)

    expect { Timeout.timeout(15) { stdio.request({ id: 'probe', method: 'probe' }, timeout: 1) } }
      .to raise_error(described_class::Unavailable, /in time/)
  ensure
    stdio.close
  end

  describe 'a request larger than the pipe buffer' do
    let(:message) { { id: 1, method: 'probe', text: 'x' * 500_000 } }

    before { stub_const("#{described_class}::SHUTDOWN_GRACE", 0.2) }

    def request(script, timeout:)
      stdio = described_class.new([RbConfig.ruby, '-rjson', '-e', script], timeout:)
      Timeout.timeout(20) { stdio.request(message) }
    ensure
      stdio.close
    end

    it 'times out when the server stops reading' do
      expect { request('sleep', timeout: 0.5) }.to raise_error(described_class::Unavailable, /in time/)
    end

    it 'stops when the chat is cancelled' do
      allow(RubyLLM::Support::Cancellation).to receive(:check).and_raise(RubyLLM::CancelledError)

      expect { request('sleep', timeout: 30) }.to raise_error(RubyLLM::CancelledError)
    end

    it 'reaches a server that writes more than the pipe buffer before it reads on' do
      script = <<~RUBY
        $stdin.readpartial(1)
        puts JSON.generate(id: 0, text: 'y' * 500_000)
        $stdin.gets
        puts JSON.generate(id: 1, read: true)
        $stdout.flush
        $stdin.gets
      RUBY

      expect(request(script, timeout: 10)).to include('read' => true)
    end

    it 'ends the process when only part of the message was written' do
      stdio = described_class.new([RbConfig.ruby, '-e', 'sleep'], timeout: 0.5)
      stdio.send(:start)
      process = stdio.instance_variable_get(:@process)

      expect { stdio.request(message) }.to raise_error(described_class::Unavailable, /in time/)
      expect(process.join(5)).to be(process)
    ensure
      stdio.close
    end

    it 'keeps the process when none of the message was written' do
      stub_const("#{described_class}::CHECK_INTERVAL", 0.05)
      stdio = described_class.new([RbConfig.ruby, '-e', 'sleep'], timeout: 0.5)
      stdio.send(:start)
      stdin = stdio.instance_variable_get(:@stdin)
      nil until stdin.write_nonblock('x' * 65_536, exception: false) == :wait_writable
      nil until stdin.write_nonblock('x', exception: false) == :wait_writable

      expect { stdio.request(message) }.to raise_error(described_class::Unavailable, /in time/)
      expect(stdio.instance_variable_get(:@process)).to be_alive
    ensure
      stdio.close
    end

    it 'waits for a server that is slow to read' do
      script = 'sleep 0.3; $stdin.gets; puts JSON.generate(id: 1, read: true); $stdout.flush; $stdin.gets'

      expect(request(script, timeout: 10)).to include('read' => true)
    end

    it 'reports a server that closes its stdout before it reads on', skip: Gem.win_platform? do
      stdio = described_class.new(['sh', '-c', 'exec 1>&-; sleep 30'], timeout: 10)

      expect { stdio.request(message) }.to raise_error(described_class::Unavailable, /exited/)
    ensure
      stdio.close
    end

    it 'carries on when there is nothing to read after all', skip: Gem.win_platform? do
      stdio = described_class.new([RbConfig.ruby, '-e', server], timeout: 10)
      stdio.send(:start)
      stdout = stdio.instance_variable_get(:@stdout)
      allow(IO).to receive(:select).and_return([[stdout], [], []])

      expect(stdio.request(message)['id']).to eq(1)
      expect(IO).to have_received(:select).at_least(:once)
    ensure
      stdio.close
    end

    it 'waits on the pipe itself where it can', skip: Gem.win_platform? do
      stub_const("#{described_class}::CHECK_INTERVAL", 60)
      stub_const("#{described_class}::WRITE_CHECK", 60)
      script = 'sleep 0.3; $stdin.gets; puts JSON.generate(id: 1, read: true); $stdout.flush; $stdin.gets'

      expect(request(script, timeout: 60)).to include('read' => true)
    end

    context 'when a full pipe is always reported as writable' do
      before do
        allow(Gem).to receive(:win_platform?).and_return(true)
        allow(IO).to receive(:select).and_wrap_original do |select, readers, writers, errors, wait|
          readable, = select.call(readers, nil, errors, writers ? 0 : wait)
          [readable || [], writers || [], []] if readable || writers
        end
      end

      it 'waits between tries until the deadline' do
        passes = 0
        allow(RubyLLM::Support::Cancellation).to receive(:check) { passes += 1 }

        expect { request('sleep', timeout: 0.5) }.to raise_error(described_class::Unavailable, /in time/)
        expect(passes).to be_between(1, 100)
      end

      it 'waits no longer than the deadline allows' do
        stub_const("#{described_class}::WRITE_CHECK", 60)

        expect { request('sleep', timeout: 0.5) }.to raise_error(described_class::Unavailable, /in time/)
      end

      it 'writes on soon after the server reads again' do
        stub_const("#{described_class}::CHECK_INTERVAL", 60)
        script = 'sleep 0.3; $stdin.gets; puts JSON.generate(id: 1, read: true); $stdout.flush; $stdin.gets'

        expect(request(script, timeout: 60)).to include('read' => true)
      end

      it 'reads what the server writes meanwhile' do
        script = "$stdin.readpartial(1); puts 'y' * 500_000; $stdin.gets; puts JSON.generate(id: 1, read: true); " \
                 '$stdout.flush; $stdin.gets'

        expect(request(script, timeout: 10)).to include('read' => true)
      end

      it 'stops when the chat is cancelled' do
        checks = 0
        allow(RubyLLM::Support::Cancellation).to receive(:check) { raise RubyLLM::CancelledError if (checks += 1) > 2 }

        expect { request('sleep', timeout: 30) }.to raise_error(RubyLLM::CancelledError)
      end
    end

    it 'stops writing to a server that keeps reading past the deadline' do
      stdio = described_class.new([RbConfig.ruby, '-e', 'sleep'], timeout: 5)
      stdio.send(:start)
      elapsed = 0
      allow(stdio).to(receive(:monotonic_now).and_wrap_original { |now| now.call + (elapsed += 1) })
      allow(stdio.instance_variable_get(:@stdin)).to receive(:write_nonblock).and_return(1_000)

      expect { stdio.notify(message) }.to raise_error(described_class::Unavailable, /in time/)
    ensure
      stdio.close
    end

    it 'forgets what a stopped server left unread' do
      stdio = described_class.new([RbConfig.ruby, '-e', 'sleep'])
      stdio.send(:start)
      stdio.instance_variable_get(:@buffer) << '{"id":1'
      stdio.close

      expect(stdio.instance_variable_get(:@buffer)).to be_empty
    end

    it 'starts the server again for the next request' do
      Dir.mktmpdir do |directory|
        marker = File.join(directory, 'stuck')
        script = "unless File.exist?('#{marker}')\nFile.write('#{marker}', '')\nsleep\nend\n#{server}"
        stdio = described_class.new([RbConfig.ruby, '-e', script], timeout: 1)
        stdio.send(:start)
        Timeout.timeout(20) { sleep 0.05 until File.exist?(marker) }

        expect { Timeout.timeout(20) { stdio.request(message) } }.to raise_error(described_class::Unavailable)
        expect(stdio.request({ id: 2, method: 'probe' }, timeout: 20)['id']).to eq(2)
      ensure
        stdio.close
      end
    end
  end

  describe 'a server that stops reading while it runs' do
    before { stub_const("#{described_class}::SHUTDOWN_GRACE", 0.2) }

    def closed_stdin
      stdio = described_class.new(['sh', '-c', 'exec 0<&-; echo ready; sleep 30'], timeout: 10)
      stdio.send(:start)
      stdio.instance_variable_get(:@stdout).wait_readable(5)
      yield stdio
    ensure
      stdio.close
    end

    it 'is reported as exited', skip: Gem.win_platform? do
      closed_stdin do |stdio|
        expect { stdio.request({ id: 1, method: 'probe' }) }.to raise_error(described_class::Unavailable, /exited/)
      end
    end

    it 'is stopped', skip: Gem.win_platform? do
      closed_stdin do |stdio|
        process = stdio.instance_variable_get(:@process)
        expect { stdio.notify({ method: 'probe' }) }.to raise_error(described_class::Unavailable)

        expect(process.join(5)).to be(process)
      end
    end

    it 'is reported as exited when its stdin is closed on this side' do
      stdio = described_class.new([RbConfig.ruby, '-e', server])
      stdio.send(:start)
      stdio.instance_variable_get(:@stdin).close

      expect { stdio.request({ id: 1, method: 'probe' }) }.to raise_error(described_class::Unavailable, /exited/)
    ensure
      stdio.close
    end
  end

  describe '#cancel' do
    let(:notice) { { method: 'notifications/cancelled', params: { requestId: 1 } } }
    let(:server) do
      <<~RUBY
        require 'json'
        $stdout.sync = true
        seen = []
        while (line = $stdin.gets)
          message = JSON.parse(line)
          puts JSON.generate(id: message['id'], seen:) if message['id']
          seen << message['method']
        end
      RUBY
    end
    let(:stdio) { described_class.new([RbConfig.ruby, '-e', server]) }

    after { stdio.close }

    it 'starts no process when none is alive' do
      allow(Open3).to receive(:popen2).and_call_original

      expect(stdio.cancel(notice)).to be_nil
      expect(Open3).not_to have_received(:popen2)
    end

    it 'writes the notice when a process is alive' do
      stdio.request({ id: 1, method: 'probe' })

      expect(stdio.cancel(notice)).to be_nil
      expect(stdio.request({ id: 2, method: 'probe' })['seen']).to eq(%w[probe notifications/cancelled])
    end

    it 'writes the notice through a full pipe in a cancelled chat', skip: Gem.win_platform? do
      script = "require 'json'\nputs 'ready'\n$stdout.flush\nsleep 0.3\n#{server}"
      stdio = described_class.new([RbConfig.ruby, '-e', script])
      stdio.send(:start)
      stdio.send(:next_line, Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30)
      stdin = stdio.instance_variable_get(:@stdin)
      pad = "#{JSON.generate(method: 'pad')}\n"
      nil until stdin.write_nonblock(pad, exception: false) == :wait_writable

      cancelled = -> { raise RubyLLM::CancelledError }
      expect(RubyLLM::Support::Cancellation.watch(cancelled) { stdio.cancel(notice) }).to be_nil
      expect(stdio.request({ id: 2, method: 'probe' }, timeout: 20)['seen'].last).to eq('notifications/cancelled')
    end

    it 'gives up on a notice the server cannot receive' do
      stdio.send(:start)
      stdio.instance_variable_get(:@stdin).close

      expect(stdio.cancel(notice)).to be_nil
    end
  end

  it 'replaces invalid bytes the server writes' do
    script = '$stdin.gets; $stdout.binmode; puts %({"id":1,"text":"caf\xE9 \xE2\x82\xAC"}); $stdout.flush; $stdin.gets'
    stdio = described_class.new([RbConfig.ruby, '-e', script])

    expect(stdio.request({ id: 1, method: 'probe' })['text']).to eq("caf\uFFFD €")
  ensure
    stdio.close
  end

  context 'with a line of invalid bytes' do
    let(:line) { %({"id":1,"text":"caf\xE9 €"}\n).b }
    let(:stdio) { described_class.new([RbConfig.ruby]) }

    it 'parses it frozen' do
      expect(stdio.send(:parse, line.freeze)['text']).to eq("caf\uFFFD €")
    end

    it 'leaves it as it was' do
      original = line.dup
      stdio.send(:parse, line)

      expect(line).to have_attributes(encoding: Encoding::BINARY, bytes: original.bytes)
    end
  end

  context 'with a request in flight while a subscription listens' do
    let(:server) do
      <<~RUBY
        require 'json'
        $stdout.sync = true
        meta = { 'io.modelcontextprotocol/subscriptionId' => 1 }
        while (line = $stdin.gets)
          next unless JSON.parse(line)['id'] == 2

          change = JSON.generate(method: 'notifications/tools/list_changed', params: { _meta: meta })
          puts change
          sleep 0.3
          puts change
          puts JSON.generate(id: 2, result: {})
        end
      RUBY
    end

    before { stub_const("#{described_class}::CHECK_INTERVAL", 30) }

    it 'hears each change the request reads as soon as it arrives' do
      stdio = described_class.new([RbConfig.ruby, '-e', server])
      heard = Queue.new
      listener = Thread.new { stdio.listen({ id: 1, method: 'subscriptions/listen' }) { heard << :change } }
      sleep 0.05 until stdio.instance_variable_get(:@subscriptions).any?
      request = Thread.new { stdio.request({ id: 2, method: 'tools/call' }) }

      expect(Array.new(2) { heard.pop(timeout: 15) }).to eq(%i[change change])
    ensure
      request&.join(15)
      listener&.kill
      stdio.close
    end

    it 'hears a change a request read just before the listener waited for output' do
      stdio = described_class.new([RbConfig.ruby, '-e', server])
      heard = Queue.new
      request = nil
      allow(stdio).to receive(:wait_for_output).and_wrap_original do |original, *arguments|
        request ||= Thread.new { stdio.request({ id: 2, method: 'tools/call' }) }.tap(&:join)
        original.call(*arguments)
      end
      listener = Thread.new { stdio.listen({ id: 1, method: 'subscriptions/listen' }) { heard << :change } }

      expect(Array.new(2) { heard.pop(timeout: 15) }).to eq(%i[change change])
    ensure
      listener&.kill
      stdio.close
    end

    it 'hands over a change read while a notification is being written' do
      script = <<~RUBY
        require 'json'
        $stdin.readpartial(1)
        meta = { 'io.modelcontextprotocol/subscriptionId' => 1 }
        puts JSON.generate(method: 'notifications/tools/list_changed', params: { _meta: meta })
        $stdout.flush
        $stdin.gets
      RUBY
      stdio = described_class.new([RbConfig.ruby, '-e', script])
      subscription = described_class::Subscription.open(1)
      stdio.send(:start)
      stdio.instance_variable_get(:@subscriptions) << subscription

      stdio.notify({ method: 'probe', text: 'x' * 500_000 })

      expect(subscription.messages.pop(timeout: 0)).to include('method' => 'notifications/tools/list_changed')
    ensure
      subscription&.close
      stdio.close
    end

    it 'hears a change read while a request is being written' do
      stub_const("#{described_class}::CHECK_INTERVAL", 60)
      script = <<~RUBY
        require 'json'
        $stdin.gets
        $stdin.readpartial(1)
        meta = { 'io.modelcontextprotocol/subscriptionId' => 1 }
        puts JSON.generate(method: 'notifications/tools/list_changed', params: { _meta: meta, text: 'y' * 500_000 })
        $stdout.flush
        2.times { $stdin.gets }
      RUBY
      stdio = described_class.new([RbConfig.ruby, '-e', script])
      heard = Queue.new
      listener = Thread.new { stdio.listen({ id: 1, method: 'subscriptions/listen' }) { heard << :change } }
      sleep 0.05 until stdio.instance_variable_get(:@subscriptions).any?
      request = Thread.new { stdio.request({ id: 2, method: 'tools/call', text: 'x' * 500_000 }) }

      expect(heard.pop(timeout: 20)).to eq(:change)
    ensure
      request&.kill&.join
      listener&.kill
      stdio.close
    end
  end

  it 'keeps the application environment from the server' do
    parent = %w[
      FAKE_PROVIDER_API_KEY BUNDLE_GEMFILE BUNDLE_PATH RAILS_ENV SECRET_KEY_BASE NODE_EXTRA_CA_CERTS
      HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy
    ]
    parent.each { |name| ENV[name] = "parent-#{name}" }

    expect(child['env'].keys & parent).to be_empty
  end

  it 'passes on the variables a server needs to start' do
    skip 'the JRuby launcher script drops PROGRAMFILES(X86)' unless RUBY_ENGINE == 'ruby'

    inherited = %w[
      GEM_HOME GEM_PATH HOME LANG LC_ALL LC_CTYPE LOGNAME SHELL TERM TMPDIR USER
      APPDATA COMSPEC HOMEDRIVE HOMEPATH LOCALAPPDATA PATHEXT PROCESSOR_ARCHITECTURE
      PROGRAMDATA PROGRAMFILES PROGRAMFILES(X86) PROGRAMW6432 SYSTEMDRIVE SYSTEMROOT
      TEMP TMP USERNAME USERPROFILE WINDIR
    ].to_h { |name| [name, "inherited-#{name}"] }
    ENV.update(inherited)
    # Windows sets a 64-bit process's PROGRAMFILES from its PROGRAMW6432.
    inherited['PROGRAMFILES'] = inherited['PROGRAMW6432'] if Gem.win_platform?

    expect(child['env']).to include(inherited)
  end

  it 'finds the command on the inherited PATH' do
    skip 'the JRuby launcher script needs more on PATH' unless RUBY_ENGINE == 'ruby'

    ENV['PATH'] = File.dirname(RbConfig.ruby)

    expect(child(File.basename(RbConfig.ruby))['env']).to include('PATH' => ENV.fetch('PATH'))
  end

  it 'leaves out inherited variables the application has not set' do
    ENV.delete('LC_ALL')

    expect(child['env']).not_to have_key('LC_ALL')
  end

  it 'prefers env over the inherited value' do
    ENV['TERM'] = 'inherited'

    expect(child(env: { TERM: 'explicit' })['env']).to include('TERM' => 'explicit')
  end

  it 'prefers env over a parent variable it does not inherit' do
    ENV['FAKE_PROVIDER_API_KEY'] = 'sk-parent'

    expect(child(env: { FAKE_PROVIDER_API_KEY: 'sk-explicit' })['env'])
      .to include('FAKE_PROVIDER_API_KEY' => 'sk-explicit')
  end

  it 'still starts the server in its directory' do
    Dir.mktmpdir do |directory|
      expect(child(directory:)['directory']).to eq(File.realpath(directory))
    end
  end

  context 'with an env value that raises an I/O error' do
    let(:stdio) { described_class.new([RbConfig.ruby, '-e', server], env: -> { raise IOError, 'token file closed' }) }

    after { stdio.close }

    it 'raises it from a request instead of reporting that the server exited' do
      expect { stdio.request({ id: 1, method: 'probe' }) }.to raise_error(IOError, 'token file closed')
    end

    it 'raises it from a subscription instead of reporting that the server exited' do
      expect { stdio.listen({ id: 1, method: 'subscriptions/listen' }) { nil } }
        .to raise_error(IOError, 'token file closed')
    end
  end

  describe 'stopping a server that outlives its stdin' do
    before { stub_const("#{described_class}::SHUTDOWN_GRACE", 0.2) }

    def stopped?(pid)
      40.times do
        state = `ps -o stat= -p #{pid}`.strip
        return true if state.empty? || state.start_with?('Z')

        sleep 0.05
      end
      false
    end

    def stop_server(script)
      Dir.mktmpdir do |directory|
        path = File.join(directory, 'pid')
        stdio = described_class.new(['sh', '-c', script, 'sh', path])
        stdio.send(:start)
        begin
          Timeout.timeout(5) { sleep 0.05 until File.size?(path) }
        ensure
          stdio.close
        end
        yield path
      end
    end

    def stopped_child(script)
      stop_server(script) { |path| stopped?(File.read(path).to_i) }
    end

    it 'lets a server finish after its stdin closes', skip: Gem.win_platform? do
      script = 'echo $$ > "$1"; cat > /dev/null; sleep 0.05; touch "$1.done"'

      stop_server(script) { |path| expect(File).to exist("#{path}.done") }
    end

    it 'lets a server finish after the request to stop', skip: Gem.win_platform? do
      script = 'trap "sleep 0.05; touch \"\$1.done\"; exit" TERM; echo $$ > "$1"; sleep 30 </dev/null & wait'

      stop_server(script) { |path| expect(File).to exist("#{path}.done") }
    end

    it 'stops a child while the server waits for it', skip: Gem.win_platform? do
      expect(stopped_child('sleep 30 </dev/null & echo $! > "$1"; wait')).to be(true)
    end

    it 'stops a child the server leaves behind on exit', skip: Gem.win_platform? do
      expect(stopped_child('sleep 30 </dev/null & echo $! > "$1"; cat > /dev/null')).to be(true)
    end

    it 'stops a child that ignores the request to stop', skip: Gem.win_platform? do
      script = '(trap "" TERM; exec sleep 30 </dev/null) & echo $! > "$1"; wait'

      expect(stopped_child(script)).to be(true)
    end

    it 'kills only the server where the platform has no process groups' do
      allow(Gem).to receive(:win_platform?).and_return(true)
      allow(Process).to receive(:kill).and_call_original
      allow(Process).to receive(:kill).with('TERM', anything).and_raise(Errno::EINVAL)
      stdio = described_class.new([RbConfig.ruby, '-e', 'sleep 30'])
      stdio.send(:start)
      pid = stdio.instance_variable_get(:@process).pid

      stdio.close

      expect(Process).to have_received(:kill).with('KILL', pid)
    end
  end
end
