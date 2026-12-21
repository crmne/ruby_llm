# frozen_string_literal: true

require 'tmpdir'

namespace :conformance do
  desc "Check RubyLLM's UI streams with the front-end libraries' own parsers (requires Node)"
  task :ui_streams do
    directory = File.expand_path('../conformance/ui_streams', __dir__)
    Dir.mktmpdir('ruby-llm-ui-streams') do |samples|
      specs = Dir.glob('spec/ruby_llm/ui_stream_*_spec.rb') << 'spec/ruby_llm/active_record/chat_streaming_spec.rb'
      sh({ 'RUBYLLM_UI_STREAM_SAMPLES' => samples }, 'bundle', 'exec', 'rspec', *specs, '--format', 'progress')
      sh 'npm', 'install', '--no-save', '--no-audit', '--no-fund', '--prefix', directory
      sh 'node', File.join(directory, 'verify.mjs'), samples
    end
  end
end
