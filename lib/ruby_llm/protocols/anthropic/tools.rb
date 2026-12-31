# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Anthropic
      # Tools methods of the Anthropic API integration
      module Tools
        module_function

        NATIVE_TOOL_SEARCH = {
          type: 'tool_search_tool_bm25_20251119',
          name: 'tool_search_tool_bm25'
        }.freeze

        WAIT_TOOL = { type: 'wait_20261101', name: 'wait' }.freeze

        def find_tool_uses(blocks)
          blocks.select { |c| c['type'] == 'tool_use' }
        end

        # A tool_use block that code running in a server tool made, rather
        # than the model itself. Its turn replays as returned, with the
        # caller the paused code waits on.
        def programmatic_tool_use?(block)
          return false unless block['type'] == 'tool_use'

          caller = block['caller']
          caller.is_a?(Hash) && caller['type'] != 'direct'
        end

        def tool_search_block?(block)
          return true if block['type'] == 'tool_search_tool_result'

          block['type'] == 'server_tool_use' && block['name'].to_s.start_with?('tool_search_tool_')
        end

        def render_tool_result(msg, citations: false)
          {
            role: 'user',
            content: [render_tool_result_block(msg, citations:)]
          }
        end

        def render_tool_result_block(msg, citations: false, tool_call: nil, background: true)
          block = {
            type: 'tool_result',
            tool_use_id: msg.provider_call_id,
            content: render_tool_result_content(msg, citations:)
          }
          block[:status] = 'running' if background && msg.background?
          return block unless tool_call&.namespace

          block[:toolset_name] = tool_call.namespace
          error = msg.tool_error_message
          return block unless error

          block.merge(is_error: true, content: [{ type: 'text', text: error.to_s }])
        end

        def render_tool_result_content(msg, citations: false)
          search_results = RubyLLM::SearchResults.from_content(msg.content)
          return search_results.results.map { |result| search_result_block(result) } if search_results

          content = msg.content
          content = nil if content&.strip&.empty?
          content = '(no output)' if content.nil? && msg.attachments.empty?

          Media.render_content(content, msg.attachments, citations:)
        end

        def search_result_block(result)
          {
            type: 'search_result',
            source: result[:source_id] || result[:url] || result[:title],
            title: result[:title],
            content: [{ type: 'text', text: result[:text] }],
            citations: { enabled: true }
          }
        end

        CLIENT_TOOLSETS = {
          'computer' => 'Not executed: an earlier computer action in this turn failed.',
          'browser' => 'Not executed: an earlier action in this turn failed.'
        }.freeze

        def render_tools(tools)
          tools.values.reject(&:namespace).map { |tool| function_for(tool) }
        end

        def function_for(tool)
          return WAIT_TOOL.dup if tool.is_a?(RubyLLM::Tools::Wait)

          if tool.computer?
            return RubyLLM::Support::Utils.deep_merge({ type: 'computer_toolset_20260801' }, tool.provider_options)
          end

          input_schema = tool.parameters_schema ||
                         RubyLLM::Tool::SchemaDefinition.from_parameters(tool.declared_parameters)&.json_schema

          declaration = {
            name: tool.name,
            description: tool.description,
            input_schema: input_schema&.except('strict', :strict) || default_input_schema
          }
          declaration[:defer_loading] = true if deferred?(tool)

          RubyLLM::Support::Utils.deep_merge(declaration, tool.provider_options)
        end

        def deferred?(tool)
          tool.is_a?(RubyLLM::Tool::Deferred)
        end

        # The API requires a search tool next to deferred tools, and rejects
        # search blocks in the history of a request that declares none.
        def apply_tool_search(payload)
          tools = Array(payload[:tools])
          return payload if tools.any? { |tool| search_tool?(tool) }
          return payload.merge(tools: tools + [NATIVE_TOOL_SEARCH.dup]) if defers_loading?(tools)

          payload.merge(messages: without_tool_search_blocks(payload[:messages]))
        end

        def defers_loading?(tools)
          tools.any? { |tool| tool[:defer_loading] || tool['defer_loading'] }
        end

        def search_tool?(tool)
          (tool[:type] || tool['type']).to_s.start_with?('tool_search_tool_')
        end

        def without_tool_search_blocks(messages)
          messages.filter_map do |message|
            next message unless message[:content].is_a?(Array)

            content = message[:content].reject { |block| tool_search_block?(block) }
            message.merge(content:) unless content.empty?
          end
        end

        def extract_tool_calls(data)
          if json_delta?(data)
            parse_tool_call_delta(data)
          elsif content_block_start?(data)
            parse_tool_call_start(data)
          else
            parse_tool_calls(data['content_block'])
          end
        end

        def parse_tool_call_delta(data)
          { data['index'] => ToolCall.new(name: nil, arguments: data.dig('delta', 'partial_json')) }
        end

        def parse_tool_call_start(data)
          tool_calls = parse_tool_calls(data['content_block'])
          return tool_calls if tool_calls.nil? || data['index'].nil?

          { data['index'] => tool_calls.values.first }
        end

        def content_block_start?(data)
          data['type'] == 'content_block_start'
        end

        def parse_tool_calls(content_blocks)
          content_blocks = [content_blocks] unless content_blocks.is_a?(Array)

          calls = content_blocks.filter_map do |block|
            next unless block && block['type'] == 'tool_use'

            ToolCall.new(
              provider_call_id: block['id'],
              name: block['name'],
              namespace: block['toolset_name'],
              arguments: block['input']
            )
          end

          ToolCall.index(calls, by: :provider_call_id) unless calls.empty?
        end

        def default_input_schema
          {
            'type' => 'object',
            'properties' => {},
            'required' => [],
            'additionalProperties' => false
          }
        end

        def build_tool_choice(tool_prefs)
          tool_choice = tool_prefs[:choice]
          calls_in_response = tool_prefs[:calls]
          tool_choice = :auto if tool_choice.nil?

          {
            type: case tool_choice
                  when :auto, :none
                    tool_choice
                  when :required
                    :any
                  else
                    :tool
                  end
          }.tap do |tc|
            tc[:name] = tool_choice if tc[:type] == :tool
            tc[:disable_parallel_tool_use] = calls_in_response == :one if tc[:type] != :none && !calls_in_response.nil?
          end
        end
      end
    end
  end
end
