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
    expect(input).to be_closed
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

  it 'terminates just the timed-out SDK process' do
    respond
    allow(child).to receive_messages(alive?: true, pid: 123)
    allow(Timeout).to receive(:timeout).with(config.request_timeout).and_raise(Timeout::Error)
    allow(Process).to receive(:kill)
    expect { runtime.call({}) }.to raise_error(RubyLLM::ConnectionError, /timed out/) do |error|
      expect(error).to be_timeout
    end
    expect(Process).to have_received(:kill).with('KILL', 123)
  end

  it 'keeps the original error if the process exits as it is being stopped' do
    respond('invalid')
    allow(child).to receive_messages(alive?: true, pid: 123)
    allow(Process).to receive(:kill).and_raise(Errno::ESRCH)
    expect { runtime.call({}) }.to raise_error(RubyLLM::Error, /Invalid Copilot event/)
  end

  it 'accepts a complete response exactly at the byte limit' do
    answer = '{"text":"OK"}'
    stub_const('RubyLLM::Providers::Copilot::Runtime::MAX_BYTES', answer.bytesize)
    respond(answer)
    expect(runtime.call({})).to eq('text' => 'OK')
  end

  it 'rejects overlong events' do
    stub_const('RubyLLM::Providers::Copilot::Runtime::MAX_BYTES', 10)
    respond('{"text":"a long answer"}')
    expect { runtime.call({}) }.to raise_error(RubyLLM::Error, /event stream/)
  end

  it 'distinguishes an unavailable SDK from a rejected token' do
    respond('{"setup_error":true}')
    expect { runtime.call({}) }.to raise_error(RubyLLM::ConfigurationError, %r{@microsoft/copilot-sdk})
  end

  it 'reports a missing runtime' do
    allow(Open3).to receive(:popen2).and_raise(Errno::ENOENT)
    expect { runtime.call({}) }.to raise_error(RubyLLM::ConfigurationError, /Node/)
  end
end
