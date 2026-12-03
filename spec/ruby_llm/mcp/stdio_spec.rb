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

  it 'reports a command that is not installed as unavailable' do
    expect { child('ruby-llm-no-such-command') }
      .to raise_error(described_class::Unavailable, /ruby-llm-no-such-command could not start: No such file/)
  end

  it 'reports a directory that does not exist as unavailable' do
    expect { child(directory: '/no/such/directory') }.to raise_error(described_class::Unavailable, /could not start/)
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
