# frozen_string_literal: true

module RubyLLM
  module Protocols
    # The Anthropic Messages API.
    class Anthropic < Protocol
      include Anthropic::Chat
      include Anthropic::Embeddings
      include Anthropic::Media
      include Anthropic::Models
      include Anthropic::RequestShapes
      include Anthropic::Shell
      include Anthropic::Streaming
      include Anthropic::TextEditor
      include Anthropic::Tools
      include Protocol::PausedTurns

      DEFAULT_MAX_OUTPUT_TOKENS = 4096

      # web_search/web_fetch pin allowed_callers to direct invocation: their
      # 2026 tool versions otherwise default to requiring programmatic tool
      # calling, which not every model supports.
      MCP_BETA = 'mcp-client-2026-11-21'
      CODE_CALLER = 'code_execution_20260120'
      SERVER_TOOL_ALIASES = {
        web_search: { tool: { type: 'web_search_20260318', name: 'web_search', allowed_callers: ['direct'] } },
        web_fetch: { tool: { type: 'web_fetch_20260318', name: 'web_fetch', allowed_callers: ['direct'] } },
        url_context: { tool: { type: 'web_fetch_20260318', name: 'web_fetch', allowed_callers: ['direct'] } },
        code_execution: { tool: { type: 'code_execution_20260521', name: 'code_execution' } },
        mcp: lambda do |options|
          options = Support::Utils.deep_symbolize_keys(options)
          name = options[:name] || 'mcp'
          server = { type: 'url', name: name }.merge(options.slice(:url, :authorization_token))
          {
            tool: { type: 'mcp_toolset', mcp_server_name: name }
              .merge(Anthropic.mcp_tool_filter(options))
              .merge(options.slice(:default_config, :configs)),
            payload: { mcp_servers: [server] },
            headers: { 'anthropic-beta' => MCP_BETA }
          }
        end
      }.freeze

      # Returns the text of +message+ that holds its answer when its turn ran
      # server tools, or +nil+ when all of its content is the answer. Reads
      # only what the message keeps, so a restored message answers the same.
      def self.parse_answer_text(message)
        Chat.parse_answer_text(message)
      end

      # Returns the pages the message's web searches returned, as WebSource objects.
      def self.parse_web_sources(message)
        Chat.parse_web_sources(message)
      end

      def self.mcp_tool_filter(options) # :nodoc:
        approval = options[:require_approval]
        unless approval.nil? || approval.to_s == 'never'
          raise ArgumentError, "Anthropic runs MCP tools without approval; use require_approval: 'never'"
        end

        tools = options[:allowed_tools]
        tools = tools[:tool_names] if tools.is_a?(Hash) && tools.keys == [:tool_names]
        return {} if tools.nil?
        raise ArgumentError, 'Anthropic filters MCP tools by name; use allowed_tools: [name]' unless tools.is_a?(Array)

        { default_config: { enabled: false }, configs: tools.to_h { |tool| [tool.to_sym, { enabled: true }] } }
      end

      def server_tool_aliases
        SERVER_TOOL_ALIASES
      end

      def tool_search?
        true
      end

      BACKGROUND_TOOL_PROVIDERS = %w[anthropic bedrock vertexai].freeze

      def background_tool_calls?
        BACKGROUND_TOOL_PROVIDERS.include?(@provider.slug)
      end

      def server_compaction?(_compaction)
        true
      end

      # Calls to a native tool that a chat's own tool runs become calls of
      # that tool. The turn keeps its native blocks to replay them, with the
      # other calls under the names their functions are declared with.
      def route_native_tool_calls(message, tools)
        return message unless message.is_a?(Message)

        calls = message.tool_calls.transform_values { |call| native_tool_call(call, tools) || call }
        return message if calls.all? { |key, call| call.equal?(message.tool_calls[key]) }

        raw = message.raw_content || render_message(flatten_message(message))[:content]
        message.with_tool_calls(calls).with_raw_content(raw)
      end

      def native_tool_call(call, tools)
        bash_tool_call(call, tools) || editor_tool_call(call, tools)
      end

      def skipped_tool_call_error(tool_call)
        Tools::CLIENT_TOOLSETS[tool_call.namespace]
      end

      # If this is a computer call, return a computer prepared for this call,
      # using ComputerUse as its handler.
      def self.computer_tool(computer, call) # :nodoc:
        return unless ComputerUse.call?(call)

        computer.for_call(call, handler: ComputerUse)
      end

      def program_waiting?(messages)
        return false unless continued_container(messages)

        turn = messages.reverse.find { |message| message.role == :assistant }
        turn.raw_content.any? { |block| block.is_a?(Hash) && Tools.programmatic_tool_use?(block) }
      end

      private

      # A native tool declaration, such as the bash or text editor tool,
      # takes the place of the application's function of the same name,
      # which then runs its calls.
      def merge_server_tool_entries(payload, entries)
        names = entries.filter_map { |entry| entry[:name] || entry['name'] }
        functions = Array(payload[:tools]).reject { |tool| tool.key?(:input_schema) && names.include?(tool[:name]) }
        payload[:tools] = functions + entries
      end

      def sync_response(payload, additional_headers = {})
        with_advisor_usage { super(payload, beta_headers(additional_headers, payload)) }
      end

      def stream_response(payload, additional_headers = {}, &)
        with_advisor_usage { super(payload, beta_headers(additional_headers, payload), &) }
      end

      # The advisor tool runs another model inside the request, which the
      # API bills at that model's rates.
      def with_advisor_usage
        @advisor_iterations = []
        yield
      ensure
        iterations = @advisor_iterations
        @advisor_iterations = nil
        iterations.each { |usage| @usage_tracker.add(model: usage['model'], tokens: advisor_tokens(usage)) }
      end

      def post_count_tokens(payload)
        @connection.post(count_tokens_url, payload) { |request| request.headers.merge!(beta_headers({}, payload)) }
      end

      def beta_headers(additional_headers, payload)
        apply_binding_beta(apply_files_beta(canonical_beta_headers(additional_headers), payload), payload)
      end

      def merge_tool_headers(tool_headers, headers)
        headers = canonical_beta_headers(headers)
        return super unless tool_headers[BETA_HEADER] && headers[BETA_HEADER]

        super.merge(BETA_HEADER => join_betas(tool_headers[BETA_HEADER], headers[BETA_HEADER]))
      end

      def segment_raw_content(segment)
        render_message(segment)[:content]
      end

      def render_code_tools(payload, names)
        tools = Array(payload[:tools]).map { |tool| code_callable(tool, names) }
        tools << SERVER_TOOL_ALIASES[:code_execution][:tool].dup unless tools.any? { |tool| code_execution_tool?(tool) }
        payload.merge(tools:)
      end

      def code_callable(tool, names)
        return tool unless names.include?(block_value(tool, :name)) && client_tool?(tool)
        return tool if block_value(tool, :allowed_callers)

        tool.merge(allowed_callers: [CODE_CALLER])
      end

      def client_tool?(tool)
        [nil, 'custom'].include?(block_value(tool, :type))
      end

      def code_execution_tool?(tool)
        block_value(tool, :type).to_s.start_with?('code_execution_')
      end
    end
  end
end
