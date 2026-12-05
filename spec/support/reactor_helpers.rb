# frozen_string_literal: true

module ReactorHelpers
  # Fiber tool calls run on async, which the Gemfile installs on MRI only.
  def needs_async(mode = :fibers)
    skip 'async runs on MRI' unless mode != :fibers || RUBY_ENGINE == 'ruby'
  end

  # Skips unless the loaded async gem defers a stop reliably, as listening
  # in fibers needs.
  def needs_deferrable_async
    return if Gem.loaded_specs.fetch('async').version >= RubyLLM::Support::Cancellation::DEFERRABLE_ASYNC

    skip 'async defers a stop reliably from 2.15.3'
  end

  # Runs the block in an Async reactor. Real I/O under the reactor makes Ruby
  # warn once per process that IO::Buffer is experimental, so the warning is
  # silenced while it runs.
  def in_reactor(&)
    skip 'async runs on MRI' unless RUBY_ENGINE == 'ruby'
    require 'async'
    experimental = Warning[:experimental]
    Warning[:experimental] = false
    Sync(&)
  ensure
    Warning[:experimental] = experimental unless experimental.nil?
  end
end

RSpec.configure do |config|
  config.include ReactorHelpers
end
