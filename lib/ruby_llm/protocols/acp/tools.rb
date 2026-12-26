# frozen_string_literal: true

require 'securerandom'

module RubyLLM
  module Protocols
    class ACP
      # Serve the current step's tools on the existing ACP connection.
      # Only Chat can execute a call, after its usual permission checks.
      class Tools # :nodoc: all
        VERSIONS = ['2026-07-28'].freeze
        VERSION_KEY = 'io.modelcontextprotocol/protocolVersion'
        CACHEABLE_RESULT = { resultType: 'complete', ttlMs: 0, cacheScope: 'private' }.freeze

        def initialize(tools)
          @tools = tools
          @server_id = SecureRandom.uuid unless tools.empty?
        end

        def servers(hello)
          return [] unless @server_id
          unless hello.dig('agentCapabilities', 'mcpCapabilities', 'acp') == true
            raise ConfigurationError, 'This agent does not support Ruby tools over ACP'
          end

          [{ type: 'acp', name: 'rubyllm', serverId: @server_id }]
        end

        def reply(params, session:, prompting:)
          return { error: { code: -32_602, message: 'Invalid MCP request' } } unless valid?(params, session)

          error = version_error(params['params'])
          return { result: { error: error } } if error

          case params['method']
          when 'server/discover'
            { result: { result: { supportedVersions: VERSIONS, capabilities: { tools: {} },
                                  serverInfo: { name: 'rubyllm', version: '1' }, **CACHEABLE_RESULT } } }
          when 'tools/list' then { result: { result: { tools: @tools, **CACHEABLE_RESULT } } }
          when 'ping' then { result: { result: { resultType: 'complete' } } }
          when 'tools/call'
            raise Error, 'Unexpected ACP tool request' unless prompting

            call = tool_call(params['params'])
            return { result: { error: { code: -32_602, message: 'Unknown tool or invalid arguments' } } } unless call

            throw :tool_call, call
          else
            { result: { error: { code: -32_601, message: 'Unsupported MCP method' } } }
          end
        end

        # Claude asks permission before forwarding tools/call. Hand that
        # exact request back to Chat without granting the agent permission.
        def capture(params)
          call = params['toolCall']
          return unless call.is_a?(Hash)

          return unless forwarded?(call)

          tool = @tools.find { |entry| "mcp__rubyllm__#{entry[:name]}" == call['name'] }
          found = tool && tool_call('name' => tool[:name], 'arguments' => call['rawInput'])
          throw :tool_call, found if found
        end

        private

        def forwarded?(call)
          meta = call['_meta']
          meta = meta['claudeCode'] if meta.is_a?(Hash)
          meta.is_a?(Hash) && meta['mcpServer'] == { 'name' => 'rubyllm', 'source' => 'dynamic' } &&
            meta['toolName'] == call['name']
        end

        def version_error(params)
          meta = params['_meta'] if params.is_a?(Hash)
          version = meta[VERSION_KEY] if meta.is_a?(Hash)
          return { code: -32_602, message: 'Missing MCP protocol version' } unless version.is_a?(String)
          return if VERSIONS.include?(version)

          data = { supported: VERSIONS, requested: version }
          { code: -32_022, message: 'Unsupported MCP protocol version', data: data }
        end

        def valid?(params, session)
          @server_id && params.is_a?(Hash) && params['serverId'] == @server_id &&
            params['requestId'].is_a?(String) && (params['sessionId'].nil? || params['sessionId'] == session)
        end

        def tool_call(params)
          name = params['name']
          args = params.fetch('arguments', {})
          return unless @tools.any? { |tool| tool[:name] == name } && args.is_a?(Hash)

          ToolCall.new(id: "call_#{SecureRandom.hex(12)}", name: name, arguments: args)
        end
      end
    end
  end
end
