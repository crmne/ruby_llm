# frozen_string_literal: true

module RubyLLM
  class CodeExecution
    # What a program loads before it starts, so it can call the chat's
    # tools as methods of +tools+. A call returns the tool's result or
    # raises ToolError. Told to stop, the program exits at once: it runs
    # again from the top later, so random numbers are seeded to repeat.
    module Client # :nodoc:
      SOCKET = 'RUBYLLM_TOOLS_SOCKET'
      SEED = 'RUBYLLM_TOOLS_SEED'

      RUBY = <<~RUBY
        require 'json'
        require 'socket'

        srand(ENV.fetch('RUBYLLM_TOOLS_SEED').to_i)

        class ToolError < StandardError; end

        module RubyLLMTools
          class Result < Hash
            def [](key) = super(key.is_a?(Symbol) ? key.to_s : key)
            def fetch(key, ...) = super(key.is_a?(Symbol) ? key.to_s : key, ...)
            def key?(key) = super(key.is_a?(Symbol) ? key.to_s : key)
            def dig(key, *rest) = rest.empty? || self[key].nil? ? self[key] : self[key].dig(*rest)
          end

          def self.call(name, arguments)
            reply = UNIXSocket.open(ENV.fetch('RUBYLLM_TOOLS_SOCKET')) do |socket|
              socket.puts(JSON.generate('name' => name, 'arguments' => arguments))
              JSON.parse(socket.gets || '{"error":"The tool gave no result"}', object_class: Result)
            end
            Process.exit!(75) if reply['stop']
            raise ToolError, reply['error'] if reply['error']

            reply['value']
          end

          class Caller < BasicObject
            def method_missing(name, arguments = {}, **keywords)
              ::RubyLLMTools.call(name.to_s, arguments.merge(keywords))
            end

            def respond_to_missing?(*) = true
          end
        end

        module Kernel
          private

          def tools = (@@ruby_llm_tools ||= RubyLLMTools::Caller.new)
        end
      RUBY

      PYTHON = <<~'PYTHON'
        import builtins, json, os, random, runpy, socket, sys

        random.seed(int(os.environ["RUBYLLM_TOOLS_SEED"]))

        class ToolError(Exception):
            pass

        def _call(name, arguments):
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                connection.connect(os.environ["RUBYLLM_TOOLS_SOCKET"])
                connection.sendall((json.dumps({"name": name, "arguments": arguments}) + "\n").encode())
                line = connection.makefile(encoding="utf-8").readline()
            reply = json.loads(line or '{"error": "The tool gave no result"}')
            if reply.get("stop"):
                os._exit(75)
            if reply.get("error") is not None:
                raise ToolError(reply["error"])
            return reply.get("value")

        class _Tools:
            def __getattr__(self, name):
                if name.startswith("__"):
                    raise AttributeError(name)
                return lambda arguments=None, **keywords: _call(name, {**(arguments or {}), **keywords})

        builtins.tools = _Tools()
        builtins.ToolError = ToolError
        sys.argv = sys.argv[1:]
        sys.path[0] = os.path.dirname(sys.argv[0])
        runpy.run_path(sys.argv[0], run_name="__main__")
      PYTHON

      JAVASCRIPT = <<~'JAVASCRIPT'
        const net = require("net");

        let state = Number(process.env.RUBYLLM_TOOLS_SEED) >>> 0;
        Math.random = () => {
          state = (state + 0x6d2b79f5) >>> 0;
          let value = Math.imul(state ^ (state >>> 15), state | 1);
          value ^= value + Math.imul(value ^ (value >>> 7), value | 61);
          return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
        };

        class ToolError extends Error {}

        const call = (name, args) => new Promise((resolve, reject) => {
          const socket = net.connect(process.env.RUBYLLM_TOOLS_SOCKET);
          let text = "";
          socket.setEncoding("utf8");
          socket.on("connect", () => socket.write(JSON.stringify({ name, arguments: args }) + "\n"));
          socket.on("data", (data) => { text += data; });
          socket.on("error", reject);
          socket.on("end", () => {
            const reply = JSON.parse(text || '{"error":"The tool gave no result"}');
            if (reply.stop) process.reallyExit(75);
            if (reply.error != null) reject(new ToolError(reply.error));
            else resolve(reply.value);
          });
        });

        globalThis.ToolError = ToolError;
        globalThis.tools = new Proxy({}, {
          get: (_, name) => (typeof name === "string" && name !== "then" ? (args = {}) => call(name, args) : undefined),
        });
      JAVASCRIPT

      FILES = {
        ruby: ['client.rb', RUBY, %w[-r]],
        python: ['client.py', PYTHON, []],
        javascript: ['client.js', JAVASCRIPT, %w[--require]]
      }.freeze

      EXAMPLES = {
        ruby: 'tools.name(key: value) in Ruby',
        python: 'tools.name(key=value) in Python',
        javascript: 'await tools.name({ key: value }) in JavaScript, inside an async function'
      }.freeze

      module_function

      def languages = FILES.keys

      # Writes the client for +language+ into +directory+ and returns the
      # command that runs +script+ with it.
      def command(language, script, directory)
        filename, source, flags = FILES.fetch(language.name)
        path = File.join(directory, filename)
        File.write(path, source)
        [language.program, *flags, path, script]
      end

      def env(socket, seed)
        { SOCKET => socket, SEED => seed.to_s, 'PYTHONHASHSEED' => '0' }
      end
    end
  end
end
