# frozen_string_literal: true

require 'securerandom'

module RubyLLM
  module Protocols
    class ACP
      # Serve the current step's tools on the existing ACP connection.
      # Only Chat can execute a call, after its usual permission checks.
      class Tools # :nodoc: all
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

          case params['method']
          when 'server/discover'
            { result: { result: { supportedVersions: ['2026-07-28'], capabilities: { tools: {} },
                                  serverInfo: { name: 'rubyllm', version: '1' } } } }
          when 'tools/list' then { result: { result: { tools: @tools } } }
          when 'ping' then { result: { result: {} } }
          when 'tools/call'
            raise Error, 'Unexpected ACP tool request' unless prompting

            throw :tool_call, tool_call(params['params'])
          else
            { result: { error: { code: -32_601, message: 'Unsupported MCP method' } } }
          end
        end

        # Claude asks permission before forwarding tools/call. Hand that
        # exact request back to Chat without granting the agent permission.
        def capture(params)
          call = params['toolCall']
          return unless call.is_a?(Hash)

          meta = call.dig('_meta', 'claudeCode')
          return unless meta && meta['mcpServer'] == { 'name' => 'rubyllm', 'source' => 'dynamic' }
          return unless meta['toolName'] == call['name']

          tool = @tools.find { |entry| "mcp__rubyllm__#{entry[:name]}" == call['name'] }
          throw :tool_call, tool_call('name' => tool[:name], 'arguments' => call['rawInput']) if tool
        end

        private

        def valid?(params, session)
          @server_id && params.is_a?(Hash) && params['serverId'] == @server_id &&
            params['requestId'].is_a?(String) && (!params.key?('sessionId') || params['sessionId'] == session)
        end

        def tool_call(params)
          raise Error, 'Invalid ACP tool request' unless params.is_a?(Hash)

          name = params['name']
          args = params.fetch('arguments', {})
          raise Error, 'Invalid ACP tool request' unless @tools.any? { |tool| tool[:name] == name } && args.is_a?(Hash)

          ToolCall.new(id: "call_#{SecureRandom.hex(12)}", name: name, arguments: args)
        end
      end
    end
  end
end
