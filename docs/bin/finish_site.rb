#!/usr/bin/env ruby
# frozen_string_literal: true

# Finishes the assembled site, as the after_assemble hook in .rdocpress.yml:
# publishes the live model registry, adds the frozen 1.x docs, and lets AI
# agents read the Markdown twins of each page.

require 'fileutils'
require_relative 'guide_index'

root = ENV.fetch('RDOCPRESS_DOCS')
site = ENV.fetch('RDOCPRESS_SITE')
registry = ENV.fetch('MODEL_REGISTRY_FILE', File.join(root, 'lib/ruby_llm/models.json'))

FileUtils.cp(registry, File.join(site, 'models.json'))

# The 1.x docs no longer change, so they are built once and kept as an
# archive on the 1.16.0 release: /v1/, and the pages at the root that send
# addresses gone since 1.x there. A page the current docs have at the same
# address keeps it.
archive = ENV.fetch('RUBYLLM_V1_DOCS', nil)
if archive
  system('tar', '-xzf', archive, '--skip-old-files', '-C', site, exception: true)
  url = "#{ENV.fetch('RDOCPRESS_VERSION_URL').chomp('/')}/v1"
  GuideIndex.write(File.join(site, 'v1'), url, 'RubyLLM 1.x')
  File.open(File.join(site, 'robots.txt'), 'a') { |robots| robots.puts "Sitemap: #{url}/sitemap.xml" }
end

# rdocpress keeps search engines off the Markdown twins of each page, which
# would index as duplicates. AI agents and their fetchers are the readers the
# twins exist for, so they get a group of their own. Main's docs describe
# unreleased code and a Markdown twin cannot carry noindex, so that group
# stays out of /next/.
AI_AGENTS = %w[
  GPTBot OAI-SearchBot ChatGPT-User ClaudeBot Claude-User Claude-SearchBot anthropic-ai
  PerplexityBot Perplexity-User Google-Extended Applebot-Extended Amazonbot
  meta-externalagent meta-externalfetcher MistralAI-User DuckAssistBot cohere-ai CCBot
].freeze

File.open(File.join(site, 'robots.txt'), 'a') do |robots|
  robots.puts
  AI_AGENTS.each { |agent| robots.puts "User-agent: #{agent}" }
  robots.puts 'Allow: /'
  robots.puts 'Disallow: /next/'
end
