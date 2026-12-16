# frozen_string_literal: true

require 'bundler/setup'
require 'bundler/gem_tasks'
require 'rake/clean'

Dir.glob(File.join(__dir__, 'tasks/**/*.rake')).each { |task_file| load task_file }
load File.join(__dir__, 'lib/tasks/ruby_llm.rake')

def run_test_queue_rspec
  workers = ENV.fetch('RSPEC_WORKERS', nil)
  env = {}
  env['TEST_QUEUE_WORKERS'] = workers if workers && !workers.empty? && ENV.fetch('TEST_QUEUE_WORKERS', '').empty?

  system(env, 'bundle', 'exec', 'bin/rspec-queue')
end

desc 'Run test suite with rspec-queue'
task :test do
  run_test_queue_rspec || abort('Tests failed')
end

desc 'Build the docs site, guides and API reference, into _site'
task :rdoc do
  Bundler.with_unbundled_env do
    sh({ 'BUNDLE_GEMFILE' => File.expand_path('docs/Gemfile', __dir__) }, 'bundle exec rdocpress build')
  end
end
CLOBBER.include '_site'

desc 'Run overcommit hooks and update models'
task :default do
  sh 'overcommit --run'
  Rake::Task['models'].invoke
end
