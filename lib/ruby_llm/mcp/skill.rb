# frozen_string_literal: true

require 'digest'

module RubyLLM
  class MCP
    # A skill an MCP server serves through the
    # {Skills extension}[https://modelcontextprotocol.io/extensions/skills/overview].
    # MCP#skills lists them and MCP#skill finds one by URI. Give them to a
    # chat like any other Skill:
    #
    #   handbook = Handbook.new
    #   chat.with_mcp(handbook).with_skills(handbook.skills)
    #
    # The name, description, and the rest of the front matter come from the
    # server's listing. The instructions and files are read from the server
    # only when the model loads them, and each is checked against the size
    # and SHA-256 digest the listing gave before it is used. A file that
    # does not match raises InvalidSkillError, or tells the model so; ask
    # MCP#skill for the skill again to get what the server serves now.
    #
    # The model sees which server a skill comes from. Its files are not
    # mounted for code execution, and once the model has read one, every
    # +run_code+ call in the conversation waits for approval.
    class Skill < RubyLLM::Skill
      EXTENSION = 'io.modelcontextprotocol/skills' # :nodoc:
      DYNAMIC = 'dynamic'
      private_constant :DYNAMIC

      # The URI of the skill's +SKILL.md+ on its server, such as
      # <tt>"skill://acme/billing/refunds/SKILL.md"</tt>.
      attr_reader :uri

      private_class_method :new

      class << self
        # Returns the skills +client+'s server lists, on behalf of +mcp+.
        def listed(mcp, client) # :nodoc:
          return [] unless offered?(client)

          client.list('skills/list', 'skills').map { |entry| from(mcp, entry) }
        end

        # Returns the skill +client+'s server serves at +uri+.
        def fetched(mcp, client, uri) # :nodoc:
          raise Error, "#{mcp.name} does not serve skills" unless offered?(client)

          entry = client.request('skills/get', { uri: }).fetch('skill')
          raise Error, "#{mcp.name} answered for #{uri} with #{entry['uri']}" unless entry['uri'] == uri

          from(mcp, entry)
        end

        private

        def offered?(client)
          !client.server.dig('capabilities', 'extensions', EXTENSION).nil?
        end

        def from(mcp, entry)
          allocate.tap { |skill| skill.send(:hold, mcp, entry) }
        end
      end

      # Returns +nil+: a skill an MCP server serves has no folder on disk.
      def path
        nil
      end

      # Returns the Markdown instructions that follow the front matter,
      # reading +SKILL.md+ from the server the first time. Raises
      # InvalidSkillError when it does not match the size, digest, or front
      # matter the server listed.
      def instructions
        @instructions ||= begin
          front_matter, body = parse(utf8(fetch(uri)))
          unless JSON.parse(JSON.generate(front_matter)) == @front_matter
            invalid("front matter differs from the one #{@mcp.name} listed")
          end
          body
        end
      end

      def origin # :nodoc:
        "#{uri} on the #{@mcp.name} MCP server"
      end

      def identity # :nodoc:
        [@mcp.object_id, uri]
      end

      def provenance # :nodoc:
        "the #{@mcp.name} MCP server"
      end

      def resolve_file(relative) # :nodoc:
        [root, *relative_parts(relative)].join('/')
      end

      def folder_entries(relative) # :nodoc:
        return if dynamic?

        prefix = "#{resolve_file(relative)}/"
        inside = @manifest.map { |file| file['uri'] }.select { |file| file.start_with?(prefix) }
        children = inside.map { |file| file.delete_prefix(prefix).sub(%r{/.*}, '/') }
        children.uniq.sort unless children.empty?
      end

      def file_size(relative) # :nodoc:
        manifest_entry(resolve_file(relative))&.fetch('size')
      end

      def read_file(relative) # :nodoc:
        target = resolve_file(relative)
        instructions
        raise Errno::ENOENT, target unless dynamic? || manifest_entry(target)

        fetch(target)
      end

      private

      def hold(mcp, entry)
        @mcp = mcp
        @uri = entry['uri'].to_s
        @front_matter = entry['frontmatter']
        @manifest = entry['resources']
        @files = {}
        check_entry
        assign(@front_matter)
      end

      def dynamic?
        @manifest == DYNAMIC
      end

      def root
        uri.delete_suffix("/#{FILE}")
      end

      def folder_name
        root.split('/').last.to_s
      end

      def manifest_entry(target)
        @manifest.find { |file| file['uri'] == target } unless dynamic?
      end

      def fetch(target)
        return download(target) if dynamic? && target != uri

        @files[target] ||= download(target)
      end

      def download(target)
        resource = @mcp.resource(target)
        invalid("answered for #{target} with #{resource.uri}") if dynamic? && resource.uri != target
        resource.to_blob.tap { |bytes| verify(target, bytes) }
      end

      def verify(target, bytes)
        file = manifest_entry(target)
        return if file.nil? || (bytes.bytesize == file['size'] && digest(bytes) == file['digest'])

        raise InvalidSkillError, "#{target} does not match the size and digest #{@mcp.name} listed for it. " \
                                 "Get the #{name} skill again with MCP#skill to use what the server serves now"
      end

      def digest(bytes)
        "sha256:#{Digest::SHA256.hexdigest(bytes)}"
      end

      def utf8(bytes)
        text = bytes.dup.force_encoding(Encoding::UTF_8)
        invalid('must be valid UTF-8') unless text.valid_encoding?
        text
      end

      def check_entry
        invalid("has a URI that does not end in /#{FILE}") unless uri.end_with?("/#{FILE}")
        invalid('has no front matter') unless @front_matter.is_a?(Hash)
        return if dynamic?
        return if @manifest.is_a?(Array) && @manifest.all? { |file| listed?(file) } && manifest_entry(uri)

        invalid("needs resources listing every file, #{FILE} included, or \"dynamic\"")
      end

      def listed?(file)
        file.is_a?(Hash) && file['uri'].is_a?(String) && file['size'].is_a?(Integer) && file['digest'].is_a?(String)
      end

      def invalid(reason)
        raise InvalidSkillError, "#{uri} from #{@mcp.name} #{reason}"
      end

      def inspect_attributes
        { name:, description:, uri:, server: @mcp.name }
      end
    end
  end
end
