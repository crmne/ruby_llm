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
    pid = Process.spawn(child_env(env), *command, chdir: directory || Dir.pwd, out: outputs[:out].last,
                                                  err: outputs[:err].last)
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

  def child_env(env)
    return env unless defined?(Bundler)

    unbundled = Bundler.unbundled_env
    overrides = (ENV.keys | unbundled.keys).each_with_object({}) do |key, hash|
      hash[key] = unbundled[key] if bundler_env_key?(key)
    end
    overrides.merge(env)
  end

  def bundler_env_key?(key)
    key.start_with?('BUNDLE_', 'BUNDLER_') || Bundler::EnvironmentPreserver::BUNDLER_KEYS.include?(key)
  end

  def read(reader)
    reader.each_line.map { |line| line.tap { yield line if block_given? } }.join
  end
end
