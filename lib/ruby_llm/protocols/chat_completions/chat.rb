# frozen_string_literal: true

module RubyLLM
  module Protocols
    class ChatCompletions
      # Chat methods of the OpenAI API integration
      module Chat
        FINISH_REASONS = {
          'stop' => :stop, 'length' => :max_tokens, 'tool_calls' => :tool_calls,
          'function_call' => :tool_calls, 'content_filter' => :content_filter
        }.freeze

        OPENAI_INLINE_FILE_LIMIT = 50 * 1024 * 1024
        PROMPT_CACHE_OPTIONS = %i[key ttl mode retention].freeze

        UNSUPPORTED_PARAMETER_CODES = %w[unsupported_parameter unsupported_value unknown_parameter].freeze
        # The Responses API reports some of these, such as a temperature,
        # with a +param+ and no +code+.
        UNSUPPORTED_PARAMETER_MESSAGE = /\AUnsupported (?:parameter|value): /
        PARAMETERS = {
          'temperature' => :temperature, 'reasoning_effort' => :thinking,
          'max_tokens' => :max_output_tokens, 'max_completion_tokens' => :max_output_tokens
        }.freeze

        def completion_url
          'chat/completions'
        end

        # OpenAI names the rejected parameter in +param+ and why in +code+.
        def parse_unsupported_parameter(response)
          body = response.body
          body = JSON.parse(body) if body.is_a?(String)
          error = body['error'] if body.is_a?(Hash)
          return unless error.is_a?(Hash) && unsupported_parameter_error?(error)
          return unless error['param'].is_a?(String) && !error['param'].empty?

          error['param']
        rescue JSON::ParserError
          nil
        end

        def unsupported_parameter_error?(error)
          return UNSUPPORTED_PARAMETER_CODES.include?(error['code']) if error['code']

          error['message'].to_s.match?(UNSUPPORTED_PARAMETER_MESSAGE)
        end

        # The wire parameters that carry RubyLLM settings, by name.
        def wire_parameters = PARAMETERS

        module_function

        def finish_reasons = FINISH_REASONS

        def normalize_finish_reason(reason)
          return nil if reason.nil?

          finish_reasons.fetch(reason.to_s) { reason.to_s.downcase.to_sym }
        end

        def parse_finish_reason(data)
          normalize_finish_reason(data.dig('choices', 0, 'finish_reason'))
        end

        # OpenAI strict mode rejects an object whose properties are not all
        # required, so a schema with optional properties goes out non-strict
        # unless the caller asked for strict explicitly.
        def schema_strict(schema)
          schema.key?(:strict) ? schema[:strict] : strict_schema?(schema[:schema])
        end

        def strict_schema?(node)
          return true unless node.is_a?(Hash)
          return false if optional_properties?(node)

          subschemas(node).all? { |schema| strict_schema?(schema) }
        end

        def subschemas(node)
          keyed = node.values_at(:properties, :$defs, :definitions).grep(Hash).flat_map(&:values)
          keyed + node.values_at(:items, :prefixItems, :anyOf, :oneOf, :allOf, :additionalProperties).flatten(1)
        end

        def optional_properties?(node)
          properties = node[:properties]
          return false unless properties.is_a?(Hash)

          (properties.keys.map(&:to_s) - Array(node[:required]).map(&:to_s)).any?
        end

        # rubocop:disable-next Metrics/PerceivedComplexity
        def render_payload(messages, tools:, temperature:, model:, stream: false, max_output_tokens: nil, schema: nil,
                           thinking: nil, citations: false, caching: nil, tool_prefs: nil)
          warn_unsupported_citations(model) if citations && !model.supports?(:citations)
          tool_prefs ||= {}
          payload = {
            model: model.id,
            messages: render_messages(messages, caching: caching),
            stream: stream
          }

          payload[:temperature] = temperature unless temperature.nil?
          payload[max_output_tokens_field(model)] = max_output_tokens unless max_output_tokens.nil?
          if tools.any?
            payload[:tools] = tools.map { |_, tool| tool_for(tool) }
            payload[:tool_choice] = build_tool_choice(tool_prefs[:choice]) unless tool_prefs[:choice].nil?
            payload[:parallel_tool_calls] = tool_prefs[:calls] == :many unless tool_prefs[:calls].nil?
          end

          if schema
            payload[:response_format] = {
              type: 'json_schema',
              json_schema: {
                name: schema[:name],
                schema: schema[:schema],
                strict: schema_strict(schema)
              }
            }
          end

          effort = resolve_effort(thinking)
          payload[:reasoning_effort] = effort if effort

          payload[:stream_options] = { include_usage: true } if stream
          apply_prompt_cache_params(payload, caching)
          payload
        end

        # OpenAI and Azure reject max_tokens on their reasoning models and
        # accept max_completion_tokens on every model; the rest of the wire
        # format only knows max_tokens.
        def max_output_tokens_field(_model)
          %w[openai azure].include?(@provider.slug) ? :max_completion_tokens : :max_tokens
        end

        def warn_unsupported_citations(model)
          RubyLLM.logger.warn(
            "#{model.id} does not support citations according to the model registry. " \
            'with_citations may have no effect.'
          )
        end

        def parse_completion_body(data, raw:)
          raise_stream_error(JSON.generate(data), data, nil) if data['error']

          message_data = data.dig('choices', 0, 'message')
          raise no_completion_message_error(data, raw) unless message_data

          content, thinking_from_blocks =
            parse_content_and_thinking(message_data['content'] || message_data['refusal'])
          thinking_text = thinking_from_blocks || parse_thinking_text(message_data)
          thinking_signature = parse_thinking_signature(message_data)
          answer, thinking_text, offset = parse_think_tags(content, thinking_text)

          finish_reason = parse_finish_reason(data)

          Message.new(
            role: :assistant,
            content: answer,
            citations: offset_citations(extract_citations(message_data, data, content), offset),
            thinking: Thinking.build(text: thinking_text, signature: thinking_signature),
            raw_reasoning: parse_raw_reasoning(message_data),
            tool_calls: parse_tool_calls(message_data['tool_calls'], response: raw, finish_reason: finish_reason),
            finish_reason: finish_reason,
            content_filters: ContentFilters.parse_content_filters(data),
            model: data['model'],
            raw: raw,
            **parse_completion_usage(data)
          )
        end

        def parse_completion_usage(data)
          usage = data['usage'] || {}

          {
            input_tokens: input_tokens(usage),
            output_tokens: output_tokens(usage),
            cache_read_tokens: cache_read_tokens(usage),
            cache_write_tokens: cache_write_tokens(usage),
            thinking_tokens: thinking_tokens(usage),
            server_tool_use: server_tool_use(usage),
            reported_cost: reported_cost(usage)
          }
        end

        def reported_cost(_usage)
          nil
        end

        # Per-tool counters end in _requests; OpenRouter's tool_calls_requested
        # and tool_calls_executed count every tool at once.
        def server_tool_use(usage)
          counters = usage['server_tool_use'] || usage['server_tool_use_details']
          counters.to_h.select { |counter, _| counter.end_with?('_requests') }
        end

        def no_completion_message_error(data, raw)
          finish_reason = data.dig('choices', 0, 'finish_reason')
          message = 'Provider returned no completion message'
          message = "#{message} (finish_reason: #{finish_reason})" if finish_reason
          Error.new(message, response: raw)
        end

        def input_tokens(usage)
          return usage['prompt_cache_miss_tokens'] if usage['prompt_cache_miss_tokens']

          prompt_tokens = usage['prompt_tokens']
          return unless prompt_tokens

          [prompt_tokens.to_i - cache_read_tokens(usage).to_i - cache_write_tokens(usage).to_i, 0].max
        end

        def output_tokens(usage)
          completion_tokens = usage['completion_tokens']
          return unless completion_tokens

          completion_tokens = completion_tokens.to_i
          generated_tokens = generated_tokens_from_total(usage)
          return completion_tokens unless generated_tokens && generated_tokens > completion_tokens

          generated_tokens
        end

        def generated_tokens_from_total(usage)
          prompt_tokens = usage['prompt_tokens']
          total_tokens = usage['total_tokens']
          return unless prompt_tokens && total_tokens

          [total_tokens.to_i - prompt_tokens.to_i, 0].max
        end

        def cache_read_tokens(usage)
          usage.dig('prompt_tokens_details', 'cached_tokens') || usage['prompt_cache_hit_tokens']
        end

        def cache_write_tokens(usage)
          return if usage.empty?

          usage.dig('prompt_tokens_details', 'cache_write_tokens') ||
            usage.dig('prompt_tokens_details', 'created_cache_tokens') ||
            usage.dig('input_tokens_details', 'cache_write_tokens') ||
            0
        end

        def thinking_tokens(usage)
          usage.dig('completion_tokens_details', 'reasoning_tokens') || usage['reasoning_tokens']
        end

        def extract_citations(message_data, data, content)
          annotations = parse_annotations(message_data['annotations'], content)
          return annotations if annotations.any?

          parse_root_citations(data)
        end

        def parse_annotations(annotations, content)
          Array(annotations).filter_map do |annotation|
            details = annotation['url_citation']
            next unless details.is_a?(Hash)

            start_index = details['start_index']
            end_index = details['end_index']

            Citation.new(
              url: details['url'],
              title: details['title'],
              text: annotated_text(content, start_index, end_index),
              start_index: start_index,
              end_index: end_index
            )
          end
        end

        def annotated_text(content, start_index, end_index)
          return nil unless content.is_a?(String) && start_index && end_index

          content[start_index...end_index]
        end

        # Perplexity and xAI return search citations at the root of the response.
        def parse_root_citations(data)
          search_results = data['search_results']
          return parse_search_results(search_results) if search_results.is_a?(Array) && search_results.any?

          Array(data['citations']).each_with_index.filter_map do |url, index|
            Citation.new(url: url, source_index: index) if url.is_a?(String)
          end
        end

        def parse_search_results(results)
          results.each_with_index.filter_map do |result, index|
            next unless result.is_a?(Hash)

            Citation.new(
              url: result['url'],
              title: result['title'],
              cited_text: result['snippet'],
              source_index: index
            )
          end
        end

        def apply_prompt_cache_params(payload, caching)
          return unless openai_prompt_caching?

          payload.merge!(prompt_cache_params(caching)) if caching
        end

        def openai_prompt_caching?
          true
        end

        def prompt_cache_params(caching)
          options = prompt_cache_options(caching)
          cache_options = build_prompt_cache_options(options)

          {}.tap do |params|
            params[:prompt_cache_key] = options[:key] if options[:key]
            params[:prompt_cache_options] = cache_options unless cache_options.empty?
          end
        end

        def build_prompt_cache_options(options)
          ttl = options[:ttl] || retention_ttl(options[:retention])

          {}.tap do |cache_options|
            cache_options[:mode] = options[:mode] if options[:mode]
            cache_options[:ttl] = render_cache_lifetime(ttl) if ttl
          end
        end

        def render_cache_lifetime(ttl)
          Protocol::CacheLifetime.render(ttl)
        end

        def retention_ttl(retention)
          return unless retention

          RubyLLM.logger.warn(
            'with_caching retention: is deprecated; OpenAI replaced prompt_cache_retention ' \
            'with prompt_cache_options. Use ttl: instead.'
          )
          retention
        end

        def prompt_cache_options(caching)
          options = caching.to_h.transform_keys(&:to_sym)
          unsupported = options.keys - PROMPT_CACHE_OPTIONS
          return options if unsupported.empty?

          raise ArgumentError,
                'Chat Completions prompt caching accepts :key, :ttl, and :mode, ' \
                "got #{format_cache_option_keys(unsupported)}"
        end

        def cache_option_names = PROMPT_CACHE_OPTIONS

        def format_cache_option_keys(keys)
          keys.map { |key| ":#{key}" }.join(', ')
        end

        def render_messages(messages, caching: nil)
          messages_for_provider(messages)
            .chunk_while { |previous, current| current.tool_result? && (previous.tool_result? || carrier?(previous)) }
            .flat_map { |group| render_message_group(group, caching: caching) }
        end

        # An assistant turn's tool results must stay consecutive, so the
        # attachment carriers of a round follow the whole run.
        def render_message_group(group, caching: nil)
          formatted = group.filter_map do |msg|
            next if attachments_only_assistant_message?(msg)

            render_message(msg.role == :assistant ? msg.with_attachments([]) : msg, caching: caching)
          end
          carriers = group.select { |msg| carrier?(msg) }.map do |msg|
            msg.tool_result? ? tool_attachment_message(msg) : assistant_attachment_message(msg)
          end

          formatted + carriers
        end

        def carrier?(msg)
          (msg.tool_result? || msg.role == :assistant) && msg.attachments.any?
        end

        def attachments_only_assistant_message?(msg)
          msg.role == :assistant && msg.attachments.any? && !msg.tool_call? && msg.thinking.nil? &&
            msg.content.to_s.empty?
        end

        def render_message(msg, caching: nil)
          {
            role: render_role(msg.role),
            content: render_message_content(msg, caching: caching),
            tool_calls: render_tool_calls(msg.tool_calls),
            tool_call_id: msg.provider_call_id
          }.compact.merge(render_thinking(msg))
        end

        # Chat Completions tool messages are text-only on the wire, so tool
        # attachments ride a user message spliced in after the results.
        def tool_attachment_message(msg)
          attachment_message("Attachments from tool call #{msg.provider_call_id}:", msg.attachments)
        end

        # Assistant messages take only text, so a replayed turn's attachments
        # ride a user message after it, as on Responses.
        def assistant_attachment_message(msg)
          attachment_message('Attachments from the assistant:', msg.attachments)
        end

        def attachment_message(label, attachments)
          parts = [Media.render_text(label)]
          parts.concat(render_content(nil, attachments))
          { role: 'user', content: parts }
        end

        def messages_for_provider(messages)
          system_messages, other_messages = messages.partition { |msg| msg.role == :system }
          system_messages + other_messages
        end

        def render_message_content(msg, caching: nil, **)
          content = render_content(msg.content, msg.tool_result? ? [] : msg.attachments)
          return '' if content.nil? && thinking_only_assistant_message?(msg)
          return content unless caching != false && msg.cache_until_here? && openai_prompt_caching?

          inject_cache_breakpoint(content, cache_breakpoint(msg))
        end

        def cache_breakpoint(_msg)
          { prompt_cache_breakpoint: { mode: 'explicit' } }
        end

        def inject_cache_breakpoint(content, breakpoint)
          parts = cache_breakpoint_parts(content)
          return content unless parts&.last.is_a?(Hash)

          parts[-1] = parts.last.merge(breakpoint)
          parts
        end

        def cache_breakpoint_parts(content)
          case content
          when Array then content.dup
          when String then [Media.render_text(content)] unless content.empty?
          end
        end

        def thinking_only_assistant_message?(msg)
          msg.role == :assistant && msg.thinking && !msg.tool_call?
        end

        def render_content(content, attachments = [])
          Media.render_content(content, attachments)
        end

        def render_role(role)
          case role
          when :system
            @config.openai_use_system_role ? 'system' : 'developer'
          else
            role.to_s
          end
        end

        def resolve_effort(thinking)
          return nil unless thinking

          effort = thinking.respond_to?(:effort) ? thinking.effort : thinking
          effort&.to_s
        end

        # safety_identifier is an OpenAI parameter; the other services on
        # this wire format reject or ignore it, so only OpenAI's own
        # endpoints receive it.
        def apply_end_user(payload, identifier)
          return super unless %w[openai azure].include?(@provider.slug)

          payload.merge(safety_identifier: identifier)
        end

        def provider_file_references?
          @provider.slug == 'openai'
        end

        def default_large_file_upload_threshold
          OPENAI_INLINE_FILE_LIMIT
        end

        def provider_file_attachable?(attachment)
          attachment.pdf?
        end

        def provider_file_upload_options(_attachment)
          { purpose: 'user_data' }
        end

        def render_thinking(msg)
          return {} unless msg.role == :assistant

          thinking = msg.thinking
          return {} unless thinking

          payload = {}
          if thinking.text
            payload[:reasoning] = thinking.text
            payload[:reasoning_content] = thinking.text
          end
          payload[:reasoning_signature] = thinking.signature if thinking.signature
          payload
        end

        def parse_thinking_text(message_data)
          candidate = message_data['reasoning_content'] || message_data['reasoning'] || message_data['thinking']
          candidate.is_a?(String) ? candidate : nil
        end

        def parse_thinking_signature(message_data)
          candidate = message_data['reasoning_signature'] || message_data['signature']
          candidate.is_a?(String) ? candidate : nil
        end

        def parse_think_tags(content, thinking_text)
          return [content, thinking_text, 0] unless split_think_tags? && thinking_text.nil?
          return [content, nil, 0] unless content.is_a?(String) && !content.empty?

          ThinkTags.split(content)
        end

        # Annotation indices count from the start of the content the server
        # sent, before the think block was removed.
        def offset_citations(citations, offset)
          return citations if offset.zero?

          citations.map do |citation|
            next citation unless citation.start_index && citation.end_index

            start_index = citation.start_index - offset
            end_index = citation.end_index - offset if start_index >= 0
            Citation.new(**citation.to_h, start_index: end_index && start_index, end_index:)
          end
        end

        def split_think_tags?
          @config&.split_think_tags
        end

        def parse_raw_reasoning(_message_data)
          nil
        end

        def parse_content_and_thinking(content)
          return [content, nil] unless content.is_a?(Array)

          text = parse_text_from_blocks(content)
          thinking = parse_thinking_from_blocks(content)

          [text.empty? ? nil : text, thinking.empty? ? nil : thinking]
        end

        def parse_text_from_blocks(blocks)
          blocks.filter_map do |block|
            block['text'] if block['type'] == 'text' && block['text'].is_a?(String)
          end.join
        end

        def parse_thinking_from_blocks(blocks)
          blocks.filter_map do |block|
            next unless block['type'] == 'thinking'

            parse_thinking_text_from_block(block)
          end.join
        end

        def parse_thinking_text_from_block(block)
          thinking_block = block['thinking']
          return thinking_block if thinking_block.is_a?(String)

          if thinking_block.is_a?(Array)
            return thinking_block.filter_map { |item| item['text'] if item['type'] == 'text' }.join
          end

          block['text'] if block['text'].is_a?(String)
        end
      end
    end
  end
end
