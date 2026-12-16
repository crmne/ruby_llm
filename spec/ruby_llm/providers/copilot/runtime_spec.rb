# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::Copilot::Runtime do
  let(:config) { RubyLLM.context { |c| c.copilot_token = 'private-test-token' }.config }
  let(:runtime) { described_class.new(config) }
  let(:input) { StringIO.new }
  let(:child) { instance_double(Process::Waiter, alive?: false, value: instance_double(Process::Status, success?: true)) }

  def respond(*events)
    output = StringIO.new(events.join("\n"))
    allow(Open3).to receive(:popen2).and_yield(input, output, child)
  end

  it 'passes the token only on stdin and cleans up the temporary home' do
    respond('{"delta":"Hi"}', '{"text":"Hi"}')
    chunks = []
    result = runtime.call({ transcript: 'Question' }) { |chunk| chunks << chunk }
    expect(result).to eq('text' => 'Hi')
    expect(chunks).to eq(['Hi'])
    expect(JSON.parse(input.string)).to include('token' => config.copilot_token)
    expect(Open3).to have_received(:popen2) do |env, *args, **options|
      expect(options).to include(unsetenv_others: true, chdir: env.fetch('HOME'))
      expect(Dir.exist?(env['HOME'])).to be(false)
      expect([env, args, options].inspect).not_to include(config.copilot_token)
    end
  end

  it 'redacts malformed output' do
    respond('private message')
    expect { runtime.call({}) }.to raise_error(RubyLLM::Error, 'Invalid Copilot event')
  end

  it 'rejects a second answer' do
    respond('{"text":"One"}', '{"text":"Two"}')
    expect { runtime.call({}) }.to raise_error(RubyLLM::Error, /event stream/)
  end

  it 'fails a step that ended without an answer' do
    respond
    expect { runtime.call({}) }.to raise_error(RubyLLM::Error, /failed to answer/)
  end

  it 'reports a missing runtime' do
    allow(Open3).to receive(:popen2).and_raise(Errno::ENOENT)
    expect { runtime.call({}) }.to raise_error(RubyLLM::ConfigurationError, /Node/)
  end
end
