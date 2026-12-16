# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'tmpdir'
require 'yaml'

RSpec.describe 'the docs site build', type: :task do
  let(:root) { File.expand_path('../..', __dir__) }
  let(:settings) { YAML.load_file(File.join(root, '.rdocpress.yml')) }
  let(:site) { Dir.mktmpdir('rubyllm-docs-spec') }

  after do
    FileUtils.remove_entry(site)
  end

  def write_page(relative, content = 'page')
    path = File.join(site, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def run_hook(command, env = {})
    env = { 'RDOCPRESS_DOCS' => root, 'RDOCPRESS_SITE' => site, 'RDOCPRESS_VERSION_URL' => 'https://rubyllm.com/',
            'RDOCPRESS_VERSION_SOURCE' => root, 'RDOCPRESS_VERSION_OUTPUT' => site }.merge(env)
    output, status = Open3.capture2e(env, 'sh', '-c', command, chdir: root)
    expect(status.success?).to be(true), output
  end

  describe 'versions' do
    it 'publishes main at /next/ and lists the frozen 1.x docs and the changelog' do
      versions = settings.fetch('versions')

      expect(versions['next']).to be(true)
      changelog = { 'title' => 'Changelog', 'url' => 'https://github.com/crmne/ruby_llm/releases', 'external' => true }

      expect(versions['items']).to eq([{ 'title' => '1.16.0', 'url' => '/v1/' }, changelog])
    end

    it 'publishes each version\'s provider audit beside its pages' do
      run_hook(settings.dig('build', 'after_build'))

      expect(JSON.parse(File.read(File.join(site, 'provider-coverage.json'))))
        .to eq(JSON.parse(File.read(File.join(root, 'docs/_data/provider_coverage.json'))))
      expect(File).to exist(File.join(site, 'provider-coverage-2-0.json'))
    end
  end

  describe 'Markdown exports' do
    def export
      run_hook(settings.dig('build', 'after_build'), 'RDOCPRESS_VERSION_KIND' => 'next',
                                                     'RDOCPRESS_VERSION_URL' => 'https://rubyllm.com/next/')
    end

    it 'publishes links to permalinks and classes in every copy, leaving code alone' do
      text = <<~MARKDOWN
        [Streaming](../core-features/streaming.md#chunks)
        [AI SDK](ai-sdk.md)
        [Chat](rdoc-ref:RubyLLM::Chat)
        ```ruby
        "[Chat](chat.md)"
        ```
      MARKDOWN
      copies = [write_page('chat.md', text), write_page('llms-core.txt', text),
                write_page('chat/index.html', %(<textarea class="vp-raw-markdown">#{text}</textarea>))]

      export

      copies.each do |file|
        expect(File.read(file)).to include('[Streaming](https://rubyllm.com/next/streaming.md#chunks)',
                                           '[AI SDK](https://rubyllm.com/next/compare/ai-sdk.md)',
                                           '[Chat](https://rubyllm.com/next/api/RubyLLM/Chat.md)',
                                           '"[Chat](chat.md)"')
      end
    end

    it 'publishes source links in raw HTML beside the guide they reference' do
      html = '<a href="../docs/reference/models.md#refreshing-the-registry">Models</a>'
      page = write_page('available-models/index.html', html)

      export

      expect(File.read(page)).to eq('<a href="../models/#refreshing-the-registry">Models</a>')
    end

    it 'indexes the current guides and API without advertising a missing sitemap' do
      write_page('chat.md', '# Chat')
      write_page('api/RubyLLM/Chat.md', '# class RubyLLM::Chat')
      page = write_page('chat/index.html', %(<link rel="sitemap" href="/next/sitemap.xml">\n<h1>Chat</h1>))

      export

      expect(File.read(page)).to eq('<h1>Chat</h1>')
      expect(File.read(File.join(site, 'llms.txt'))).to include('[Chat](https://rubyllm.com/next/chat.md)',
                                                                '[API reference](https://rubyllm.com/next/api/index.md)')
      expect(File.read(File.join(site, 'api/index.md')))
        .to include('[RubyLLM::Chat](https://rubyllm.com/next/api/RubyLLM/Chat.md)')
    end
  end

  describe 'deploying' do
    around { |example| GitEnvironment.without { example.run } }

    let(:repo) { Dir.mktmpdir('rubyllm-docs-repo') }
    let(:script) do
      workflow = YAML.load_file(File.join(root, '.github/workflows/docs.yml'))
      workflow.dig('jobs', 'build', 'steps').find { |step| step['id'] == 'release' }.fetch('run')
    end

    after do
      FileUtils.remove_entry(repo)
    end

    def git(*args) = system('git', '-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@t', *args, exception: true)

    def release(tag, files)
      files.each { |file| File.write(File.join(repo, file), '') }
      git('add', '.')
      git('commit', '-q', '-m', tag)
      git('tag', tag)
    end

    def rdocpress_output
      outputs = File.join(repo, 'outputs')
      _, status = Open3.capture2e({ 'GITHUB_OUTPUT' => outputs }, 'bash', '-e', '-c', script, chdir: repo)
      expect(status).to be_success
      File.read(outputs)
    end

    before do
      git('init', '-q')
      release('1.16.0', ['README.md'])
    end

    it 'leaves the live site alone while the latest release predates rdocpress' do
      release('2.2.3', ['Gemfile'])

      expect(rdocpress_output).to eq("rdocpress=false\n")
    end

    it 'deploys once the latest release has the rdocpress settings' do
      release('v2.2.3', ['Gemfile'])
      release('2.3.0', ['.rdocpress.yml'])

      expect(rdocpress_output).to eq("rdocpress=true\n")
    end
  end

  describe 'finishing the assembled site' do
    let(:registry) { File.join(site, 'registry.json') }

    before do
      write_page('robots.txt', "User-agent: *\nAllow: /\nDisallow: /*.md$\n\nSitemap: https://rubyllm.com/sitemap.xml\n")
      write_page('registry.json', '[]')
    end

    def finish_site(env = {})
      run_hook(settings.dig('build', 'after_assemble'), { 'MODEL_REGISTRY_FILE' => registry }.merge(env))
    end

    def robots_groups = File.read(File.join(site, 'robots.txt')).split(/\n{2,}/)

    it 'lets AI agents fetch the Markdown twins that search engines skip' do
      finish_site
      ai_group = robots_groups.find { |group| group.include?('User-agent: ClaudeBot') }

      expect(robots_groups.first).to include('User-agent: *', 'Disallow: /*.md$')
      expect(ai_group).to include('User-agent: GPTBot', 'User-agent: PerplexityBot', 'Allow: /')
      expect(ai_group).not_to include('Disallow: /*.md$')
    end

    it 'keeps AI agents off the unreleased docs, whose Markdown twins cannot carry noindex' do
      finish_site
      ai_group = robots_groups.find { |group| group.include?('ClaudeBot') }

      expect(ai_group.lines.map(&:chomp)).to include('Disallow: /next/')
    end

    it 'publishes the model registry' do
      finish_site

      expect(File.read(File.join(site, 'models.json'))).to eq('[]')
    end

    context 'with the frozen 1.x docs' do
      let(:archive) { File.join(Dir.mktmpdir('rubyllm-v1'), 'rubyllm-docs-v1.tar.gz') }

      before do
        frozen = File.join(File.dirname(archive), 'frozen')
        { 'v1/index.html' => '1.x home', 'v1/sitemap.xml' => '<urlset/>', 'installation.html' => 'to /v1/',
          'v1/chat.md' => '# Chat', 'chat/index.html' => '1.x chat redirect' }.each do |path, content|
          FileUtils.mkdir_p(File.dirname(File.join(frozen, path)))
          File.write(File.join(frozen, path), content)
        end
        system('tar', '-czf', archive, '-C', frozen, '.', exception: true)
        write_page('chat/index.html', 'current chat')
      end

      after do
        FileUtils.remove_entry(File.dirname(archive))
      end

      it 'adds them at /v1/, with the redirects for pages gone since 1.x' do
        finish_site('RUBYLLM_V1_DOCS' => archive)

        expect(File.read(File.join(site, 'v1/index.html'))).to eq('1.x home')
        expect(File.read(File.join(site, 'v1/llms.txt'))).to include('[Chat](https://rubyllm.com/v1/chat.md)')
        expect(File.read(File.join(site, 'installation.html'))).to eq('to /v1/')
      end

      it 'keeps the current page where both have one' do
        finish_site('RUBYLLM_V1_DOCS' => archive)

        expect(File.read(File.join(site, 'chat/index.html'))).to eq('current chat')
      end

      it 'lists their sitemap for search engines' do
        finish_site('RUBYLLM_V1_DOCS' => archive)

        sitemaps = File.readlines(File.join(site, 'robots.txt'), chomp: true).grep(/\ASitemap:/)

        expect(sitemaps).to eq(['Sitemap: https://rubyllm.com/sitemap.xml', 'Sitemap: https://rubyllm.com/v1/sitemap.xml'])
      end
    end
  end
end
