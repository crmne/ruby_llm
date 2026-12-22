# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Anthropic
      # Chat methods for the Anthropic API implementation
      module Chat
        FINISH_REASONS = {
          'end_turn' => :stop, 'stop_sequence' => :stop, 'max_tokens' => :max_tokens,
          'model_context_window_exceeded' => :max_tokens, 'tool_use' => :tool_calls, 'refusal' => :content_filter,
          'schema_enforcement_failed' => :schema_enforcement_failed
        }.freeze
        SCHEMA_ENFORCEMENT_FAILED = 'schema_enforcement_failed'

        ANTHROPIC_INLINE_REQUEST_LIMIT = 24 * 1024 * 1024
        CACHE_CONTROL_TYPE = 'ephemeral'
        PROMPT_CACHE_OPTIONS = %i[ttl].freeze
        BETA_HEADER = 'anthropic-beta'
        COMPACTION_BETA = 'compact-2026-01-12'
        COMPACTION_EDIT_TYPE = 'compact_20260112'
        COUNT_TOKENS_KEYS = %i[model messages system tools tool_choice thinking].freeze
        THINKING_BLOCK_TYPES = %w[thinking redacted_thinking].freeze
        PORTABLE_BLOCK_TYPES = %w[text tool_use].freeze
        PLAIN_BLOCK_TYPES = (PORTABLE_BLOCK_TYPES + THINKING_BLOCK_TYPES).freeze
        CONTAINER = 'container'

        UNSUPPORTED_PARAMETER_MESSAGE = /\A(?<path>[a-z_]+(?:\.\w+)*): /
        PARAMETERS = {
          'temperature' => :temperature, 'thinking' => :thinking, 'output_config.effort' => :thinking
        }.freeze
        REQUEST_FIELDS = %w[model messages system max_tokens tools tool_choice output_config].freeze

        # Claude starts the message with the path of the field it rejected.
        # Fields RubyLLM builds the request from are never reported, since
        # leaving them out cannot make the request valid.
        def parse_unsupported_parameter(response)
          path = parse_error(response).to_s[UNSUPPORTED_PARAMETER_MESSAGE, :path]
          return unless path
          return path if PARAMETERS.key?(path)

          field = path.split('.').first
          return field if PARAMETERS.key?(field)

          path unless REQUEST_FIELDS.include?(field)
        end

        def wire_parameters = PARAMETERS

        module_function

        def finish_reasons = FINISH_REASONS

        def native_tool_namespace?(namespace) = Tools::CLIENT_TOOLSETS.key?(namespace)

        def normalize_finish_reason(reason)
          return nil if reason.nil?

          finish_reasons.fetch(reason.to_s) { reason.to_s.downcase.to_sym }
        end

        def completion_url
          'v1/messages'
        end

        def render_payload(messages, tools:, temperature:, model:, stream: false, max_output_tokens: nil,
                           schema: nil, thinking: nil, citations: false, caching: nil, tool_prefs: nil)
          warn_unsupported_citations(model) if citations && !model.supports?(:citations)
          tool_prefs ||= {}
          system_messages, chat_messages = separate_messages(messages)
          system_content = build_system_content(system_messages, caching:)

          build_base_payload(chat_messages, model, stream, thinking, citations: citations, caching:,
                                                                     max_output_tokens:).tap do |payload|
            add_optional_fields(payload, system_content:, tools:, tool_prefs:, temperature:, schema:)
            payload[:cache_control] = prompt_cache_control(caching) if caching
            container = continued_container(chat_messages)
            payload[:container] = container if container
          end
        end

        # A turn that paused, for a server tool or for the results of the
        # tool calls its code made, continues in the container it ran in.
        # The API rejects a continuation of paused code without it.
        def continued_container(messages)
          index = messages.rindex { |message| message.role == :assistant }
          return unless index && messages[index].raw_content.is_a?(Array)

          later = messages.drop(index + 1)
          return unless later.empty? || later.any?(&:tool_result?)

          messages[index].raw_content.reverse.find { |block| container_block?(block) }&.dig('id')
        end

        def own_block?(block)
          THINKING_BLOCK_TYPES.include?(block['type']) || container_block?(block)
        end

        def container_block?(block)
          block.is_a?(Hash) && block['type'] == CONTAINER
        end

        # The response names its container beside the content, and RubyLLM
        # keeps it with the blocks it replays so the continuation finds it.
        def with_container(blocks, container)
          return blocks unless container

          blocks + [container.merge('type' => CONTAINER)]
        end

        def count_tokens_url
          'v1/messages/count_tokens'
        end

        def render_count_tokens_payload(messages, tools:, model:, tool_prefs: nil, thinking: nil, schema: nil,
                                        citations: false, caching: nil)
          payload = render_payload(messages, tools:, tool_prefs:, temperature: nil, model:, schema:, thinking:,
                                             citations:, caching:)
          payload = apply_code_tools(payload, tool_prefs[:code]) if tool_prefs&.dig(:code)
          Tools.apply_tool_search(payload).slice(*COUNT_TOKENS_KEYS)
        end

        def parse_count_tokens_response(response)
          response.body['input_tokens']
        end

        def warn_unsupported_citations(model)
          RubyLLM.logger.warn(
            "#{model.id} does not support citations according to the model registry. " \
            'with_citations may have no effect.'
          )
        end

        def separate_messages(messages)
          messages.partition { |msg| msg.role == :system }
        end

        def build_system_content(system_messages, caching: nil)
          # Anthropic's `system` parameter accepts an array of text content blocks
          # (each optionally with cache_control); each :system message becomes its
          # own block in the resulting array.
          system_messages.flat_map do |msg|
            blocks = Media.render_content(msg.content, msg.attachments).dup
            cache_boundary?(msg, caching:) ? inject_cache_control(blocks, caching:, ttl: msg.cache_ttl) : blocks
          end
        end

        def build_base_payload(chat_messages, model, stream, thinking, citations: false, caching: nil,
                               max_output_tokens: nil)
          payload = {
            model: model.id,
            messages: render_messages(chat_messages, thinking:, citations:, caching:),
            stream: stream,
            max_tokens: max_output_tokens || model.max_output_tokens || DEFAULT_MAX_OUTPUT_TOKENS
          }

          add_thinking_fields(payload, thinking, model)
          bind_thinking(payload, model)

          payload
        end

        # The binding goes on every request, not only once thinking appears
        # in the history: a thinking setting that changes mid-conversation
        # invalidates the prompt cache.
        def bind_thinking(payload, model)
          return unless thinking_block_binding? && BlockBinding.binds?(model.id)

          bound = BlockBinding.apply(payload[:thinking])
          payload[:thinking] = bound if bound
        end

        # Hosts that don't take the binding's beta override this.
        def thinking_block_binding?
          true
        end

        # The protocol answers this for its host. Where results can't come
        # later, a running call replays as an ordinary result.
        def background_tool_calls?
          true
        end

        def render_messages(messages, thinking: nil, citations: false, caching: nil)
          rendered = []
          tool_result_blocks = []
          calls = {}

          messages.each do |msg|
            calls.merge!(msg.tool_calls.to_h)
            if msg.tool_result?
              tool_result_blocks << Tools.render_tool_result_block(msg, citations:, tool_call: calls[msg.tool_call_id],
                                                                        background: background_tool_calls?)
              inject_cache_control(tool_result_blocks, caching:, ttl: msg.cache_ttl) if cache_boundary?(msg, caching:)
              next
            end

            unless tool_result_blocks.empty?
              rendered << { role: 'user', content: tool_result_blocks }
              tool_result_blocks = []
            end

            formatted = render_message(msg, thinking:, citations:, caching:)
            rendered << formatted unless formatted[:content].empty?
          end

          rendered << { role: 'user', content: tool_result_blocks } unless tool_result_blocks.empty?
          results_before_text(rendered)
        end

        # The result of a background call can arrive after the person's
        # next messages, and the API reads consecutive user messages as one,
        # whose tool results must come first.
        def results_before_text(rendered)
          rendered.each_with_object([]) do |message, merged|
            run = late_result?(message) ? user_run(merged) : 0
            if run.positive?
              earlier = merged.pop(run).flat_map { |previous| previous[:content] }
              merged << message.merge(content: message[:content] + earlier)
            else
              merged << message
            end
          end
        end

        def user_run(merged)
          merged.reverse_each.take_while { |previous| previous[:role] == 'user' }.length
        end

        def late_result?(message)
          message[:role] == 'user' && tool_results?(message)
        end

        def tool_results?(message)
          message[:content].is_a?(Array) && message[:content].any? { |block| block[:type] == 'tool_result' }
        end

        def add_optional_fields(payload, system_content:, tools:, tool_prefs:, temperature:, schema: nil)
          if tools.any?
            payload[:tools] = Tools.render_tools(tools)
            unless tool_prefs[:choice].nil? && tool_prefs[:calls].nil?
              Protocol::ToolNamespaces.validate_tool_choice(tools, tool_prefs[:choice])
              payload[:tool_choice] = Tools.build_tool_choice(tool_prefs)
            end
          end
          payload[:system] = system_content unless system_content.empty?
          payload[:temperature] = temperature unless temperature.nil?
          payload[:output_config] = payload.fetch(:output_config, {}).merge(build_output_config(schema)) if schema
        end

        def apply_end_user(payload, identifier)
          Support::Utils.deep_merge(payload, { metadata: { user_id: identifier } })
        end

        # Anthropic compacts through a context_management edit. Omitting the
        # trigger leaves the API on its own default threshold; the API
        # rejects an explicit one below its minimum, so RubyLLM passes the
        # value through rather than second-guessing it.
        def apply_compaction(payload, compaction)
          Support::Utils.deep_merge(payload, { context_management: { edits: [compaction_edit(compaction)] } })
        end

        def compaction_edit(compaction)
          edit = { type: COMPACTION_EDIT_TYPE }
          edit[:trigger] = { type: 'input_tokens', value: compaction[:at] } if compaction[:at]
          edit[:instructions] = compaction[:instructions] if compaction[:instructions]
          edit[:pause_after_compaction] = true if compaction[:pause_after]
          edit
        end

        def apply_compaction_headers(headers, _compaction)
          add_beta(headers, COMPACTION_BETA)
        end

        def apply_binding_beta(headers, payload)
          return headers unless payload[:thinking]&.key?(:block_binding)

          add_beta(headers, BlockBinding::BETA)
        end

        # The Files API is still a beta, so a request that references an
        # uploaded file has to carry its beta header too.
        def apply_files_beta(headers, payload)
          return headers unless provider_file_source?(payload)

          add_beta(headers, Files::BETA_HEADER)
        end

        def apply_mcp_beta(headers)
          add_beta(headers, Anthropic::MCP_BETA)
        end

        def provider_file_source?(payload)
          blocks = Array(payload[:messages]).flat_map { |message| Array(block_value(message, :content)) }
          blocks.concat(Array(payload[:system]))
          file_source?(blocks)
        end

        def file_source?(blocks)
          blocks.any? do |block|
            next false unless block.is_a?(Hash)

            source = block_value(block, :source)
            (source.is_a?(Hash) && block_value(source, :type) == 'file') ||
              file_source?(Array(block_value(block, :content)))
          end
        end

        # A before_request hook can add blocks parsed from JSON.
        def block_value(block, key)
          block.fetch(key) { block[key.to_s] }
        end

        # Anthropic takes several betas as one comma-separated header, so an
        # added beta joins whatever a server tool or with_headers already set.
        def join_betas(existing, beta)
          [existing, beta].flat_map { |betas| betas.to_s.split(',') }.map(&:strip).reject(&:empty?).uniq.join(',')
        end

        def add_beta(headers, beta)
          headers = canonical_beta_headers(headers)
          headers.merge(BETA_HEADER => join_betas(headers[BETA_HEADER], beta))
        end

        # HTTP header names ignore case but Hash keys do not, so every
        # spelling a caller used folds into BETA_HEADER before a beta joins it.
        def canonical_beta_headers(headers)
          names = headers.keys.select { |name| name.to_s.casecmp?(BETA_HEADER) }
          return headers if names.empty?

          betas = headers.values_at(*names).reduce { |joined, beta| join_betas(joined, beta) }
          headers.except(*names).merge(BETA_HEADER => betas)
        end

        def provider_file_references?
          true
        end

        def default_large_file_upload_threshold
          ANTHROPIC_INLINE_REQUEST_LIMIT
        end

        def provider_file_attachable?(attachment)
          attachment.image? || attachment.pdf? || attachment.text?
        end

        def build_output_config(schema)
          normalized = RubyLLM::Support::Utils.deep_dup(schema[:schema])
          normalized.delete(:strict)
          normalized.delete('strict')
          { format: { type: 'json_schema', schema: normalized } }
        end

        def parse_completion_body(data, raw:)
          content_blocks = without_unenforced_calls(data['content'] || [], data['stop_reason'])

          text_content, citations = parse_text_and_citations(content_blocks)
          thinking_content = parse_thinking_content(content_blocks)
          thinking_signature = parse_thinking_signature(content_blocks)
          tool_use_blocks = Tools.find_tool_uses(content_blocks)
          server_tool_calls = parse_server_tool_calls(content_blocks)

          build_message(data, content: text_content, citations:, thinking: thinking_content,
                              thinking_signature:, tool_use_blocks:, server_tool_calls:,
                              raw_content: keep_raw_content(content_blocks, data['container']), raw:)
        end

        # A response that never matched its schema can keep the strict tool
        # calls made before the one that failed, and Claude says to run none.
        def without_unenforced_calls(blocks, stop_reason)
          return blocks unless stop_reason == SCHEMA_ENFORCEMENT_FAILED

          blocks.reject { |block| block.is_a?(Hash) && block['type'] == 'tool_use' }
        end

        def keep_raw_content(blocks, container)
          with_container(blocks, container) if @continuing_turn || native_order?(blocks)
        end

        def native_order?(blocks)
          blocks.any? { |block| native_block?(block) } || interleaved_thinking?(blocks)
        end

        # Claude takes a thinking block back only in the position it wrote it
        # in, and a progress update sits between the tool calls of one turn.
        def interleaved_thinking?(blocks)
          blocks.drop_while { |block| thinking_block?(block) }.any? { |block| thinking_block?(block) }
        end

        def thinking_block?(block)
          block.is_a?(Hash) && THINKING_BLOCK_TYPES.include?((block['type'] || block[:type]).to_s)
        end

        # The API requires every block that is not text, thinking, or a
        # function tool_use back as it sent it, such as the tool list it
        # recorded for an MCP server, including types it ships later.
        def native_block?(block)
          type = block['type']
          (type && !PLAIN_BLOCK_TYPES.include?(type)) || Tools.programmatic_tool_use?(block)
        end

        def server_tool_block?(block)
          type = block['type'].to_s
          type == 'server_tool_use' || type == 'mcp_tool_use' || type == 'compaction' ||
            type.end_with?('_tool_result')
        end

        def parse_server_tool_calls(blocks)
          blocks.select { |block| server_tool_block?(block) }.map do |block|
            ServerToolCall.new(
              type: block['type'],
              name: block['name'],
              id: block['id'] || block['tool_use_id'],
              input: block['input'],
              result: block['content'],
              raw: block
            )
          end
        end

        # A failed search holds one error object instead of a list of results.
        def parse_web_sources(message)
          blocks = message.server_tool_calls.select { |call| call.type == 'web_search_tool_result' }
          blocks.flat_map { |call| call.result.is_a?(Array) ? call.result : [] }.filter_map do |result|
            WebSource.new(url: result['url'], title: result['title']) if result['type'] == 'web_search_result'
          end
        end

        # A turn that ran server tools holds its structured output in the
        # last text block; earlier ones are what Claude wrote around a call.
        def parse_answer_text(message)
          blocks = message.raw_content
          return unless blocks.is_a?(Array) && blocks.any? { |block| block.is_a?(Hash) && server_tool_block?(block) }

          blocks.reverse.find { |block| block.is_a?(Hash) && block['type'] == 'text' }&.fetch('text', nil)
        end

        def parse_text_and_citations(blocks)
          text = +''
          citations = []

          blocks.each do |block|
            next unless block['type'] == 'text'

            block_text = block['text'].to_s
            Array(block['citations']).each do |citation|
              citations << parse_citation(citation, text: block_text,
                                                    start_index: text.length,
                                                    end_index: text.length + block_text.length)
            end
            text << block_text
          end

          [text, citations]
        end

        def parse_citation(data, text: nil, start_index: nil, end_index: nil)
          end_page = data['end_page_number']

          Citation.new(
            url: citation_url(data),
            title: data['document_title'] || data['title'],
            cited_text: data['cited_text'],
            text: text,
            start_index: start_index,
            end_index: end_index,
            source_id: data['source'],
            source_index: data['document_index'] || data['search_result_index'],
            start_page: data['start_page_number'],
            end_page: end_page && (end_page - 1)
          )
        end

        # Search result citations carry the developer-provided source string.
        def citation_url(data)
          url = data['url'] || data['source']
          url if url&.match?(%r{\Ahttps?://}i)
        end

        # An empty thinking text is a real block whose display was omitted;
        # collapsing it to nil would replay the signature as redacted data.
        def parse_thinking_content(blocks)
          thinking_blocks = blocks.select { |c| c['type'] == 'thinking' }
          return nil if thinking_blocks.empty?

          thinking_blocks.map { |c| c['thinking'] || c['text'] }.join
        end

        def parse_thinking_signature(blocks)
          thinking_block = blocks.find { |c| c['type'] == 'thinking' } ||
                           blocks.find { |c| c['type'] == 'redacted_thinking' }
          thinking_block&.dig('signature') || thinking_block&.dig('data')
        end

        def parse_thinking_blocks(blocks)
          thinking = blocks.select { |block| THINKING_BLOCK_TYPES.include?(block['type']) }
          { 'anthropic' => thinking } unless thinking.empty?
        end

        def build_message(data, content:, citations:, thinking:, thinking_signature:, tool_use_blocks:, raw:,
                          server_tool_calls: [], raw_content: nil)
          usage = aggregate_usage(data['usage'])

          Message.new(
            role: :assistant,
            content: content,
            citations: citations,
            thinking: Thinking.build(text: thinking, signature: thinking_signature),
            raw_reasoning: parse_thinking_blocks(data['content'] || []),
            tool_calls: Tools.parse_tool_calls(tool_use_blocks),
            server_tool_calls: server_tool_calls,
            raw_content: raw_content,
            input_tokens: usage['input_tokens'],
            output_tokens: usage['output_tokens'],
            cache_read_tokens: parse_cache_read_tokens(data),
            cache_write_tokens: parse_cache_write_tokens(data),
            cache_write_tokens_by_ttl: parse_cache_write_by_ttl(data),
            thinking_tokens: usage_thinking_tokens(usage),
            server_tool_use: usage['server_tool_use'],
            finish_reason: normalize_finish_reason(data['stop_reason']),
            model: parse_response_model_id(data),
            raw: raw
          )
        end

        def parse_response_model_id(data)
          data['model']
        end

        # Stored thinking blocks replay whether or not this request asks for
        # thinking: Claude emits them on its own and requires them back on
        # tool-use turns.
        def render_message(msg, citations: false, caching: nil, **)
          if msg.role == :assistant && msg.raw_content
            render_raw_assistant_message(msg, caching:)
          elsif msg.tool_call?
            render_tool_call_with_thinking(msg, caching:)
          elsif msg.tool_result?
            Tools.render_tool_result(msg, citations:)
          else
            render_basic_message_with_thinking(msg, citations: citations, caching:)
          end
        end

        def portable_raw_content(message)
          blocks = message.raw_content
          return unless blocks.is_a?(Array) && blocks.any? { |block| Tools.tool_search_block?(block) }

          kept = blocks.reject { |block| own_block?(block) }
          kept if kept.all? { |block| PORTABLE_BLOCK_TYPES.include?(block['type']) || Tools.tool_search_block?(block) }
        end

        # Turns that used server tools, or whose thinking sits between other
        # blocks, replay their provider-shaped blocks verbatim: the API
        # requires the tool_use/result blocks, their citations, and each
        # thinking block's position back exactly as returned.
        def render_raw_assistant_message(msg, caching: nil)
          blocks = msg.raw_content.reject { |block| container_block?(block) }
          blocks = Protocol::ReplayedArguments.blank(blocks, msg, id: 'id', arguments: 'input', empty: {})
          inject_cache_control(blocks, caching:, ttl: msg.cache_ttl) if cache_boundary?(msg, caching:)

          { role: 'assistant', content: blocks }
        end

        def render_basic_message_with_thinking(msg, citations: false, caching: nil)
          content_blocks = msg.role == :assistant ? render_thinking_blocks(msg) : []

          append_formatted_content(content_blocks, msg, citations: citations)
          inject_cache_control(content_blocks, caching:, ttl: msg.cache_ttl) if cache_boundary?(msg, caching:)

          {
            role: convert_role(msg.role),
            content: content_blocks
          }
        end

        def render_tool_call_with_thinking(msg, caching: nil)
          content_blocks = prepend_thinking_blocks([], msg)
          append_formatted_content(content_blocks, msg) unless msg.content.nil? || msg.content.empty?

          msg.tool_calls.each do |tool_call|
            content_blocks << {
              type: 'tool_use',
              id: tool_call.provider_call_id,
              name: tool_call.name,
              input: tool_call.arguments,
              toolset_name: tool_call.namespace
            }.compact
          end
          inject_cache_control(content_blocks, caching:, ttl: msg.cache_ttl) if cache_boundary?(msg, caching:)

          {
            role: 'assistant',
            content: content_blocks
          }
        end

        def prepend_thinking_blocks(content_blocks, msg)
          content_blocks.unshift(*render_thinking_blocks(msg))

          content_blocks
        end

        def render_thinking_blocks(msg)
          blocks = msg.raw_reasoning['anthropic'] if msg.raw_reasoning.is_a?(Hash)
          return Support::Utils.deep_dup(blocks) if blocks

          [build_thinking_block(msg)].compact
        end

        # Claude takes a thinking block back only with the signature it issued.
        def build_thinking_block(msg)
          signature = own_signature(msg) if msg.thinking
          return unless signature

          text = msg.thinking.text
          text ? { type: 'thinking', thinking: text, signature: } : { type: 'redacted_thinking', data: signature }
        end

        def append_formatted_content(content_blocks, msg, citations: false)
          content_blocks.concat(Media.render_content(replayed_text(msg), msg.attachments, citations: citations))
        end

        # A turn can hold blank text, which Claude writes but refuses to take back.
        def replayed_text(msg)
          msg.content unless msg.content.to_s.strip.empty? && msg.role == :assistant
        end

        def cache_boundary?(message, caching: nil)
          caching != false && message.cache_until_here?
        end

        # A thinking block takes no cache marker and is cached with the
        # content before the next one.
        def inject_cache_control(blocks, caching: nil, ttl: nil)
          index = blocks.rindex { |block| !thinking_block?(block) }
          last = blocks[index] if index
          return blocks unless last.is_a?(Hash)
          return blocks if last[:cache_control] || last['cache_control']

          blocks[index] = last.merge(cache_control: prompt_cache_control(caching, ttl:))
          blocks
        end

        def prompt_cache_control(caching = nil, ttl: nil)
          options = prompt_cache_options(caching)
          ttl ||= options[:ttl]

          { type: CACHE_CONTROL_TYPE }.tap do |control|
            control[:ttl] = Protocol::CacheLifetime.render(ttl) if ttl
          end
        end

        def prompt_cache_options(caching)
          options = caching.to_h.transform_keys(&:to_sym)
          unsupported = options.keys - PROMPT_CACHE_OPTIONS
          return options if unsupported.empty?

          raise ArgumentError,
                "Anthropic prompt caching accepts :ttl, got #{format_cache_option_keys(unsupported)}"
        end

        def cache_option_names = PROMPT_CACHE_OPTIONS

        def format_cache_option_keys(keys)
          keys.map { |key| ":#{key}" }.join(', ')
        end

        def convert_role(role)
          case role
          when :tool, :user then 'user'
          else 'assistant'
          end
        end

        def add_thinking_fields(payload, thinking, model)
          thinking_payload = build_thinking_payload(thinking, model, payload[:max_tokens])
          return unless thinking_payload

          payload[:thinking] = thinking_payload[:thinking] if thinking_payload[:thinking]
          return unless thinking_payload[:output_config]

          payload[:output_config] = payload.fetch(:output_config, {}).merge(thinking_payload[:output_config])
        end

        def build_thinking_payload(thinking, model, max_tokens)
          return nil unless thinking&.enabled?

          return { thinking: { type: thinking_off_type(model) } } if thinking.enabled == false

          effort = resolve_effort(thinking)
          return nil if effort == 'none'

          payload = {}
          mode = thinking_mode(thinking, model, effort, max_tokens)
          payload[:thinking] = mode if mode
          payload[:output_config] = { effort: effort } if effort
          payload
        end

        # Effort alone never turns thinking on; Claude needs a thinking block.
        # Generations that take a budget get one sized from the effort with
        # the levels Bedrock publishes. Generations without a budget option
        # think adaptively, and so does a bare switch, except on generations
        # that only take a budget, which get the smallest one.
        def thinking_mode(thinking, model, effort, max_tokens)
          return toggle_mode(model) if thinking.enabled == true

          budget = thinking.budget || effort_budget(effort, model, max_tokens)
          mode = if budget
                   { type: 'enabled', budget_tokens: budget }
                 elsif adaptive_thinking?(thinking, effort, model)
                   { type: 'adaptive' }
                 end
          mode[:display] = thinking.display.to_s if mode && thinking.display
          mode
        end

        EFFORT_BUDGETS = { 'low' => 1024, 'medium' => 40_000, 'high' => 63_999 }.freeze

        def toggle_mode(model)
          budget = model.reasoning_option(:budget_tokens)
          return { type: 'adaptive' } unless budget && !model.reasoning_option(:effort)

          { type: 'enabled', budget_tokens: [budget[:min].to_i, EFFORT_BUDGETS['low']].max }
        end

        def adaptive_thinking?(thinking, effort, model)
          return true if thinking.display
          return false unless effort

          model.reasoning_option(:effort) && !model.reasoning_option(:budget_tokens)
        end

        def effort_budget(effort, model, max_tokens)
          return nil unless effort && model.reasoning_option(:budget_tokens)

          budget = EFFORT_BUDGETS.fetch(effort, EFFORT_BUDGETS['high'])
          minimum = [model.reasoning_option(:budget_tokens)[:min].to_i, 1].max
          budget.clamp(minimum, [max_tokens - 1, minimum].max)
        end

        def thinking_off_type(model)
          between_tools_off?(model.id) ? 'between_tools' : 'disabled'
        end

        def between_tools_off?(model_id)
          @provider.class.respond_to?(:between_tools_off?) && @provider.class.between_tools_off?(model_id)
        end

        def resolve_effort(thinking)
          effort = thinking.effort.to_s
          effort.empty? ? nil : effort
        end
      end
    end
  end
end
