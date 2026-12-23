# frozen_string_literal: true

# Runs each command for real, with no sandbox around it, so specs can check
# what programs do on machines that cannot start one.
class UnsandboxedRunner
  attr_reader :timeout

  def initialize(timeout: nil)
    @timeout = timeout
  end

  def supported? = true

  def run(*command, timeout:, directory: nil, env: {}, **, &)
    outputs = { out: IO.pipe, err: IO.pipe }
    pid = Process.spawn(env, *command, chdir: directory || Dir.pwd, out: outputs[:out].last, err: outputs[:err].last)
    outputs.each_value { |_, writer| writer.close }
    readers = outputs.transform_values { |reader, _| Thread.new { read(reader, &) } }
    waiter = Process.detach(pid)
    timed_out = waiter.join(timeout).nil?
    Process.kill(:KILL, pid) if timed_out
    FakeSandbox.result(stdout: readers[:out].value, stderr: readers[:err].value,
                       exit_code: waiter.value.exitstatus, timed_out:)
  ensure
    Process.kill(:KILL, pid) if waiter&.alive?
    outputs.values.flatten.each(&:close)
  end

  private

  def read(reader)
    reader.each_line.map { |line| line.tap { yield line if block_given? } }.join
  end
end
