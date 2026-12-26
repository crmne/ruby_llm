# frozen_string_literal: true

require 'json'

module RubyLLM
  module Protocols
    class Anthropic
      # Streaming methods of the Anthropic API integration
      module Streaming
        ERROR_STATUSES = {
          'invalid_request_error' => 400,
          'authentication_error' => 401,
          'billing_error' => 402,
          'permission_error' => 403,
          'not_found_error' => 404,
          'request_too_large' => 413,
          'rate_limit_error' => 429,
          'api_error' => 500,
          'timeout_error' => 504,
          'overloaded_error' => 529
        }.freeze

        private

        def stream_response(payload, additional_headers = {}, &)
          # Avoid Net::HTTP's auto-inflate: Cloudflare's gzip flushes
          # infrequently for SSE, batching chunks until each flush.
          message = super(payload, additional_headers.merge('Accept-Encoding' => 'identity'), &)
          message.finish_reason == :schema_enforcement_failed ? discard_unenforced_calls(message) : message
        end

        def discard_unenforced_calls(message)
          blocks = message.raw_content
          blocks = without_unenforced_calls(blocks, Chat::SCHEMA_ENFORCEMENT_FAILED) if blocks
          message.with_tool_calls({}).with_raw_content(blocks)
        end

        def stream_url
          completion_url
        end

        def stream_finished?(data, chunk)
          data['type'] == 'message_stop' || super
        end

        def build_chunk(data)
          delta_type = data.dig('delta', 'type')
          track_stream_blocks(data, delta_type)

          Chunk.new(
            role: :assistant,
            model: parse_model_id(data),
            content: parse_content_delta(data, delta_type),
            citations: parse_block_citations(data),
            thinking: Thinking.build(
              text: parse_thinking_delta(data, delta_type),
              signature: parse_signature_delta(data, delta_type)
            ),
            input_tokens: parse_input_tokens(data),
            output_tokens: parse_output_tokens(data),
            thinking_tokens: parse_thinking_tokens(data),
            cache_read_tokens: parse_cache_read_tokens(data),
            cache_write_tokens: parse_cache_write_tokens(data),
            cache_write_tokens_by_ttl: parse_cache_write_by_ttl(data),
            server_tool_use: parse_server_tool_use(data),
            tool_calls: extract_tool_calls(data),
            server_tool_calls: parse_started_server_tool_calls(data),
            finish_reason: normalize_finish_reason(data.dig('delta', 'stop_reason')),
            **stream_end_fields(data)
          )
        end

        def parse_server_tool_use(data)
          data.dig('message', 'usage', 'server_tool_use') || data.dig('usage', 'server_tool_use')
        end

        # Reconstructs the response's content blocks from stream events so
        # turns that used server tools can be replayed verbatim, exactly as
        # the non-streaming path does with the response body.
        # Resetting on message_start matters for pause_turn continuations,
        # which stream several messages through one protocol instance.
        def track_stream_blocks(data, delta_type)
          case data['type']
          when 'message_start' then reset_stream_blocks
          when 'content_block_start' then track_stream_block_start(data)
          when 'content_block_delta' then track_stream_block_delta(data, delta_type)
          when 'content_block_stop' then finalize_stream_block(data['index'])
          end
          track_stream_container(data)
        end

        def track_stream_container(data)
          container = data.dig('message', 'container') if data['message'].is_a?(Hash)
          container ||= data.dig('delta', 'container') if data['delta'].is_a?(Hash)
          @stream_container = container if container
        end

        def reset_stream_blocks
          @stream_blocks = {}
          @stream_block_json = {}
          @saw_server_block = false
          @stream_container = nil
        end

        def track_stream_block_start(data)
          block = Support::Utils.deep_dup(data['content_block'] || {})
          @stream_blocks ||= {}
          @stream_blocks[data['index']] = block
          @saw_server_block = true if native_block?(block)
          return unless block['type'].to_s.end_with?('tool_use')

          @stream_block_json ||= {}
          @stream_block_json[data['index']] = +''
        end

        def track_stream_block_delta(data, delta_type)
          block = @stream_blocks&.dig(data['index'])
          return unless block

          case delta_type
          when 'text_delta' then append_stream_text(block, 'text', data.dig('delta', 'text'))
          when 'thinking_delta' then append_stream_text(block, 'thinking', data.dig('delta', 'thinking'))
          when 'signature_delta' then block['signature'] = data.dig('delta', 'signature')
          when 'input_json_delta' then @stream_block_json&.dig(data['index'])&.<< data.dig('delta', 'partial_json').to_s
          when 'citations_delta' then (block['citations'] ||= []) << data.dig('delta', 'citation')
          when 'compaction_delta' then append_stream_text(block, 'content', data.dig('delta', 'content'))
          end
        end

        def append_stream_text(block, key, text)
          block[key] = +block[key].to_s
          block[key] << text.to_s
        end

        def finalize_stream_block(index)
          json = @stream_block_json&.dig(index)
          block = @stream_blocks&.dig(index)
          return unless json && block

          block['input'] = json.empty? ? block['input'] || {} : parse_stream_block_input(json, block)
        end

        def parse_stream_block_input(json, block)
          JSON.parse(json)
        rescue JSON::ParserError
          block['input'] || {}
        end

        def stream_end_fields(data)
          return {} unless data['type'] == 'message_stop'

          blocks = stream_block_list
          {
            server_tool_calls: parse_server_tool_calls(blocks),
            raw_content: (with_container(blocks, @stream_container) if keep_stream_blocks?(blocks)),
            raw_reasoning: parse_thinking_blocks(blocks)
          }
        end

        # Announces a call or result as its block starts. The complete ones
        # replace them by ID, in place, when the message stops, so a block
        # without an ID and those after it wait until then.
        def parse_started_server_tool_calls(data)
          block = data['content_block']
          return [] unless block && parse_server_tool_calls(stream_block_list).all?(&:id)

          parse_server_tool_calls([block])
        end

        def keep_stream_blocks?(blocks)
          @saw_server_block || @continuing_turn || interleaved_thinking?(blocks)
        end

        def stream_block_list
          (@stream_blocks || {}).sort.map { |_index, block| block }
        end

        def parse_content_delta(data, delta_type)
          return data.dig('delta', 'text') if delta_type == 'text_delta'

          nil
        end

        # A citation delta arrives before the text it supports, so a block's
        # citations wait for the block to stop and take its span of the response.
        def parse_block_citations(data)
          return nil unless data['type'] == 'content_block_stop'

          block = @stream_blocks&.dig(data['index'])
          citations = Array(block && block['citations']).compact
          return nil if citations.empty?

          text = block['text'].to_s
          start_index = stream_text_length_before(data['index'])
          citations.map do |citation|
            Chat.parse_citation(citation, text:, start_index:, end_index: start_index + text.length)
          end
        end

        def stream_text_length_before(index)
          @stream_blocks.sum do |block_index, block|
            block_index < index && block['type'] == 'text' ? block['text'].to_s.length : 0
          end
        end

        def parse_thinking_delta(data, delta_type)
          return data.dig('delta', 'thinking') if delta_type == 'thinking_delta'
          return '' if delta_type == 'signature_delta'

          nil
        end

        def parse_signature_delta(data, delta_type)
          return data.dig('delta', 'signature') if delta_type == 'signature_delta'
          return parse_thinking_signature(stream_block_list) if data['type'] == 'message_stop'

          nil
        end

        def json_delta?(data)
          return false unless data['type'] == 'content_block_delta' && data.dig('delta', 'type') == 'input_json_delta'

          block = @stream_blocks&.dig(data['index'])
          block.nil? || block['type'] == 'tool_use'
        end

        def parse_streaming_error(data)
          error_data = JSON.parse(data)
          return unless error_data.is_a?(Hash) && error_data['type'] == 'error'

          error = error_data['error']
          return [500, error.to_s] unless error.is_a?(Hash)

          [ERROR_STATUSES.fetch(error['type'], 500), error['message']]
        end
      end
    end
  end
end
