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

      # How many times a turn that stops with pause_turn is automatically
      # continued before RubyLLM returns what it has.
      MAX_PAUSE_TURN_CONTINUATIONS = 8

      DEFAULT_MAX_OUTPUT_TOKENS = 4096

      # web_search/web_fetch pin allowed_callers to direct invocation: their
      # 2026 tool versions otherwise default to requiring programmatic tool
      # calling, which not every model supports.
      MCP_BETA = 'mcp-client-2025-11-20'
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

      def server_compaction?(_compaction)
        true
      end

      # Calls to a native tool that a chat's own tool runs become calls of
      # that tool. The turn keeps its native blocks to replay them.
      def route_native_tool_calls(message, tools)
        return message unless message.is_a?(Message)

        calls = message.tool_calls.transform_values { |call| native_tool_call(call, tools) || call }
        return message if calls.all? { |key, call| call.equal?(message.tool_calls[key]) }

        raw = message.raw_content || render_message(message)[:content]
        message.with_tool_calls(calls).with_raw_content(raw)
      end

      def native_tool_call(call, tools)
        bash_tool_call(call, tools) || editor_tool_call(call, tools)
      end

      def skipped_tool_call_error(tool_call)
        Tools::CLIENT_TOOLSETS[tool_call.namespace]
      end

      # Server tools can pause a long turn with stop_reason pause_turn; the
      # API expects the conversation back verbatim to continue it. Segments
      # are merged into the single Message the caller sees.
      def complete(messages, ...)
        segments = []
        current_messages = messages

        MAX_PAUSE_TURN_CONTINUATIONS.times do
          @continuing_turn = segments.any?
          message = super(current_messages, ...)
          segments << message
          break unless message.finish_reason == :pause_turn

          current_messages = current_messages + [message] # rubocop:disable Style/SelfAssignment
        end

        merge_turn_segments(segments)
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

      def merge_turn_segments(segments)
        return segments.first if segments.one?

        final = segments.last
        Message.new(
          role: :assistant,
          content: segments.filter_map(&:content).join,
          citations: merge_citations(segments),
          server_tool_calls: segments.flat_map(&:server_tool_calls),
          raw_content: merge_raw_content(segments),
          thinking: merge_thinking(segments),
          tool_calls: merge_tool_calls(segments),
          tokens: Tokens.aggregate(segments.map(&:tokens)),
          finish_reason: final.finish_reason,
          model: final.model,
          raw: final.raw
        )
      end

      # A signature covers one segment's thinking, so joined text carries
      # none; replay sends each segment's own blocks from raw_content.
      def merge_thinking(segments)
        thoughts = segments.filter_map(&:thinking)
        return thoughts.first if thoughts.size <= 1

        texts = thoughts.filter_map(&:text)
        Thinking.build(text: (texts.join unless texts.empty?))
      end

      def merge_citations(segments)
        offset = 0
        segments.flat_map do |segment|
          citations = segment.citations.map { |citation| offset_citation(citation, offset) }
          offset += segment.content.to_s.length
          citations
        end
      end

      def offset_citation(citation, offset)
        return citation unless citation.start_index && citation.end_index

        Citation.new(citation.to_h.merge(start_index: citation.start_index + offset,
                                         end_index: citation.end_index + offset))
      end

      def merge_raw_content(segments)
        return unless segments.any?(&:raw_content)

        segments.flat_map { |segment| segment.raw_content || render_message(segment)[:content] }
      end

      def merge_tool_calls(segments)
        merged = segments.filter_map(&:tool_calls).reduce({}, :merge)
        merged.empty? ? nil : merged
      end
    end
  end
end
