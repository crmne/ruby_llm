# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::CodeExecution::NodeInstallation do
  it "finds the node executable behind the PATH's node, and the installation around it" do
    skip 'node is not on the PATH' unless system('node', '-e', '0', out: File::NULL, err: File::NULL)

    node = described_class.new
    executable = File.realpath(`node -p process.execPath`.strip)

    expect(node.bin_dir).to eq(File.dirname(executable))
    expect(node.readable.first).to eq(File.dirname(executable, 2))
    expect(node.version).to eq(`node -p process.version`.strip)
  end

  it "mounts the config file of the shared OpenSSL node links, since node won't start without it" do
    skip 'the fake node is a shell script, which Windows cannot run' if Gem.win_platform?

    Dir.mktmpdir do |root|
      FileUtils.mkdir_p([File.join(root, 'node', 'bin'), File.join(root, 'openssl', 'lib'), File.join(root, 'etc')])
      config = File.join(root, 'etc', 'openssl.cnf')
      File.write(config, '')
      libcrypto = File.join(root, 'openssl', 'lib', 'libcrypto.dylib')
      File.binwrite(libcrypto, "\x00\xCFOPENSSLDIR: \"#{File.dirname(config)}\"\x00")
      unrelated = File.join(root, 'openssl', 'lib', 'libcrypto-unrelated.dylib')
      File.binwrite(unrelated, "\x00\xCF")
      unconfigured = File.join(root, 'openssl', 'lib', 'libcrypto-unconfigured.dylib')
      File.binwrite(unconfigured, "OPENSSLDIR: \"#{File.join(root, 'missing')}\"")
      node = File.join(root, 'node', 'bin', 'node')
      libraries = [libcrypto, unrelated, unconfigured, '/usr/lib/libcrypto.46.dylib']
      fake_node(node, "printf '%s' '#{JSON.generate([node, 'v24.0.0', libraries])}'")

      expect(described_class.new(node:).readable).to eq([File.realpath(File.join(root, 'node')), File.realpath(config)])
    end
  end

  it 'still finds a node whose process.report is missing' do
    skip 'node is not on the PATH' unless system('node', '-e', '0', out: File::NULL, err: File::NULL)
    skip 'the fake node is a shell script, which Windows cannot run' if Gem.win_platform?

    Dir.mktmpdir do |root|
      executable = File.realpath(`node -p process.execPath`.strip)
      preload = File.join(root, 'no-report.js')
      File.write(preload, 'delete process.report;')
      node = fake_node(File.join(root, 'node'), "exec '#{executable}' --require '#{preload}' \"$@\"")

      installation = described_class.new(node:)

      expect([installation.version, installation.readable])
        .to eq([`node -p process.version`.strip, [File.dirname(executable, 2)]])
    end
  end

  it 'has nothing to mount when node fails' do
    Dir.mktmpdir do |root|
      node = fake_node(File.join(root, 'node'), 'exit 1')

      expect([described_class.new(node:).version, described_class.new(node:).readable]).to eq([nil, []])
    end
  end

  it 'has nothing to mount without node' do
    node = described_class.new(node: 'ruby_llm-missing-node')

    expect([node.prefix, node.bin_dir, node.version, node.readable]).to eq([nil, nil, nil, []])
  end

  def fake_node(path, script)
    File.write(path, "#!/bin/sh\n#{script}\n")
    File.chmod(0o755, path)
    path
  end
end
