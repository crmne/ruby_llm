# frozen_string_literal: true

require 'json'
require 'open3'

module RubyLLM
  class CodeExecution
    # The Node.js the application's PATH finds, as code execution mounts
    # it: the installation read-only, wherever a version manager put it.
    # Asks +node+ itself for its executable, since a version manager's
    # shim is a different program. A node that links a shared OpenSSL,
    # such as Homebrew's, refuses to start when it cannot read that
    # OpenSSL's configuration file, so the file is mounted too.
    class NodeInstallation # :nodoc:
      DETAILS = 'JSON.stringify([process.execPath, process.version, ' \
                'process.report.getReport().sharedObjects.filter((path) => /libcrypto/.test(path))])'
      OPENSSL_DIR = /OPENSSLDIR: "([^"]+)"/n
      private_constant :DETAILS, :OPENSSL_DIR

      def self.current
        @current ||= new
      end

      def initialize(node: 'node')
        @node = node
      end

      def prefix
        executable && File.dirname(executable, 2)
      end

      def bin_dir
        executable && File.dirname(executable)
      end

      def version
        details&.dig(1)
      end

      def readable
        [prefix, *openssl_config].compact
      end

      private

      def executable
        details&.first
      end

      def openssl_config
        @openssl_config ||= details.to_a.fetch(2, []).filter_map { |library| openssl_dir(library) }
                                   .map { |directory| File.join(directory, 'openssl.cnf') }
                                   .select { |config| File.file?(config) }.map { |config| File.realpath(config) }.uniq
      end

      def openssl_dir(library)
        File.file?(library) && File.binread(library)[OPENSSL_DIR, 1]&.force_encoding(Encoding::UTF_8)
      end

      def details
        return @details if defined?(@details)

        @details = begin
          output, status = Open3.capture2(@node, '-p', DETAILS, err: File::NULL)
          path, version, libraries = JSON.parse(output) if status.success?
          path && [File.realpath(path), version, libraries]
        rescue SystemCallError, JSON::ParserError
          nil
        end
      end
    end
  end
end
