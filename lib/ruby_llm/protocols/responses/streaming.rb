# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Responses
      # Streaming methods of the OpenAI Responses API. Events are semantic:
      # each SSE data frame carries a `type` describing what changed.
      module Streaming
        ERROR_STATUSES = ChatCompletions::Streaming::ERROR_STATUSES.merge('too_many_requests' => 429).freeze

        module_function

        def stream_response(...)
          @citation_content_lengths = Hash.new(0)
          @citation_markers = {}
          @reasoning_output_index = nil
          @text_output_index = nil
          super
        end

        def stream_finished?(data, _chunk)
          %w[response.completed response.incomplete].include?(data['type'])
        end

        def build_chunk(data)
          case data['type']
          when 'response.output_text.delta', 'response.refusal.delta'
            build_text_chunk(data)
          when 'response.reasoning_summary_text.delta'
            chunk thinking: Thinking.build(text: data['delta'])
          when 'response.reasoning_summary_part.added'
            build_reasoning_summary_part_chunk(data)
          when 'response.output_text.done', 'response.refusal.done'
            build_text_done_chunk(data)
          when 'response.output_text.annotation.added'
            build_annotation_chunk(data)
          when 'response.content_part.added'
            build_content_part_added_chunk(data)
          when 'response.output_item.added'
            build_item_added_chunk(data)
          when 'response.function_call_arguments.delta'
            chunk tool_calls: { data['output_index'] => ToolCall.new(name: nil, arguments: data['delta']) }
          when 'response.output_item.done'
            build_item_done_chunk(data)
          when 'response.completed', 'response.incomplete'
            build_final_chunk(data)
          when 'response.failed'
            raise_failed_response(data['response'] || {})
          else
            chunk
          end
        end

        def build_text_chunk(data)
          text_content_chunk(data, citation_markers(data).feed(data['delta']))
        end

        def build_text_done_chunk(data)
          text_content_chunk(data, citation_markers(data).finish)
        end

        def text_content_chunk(data, content)
          @citation_content_lengths ||= Hash.new(0)
          @citation_content_lengths[citation_content_position(data)] += content.to_s.length
          chunk content:
        end

        def build_annotation_chunk(data)
          position = citation_content_position(data)
          offset = (@citation_content_lengths || {}).sum do |key, length|
            (key <=> position).negative? ? length : 0
          end

          chunk citations: offset_citations(parse_annotations([data['annotation']], nil), offset, nil,
                                            citation_markers(data))
        end

        def citation_markers(data)
          @citation_markers ||= {}
          @citation_markers[citation_content_position(data)] ||= CitationMarkers.new
        end

        def stream_remainder
          content = (@citation_markers || {}).values.filter_map(&:finish).join
          chunk content: content unless content.empty?
        end

        def citation_content_position(data)
          [data.fetch('output_index', 0), data.fetch('content_index', 0)]
        end

        def build_reasoning_summary_part_chunk(data)
          earlier_item = @reasoning_output_index && @reasoning_output_index != data['output_index']
          @reasoning_output_index = data['output_index']
          return chunk unless earlier_item || data['summary_index'].positive?

          chunk thinking: Thinking.build(text: "\n\n")
        end

        def build_item_added_chunk(data)
          item = data['item']
          return chunk unless item['type'] == 'function_call'

          chunk tool_calls: {
            data['output_index'] => ToolCall.new(provider_call_id: item['call_id'], name: item['name'],
                                                 namespace: item['namespace'], arguments: +'')
          }
        end

        def build_content_part_added_chunk(data)
          return chunk unless Chat::MESSAGE_TEXT_KEYS.key?(data.dig('part', 'type'))

          output_index = data['output_index']
          earlier_item = @text_output_index && @text_output_index != output_index
          @text_output_index = output_index
          return chunk unless earlier_item

          @citation_content_lengths[[output_index, -1]] += Chat::MESSAGE_SEPARATOR.length
          chunk content: Chat::MESSAGE_SEPARATOR
        end

        def build_item_done_chunk(data)
          item = data['item']
          return build_function_call_done_chunk(data) if item['type'] == 'function_call'
          return chunk unless item['type'] == 'reasoning' && item['encrypted_content']

          chunk thinking: Thinking.build(text: nil, signature: item['encrypted_content'])
        end

        def build_function_call_done_chunk(data)
          item = data['item']
          arguments = completed_function_call_arguments(item['arguments'])
          return chunk unless arguments

          chunk tool_calls: {
            data['output_index'] => ToolCall.new(provider_call_id: item['call_id'], name: item['name'],
                                                 namespace: item['namespace'], arguments:)
          }
        end

        def completed_function_call_arguments(arguments)
          return unless arguments.is_a?(String)

          parsed = JSON.parse(arguments)
          parsed if parsed.is_a?(Hash)
        rescue JSON::ParserError
          nil
        end

        def build_final_chunk(data)
          response = data['response'] || {}
          output = response['output'] || []
          server_tool_calls = parse_server_tool_items(output)

          chunk model: response['model'],
                tool_calls: parse_final_tool_calls(output, finish_reason: parse_finish_reason(response)),
                finish_reason: parse_finish_reason(response),
                content_filters: ChatCompletions::ContentFilters.parse_content_filters(response),
                citations: parse_citations(response, output, streamed_parts: streamed_citation_parts),
                server_tool_calls: server_tool_calls,
                raw_content: keep_raw_output?(output, server_tool_calls) ? output : nil,
                phase: parse_phase(output),
                **parse_usage(response['usage'] || {}),
                server_tool_use: parse_server_tool_use(response)
        end

        def parse_final_tool_calls(output, finish_reason:)
          calls = parse_tool_approvals(output, finish_reason:).values + parse_computer_calls(output) +
                  parse_shell_calls(output) + parse_patch_calls(output)
          ToolCall.index(calls, by: :provider_call_id)
        end

        def streamed_citation_parts
          offset = 0
          (@citation_content_lengths || {}).sort.to_h do |position, length|
            start = offset
            offset += length
            [position, [start, length, @citation_markers[position]]]
          end
        end

        def raise_failed_response(response)
          body = { 'error' => response['error'] }
          raise_stream_error(JSON.generate(body), body, nil)
        end

        # OpenAI reports a stream error as a flat event carrying a code. Azure
        # nests the code and type under an error object, as a failed response
        # and Chat Completions do.
        def parse_streaming_error(data)
          event = JSON.parse(data)
          error = stream_error(event)
          return super unless error

          [ERROR_STATUSES[error['code']] || ERROR_STATUSES.fetch(error['type'], 400), error['message']]
        end

        def stream_error(event)
          return unless event.is_a?(Hash)
          return event['error'] if event['error'].is_a?(Hash)

          event if event['type'] == 'error'
        end

        def chunk(content: nil, **attributes)
          Chunk.new(role: :assistant, content: content, **attributes)
        end
      end
    end
  end
end
