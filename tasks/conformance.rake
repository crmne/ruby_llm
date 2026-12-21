# frozen_string_literal: true

namespace :conformance do
  desc 'Run the official MCP client conformance suite against RubyLLM::MCP (SCENARIO=name for one)'
  task :mcp do
    directory = File.expand_path('../conformance/mcp', __dir__)
    command = ['npx', '--yes', '@modelcontextprotocol/conformance@0.2.0', 'client',
               '--command', "ruby #{File.join(directory, 'client.rb')}",
               '--expected-failures', File.join(directory, 'expected_failures.yml')]
    runs = [%w[--suite all], %w[--suite all --spec-version 2025-11-25], %w[--suite backcompat]]
    runs = [['--scenario', ENV['SCENARIO']]] if ENV['SCENARIO']
    runs.each { |run| sh(*command, *run) }
  end
end
