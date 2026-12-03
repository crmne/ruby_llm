# frozen_string_literal: true

source 'https://rubygems.org'

gemspec

group :development do # rubocop:disable Metrics/BlockLength
  gem 'appraisal'
  # herb, an archspec dependency, ships a file name Windows cannot create.
  gem 'archspec', platform: :mri
  gem 'async', '>= 2.0', platforms: %i[mri windows]
  gem 'avro'
  gem 'bundler', '>= 2.0'
  gem 'colorize'
  gem 'dotenv'
  # Reference parser for the server-sent events differential spec
  gem 'event_stream_parser'
  gem 'faraday-net_http_persistent'
  gem 'ferrum'
  gem 'flay'
  gem 'image_processing', '~> 2.0'
  gem 'importmap-rails', require: false
  gem 'irb'
  # Older Rails versions need JSON 2; the Rails 8.1 appraisal also tests JSON 3.
  gem 'json', '< 3'
  gem 'json_schemer'
  gem 'minitest', '>= 5', '< 7'
  gem 'mxc', '>= 0.4.1', platform: :mri
  # Mutation testing runs on MRI 3.4 and later; see CONTRIBUTING.md.
  gem 'mutineer', '~> 1.6', require: false if RUBY_ENGINE == 'ruby' && RUBY_VERSION >= '3.4'
  gem 'net-http-persistent'
  gem 'nokogiri'
  gem 'opentelemetry-sdk', '~> 1.0'
  gem 'overcommit', '>= 0.66'
  gem 'propshaft', require: false
  gem 'pry', '>= 0.14'
  gem 'rails'
  gem 'rake', '>= 13.0'
  gem 'rdoc', '< 9', platform: 'jruby'
  gem 'reline'
  gem 'rspec', '~> 3.12'
  gem 'rubocop', '>= 1.0'
  gem 'rubocop-performance'
  gem 'rubocop-rake', '>= 0.6'
  gem 'rubocop-rspec'
  gem 'simplecov', '>= 0.21', '< 1.3.3'
  gem 'simplecov-cobertura'
  gem 'test-queue'
  gem 'tzinfo-data', platforms: :windows
  gem 'undercover', '~> 0.9', require: false, platform: :mri

  # database drivers for MRI and JRuby
  gem 'activerecord-jdbcsqlite3-adapter', platform: 'jruby'
  gem 'jdbc-sqlite3', platform: 'jruby'
  gem 'sqlite3', platforms: %i[mri windows]

  gem 'vcr'
  gem 'webmock', '~> 4.0'
  gem 'websocket-driver'

  # Optional dependency for Vertex AI
  gem 'googleauth'
  gem 'google-cloud-storage'

  # Optional dependency for Bedrock
  gem 'aws-eventstream'
  gem 'aws-sdk-s3'
end

group :development, :test do
  gem 'turbo-rails'
end
