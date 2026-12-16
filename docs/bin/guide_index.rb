# frozen_string_literal: true

# RDocPress omits noindex pages from llms.txt. The next and archived
# guides still have Markdown copies for readers targeting those versions.
module GuideIndex
  def self.write(directory, url, title)
    File.open(File.join(directory, 'llms.txt'), 'w') do |index|
      index.puts "# #{title}", ''
      index.puts "- [API reference](#{url}/api/index.md)" if File.file?(File.join(directory, 'api/index.md'))
      Dir.glob('**/*.md', base: directory).each do |path|
        next if path.start_with?('api/')

        heading = File.open(File.join(directory, path), &:gets)
        next unless heading&.start_with?('# ')

        index.puts "- [#{heading.delete_prefix('# ').strip}](#{url}/#{path})"
      end
    end
  end
end
