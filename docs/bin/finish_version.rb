# frozen_string_literal: true

require 'fileutils'
require 'yaml'
require_relative 'guide_index'

# RDocPress 0.1.1 publishes guides at their permalinks but keeps source
# links in Markdown, including the copy embedded in each HTML page.
class MarkdownExports
  def initialize(source, output, url)
    @output = output
    @url = url.delete_suffix('/')
    pages = YAML.safe_load_file(File.join(source, '.rdocpress.yml')).fetch('pages')
    @guides = pages.to_h do |file, settings|
      name = File.basename(file, '.md')
      path = settings.fetch('permalink', name).delete_prefix('/').delete_suffix('/')
      [name, "#{path}.md"]
    end
  end

  def publish
    write_api_index
    GuideIndex.write(@output, @url, 'RubyLLM from main (unreleased)') if ENV['RDOCPRESS_VERSION_KIND'] == 'next'
    Dir.glob('{**/*.md,llms-*.txt}', base: @output).each do |path|
      update(path) { |text| relink(text) }
    end
    sitemap = File.exist?(File.join(@output, 'sitemap.xml'))
    Dir.glob('**/*.html', base: @output).each do |path|
      update(path) do |html|
        html = html.sub(%r{^ *<link rel="sitemap" [^>]+>\n}, '') unless sitemap
        html = html.gsub(%r{href="((?:\.\./)*)docs/[\w-]+/([\w-]+)\.md(?=[#"])}) do |href|
          prefix, name = Regexp.last_match.captures
          @guides.key?(name) ? %(href="#{prefix}#{@guides.fetch(name).delete_suffix('.md')}/) : href
        end
        html.gsub(%r{<textarea class="vp-raw-markdown".*?</textarea>}m) { |copy| relink(copy) }
      end
    end
  end

  private

  def relink(text)
    text.gsub(%r{^```.*?^```|\]\(rdoc-ref:([\w:]+)\)|\]\((?:[\w.-]+/)*([\w-]+)\.md(?=[#)])}m) do |match|
      name, guide = Regexp.last_match.captures
      if name
        "](#{@url}/api/#{name.gsub('::', '/')}.md)"
      elsif (target = @guides[guide])
        "](#{@url}/#{target}"
      else
        match
      end
    end
  end

  def update(path)
    file = File.join(@output, path)
    original = File.read(file)
    result = yield original
    File.write(file, result) unless original == result
  end

  def write_api_index
    files = Dir.glob('api/RubyLLM{,/**/*}.md', base: @output)
    return if files.empty?

    File.open(File.join(@output, 'api/index.md'), 'w') do |index|
      index.puts '# RubyLLM API reference', ''
      files.each do |path|
        name = path.delete_prefix('api/').delete_suffix('.md').gsub('/', '::')
        index.puts "- [#{name}](#{@url}/#{path})"
      end
    end
  end
end

source = ENV.fetch('RDOCPRESS_VERSION_SOURCE')
output = ENV.fetch('RDOCPRESS_VERSION_OUTPUT')
%w[provider_coverage provider_coverage_2_0].each do |audit|
  FileUtils.cp(File.join(source, "docs/_data/#{audit}.json"), File.join(output, "#{audit.tr('_', '-')}.json"))
end
MarkdownExports.new(source, output, ENV.fetch('RDOCPRESS_VERSION_URL')).publish
