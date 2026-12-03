#!/usr/bin/env ruby
# frozen_string_literal: true

# Finishes the assembled site, as the after_assemble hook in docs/_config.yml:
# publishes the live model registry and the IndexNow key, lets AI agents read
# the Markdown twins of each page, and names the current guide as canonical
# for a 1.x guide at the same address.

require 'fileutils'

docs = ENV.fetch('VITEPRESS_DOCS')
site = ENV.fetch('VITEPRESS_SITE')
registry = ENV.fetch('MODEL_REGISTRY_FILE', File.expand_path('../lib/ruby_llm/models.json', docs))

FileUtils.cp(registry, File.join(site, 'models.json'))
Dir.glob(File.join(docs, '*.txt')).grep(%r{/[0-9a-f]{32}\.txt\z}).each { |key| FileUtils.cp(key, site) }

# The theme keeps search engines off the Markdown twins of each page, which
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

CANONICAL = %r{(<link\s+rel="canonical"\s+href="[^"]*?)/v1(/[^"]*")}i

Dir.glob(File.join(site, 'v1/**/*.html')).each do |path|
  relative = path.delete_prefix(File.join(site, 'v1/'))
  next if relative.start_with?('api/') || !File.exist?(File.join(site, relative))

  html = File.read(path)
  File.write(path, html.sub(CANONICAL, '\\1\\2')) if html.match?(CANONICAL)
end
