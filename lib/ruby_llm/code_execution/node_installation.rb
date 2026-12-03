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
    # OpenSSL's configuration file, so the file is mounted too. A node
    # without a working process.report mounts only its installation.
    class NodeInstallation # :nodoc:
      DETAILS = <<~JS
        (function () {
          var libraries = [];
          try {
            libraries = process.report.getReport().sharedObjects.filter(function (path) {
              return /libcrypto/.test(path);
            });
          } catch (error) {}
          return JSON.stringify([process.execPath, process.version, libraries]);
        })()
      JS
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
        @openssl_config ||= details.to_a.fetch(2, []).filter_map { |library| openssl_config_of(library) }.uniq
      end

      def openssl_config_of(library)
        directory = File.binread(library)[OPENSSL_DIR, 1]&.force_encoding(Encoding::UTF_8)
        config = directory && File.join(directory, 'openssl.cnf')
        File.realpath(config) if config && File.file?(config)
      rescue SystemCallError
        nil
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
