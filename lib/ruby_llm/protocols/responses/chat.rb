# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Responses
      # Chat methods of the OpenAI Responses API
      module Chat
        def native_tool_namespace?(_namespace) = true

        # Tool search loads a deferred function declared outside any
        # namespace as a namespace named after the function, and the model
        # calls it under that namespace.
        def searched_tool_namespace?(call, tools) # :nodoc:
          function = tools[call.name.to_sym]
          return false if function.nil? || function.namespace || call.namespace != call.name.to_s

          tools.each_value.none? { |tool| tool.namespace == call.namespace }
        end

        def completion_url
          'responses'
        end

        def wire_parameters
          super.merge('reasoning' => :thinking, 'reasoning.effort' => :thinking,
                      'max_output_tokens' => :max_output_tokens)
        end

        OPENAI_INLINE_FILE_LIMIT = 50 * 1024 * 1024
        PROMPT_CACHE_OPTIONS = %i[key ttl mode retention].freeze
        ENCRYPTED_REASONING = 'reasoning.encrypted_content'

        module_function

        # rubocop:disable-next Metrics/PerceivedComplexity
        def render_payload(messages, tools:, temperature:, model:, stream: false, max_output_tokens: nil, schema: nil,
                           thinking: nil, citations: false, caching: nil, tool_prefs: nil)
          warn_unsupported_citations(model) if citations && !model.supports?(:citations)
          @computer_driver = RubyLLM::Computer.from_tools(tools)
          tool_prefs ||= {}
          # store: false leaves the provider holding no state, so reasoning has
          # to ride back in the response.
          payload = {
            model: model.id,
            input: render_input(messages, caching:),
            instructions: render_instructions(messages, caching:),
            stream: stream,
            store: false
          }.compact
          payload[:include] = [ENCRYPTED_REASONING] if encrypted_reasoning_on_request?

          payload[:temperature] = temperature unless temperature.nil?
          payload[:max_output_tokens] = max_output_tokens unless max_output_tokens.nil?

          if tools.any?
            payload[:tools] = render_tools(tools, background: background_tool_calls?)
            payload[:input] = namespace_searched_calls(payload[:input], tools)
            unless tool_prefs[:choice].nil?
              Protocol::ToolNamespaces.validate_tool_choice(tools, tool_prefs[:choice])
              payload[:tool_choice] = build_tool_choice(tool_prefs[:choice], tools)
            end
            payload[:parallel_tool_calls] = tool_prefs[:calls] == :many unless tool_prefs[:calls].nil?
          end

          payload[:text] = { format: schema_format(schema) } if schema

          effort = resolve_effort(thinking)
          payload[:reasoning] = { effort: effort } if effort
          payload[:reasoning] = (payload[:reasoning] || {}).merge(summary: 'auto') if thinking&.display == :summarized
          payload.merge!(prompt_cache_params(caching)) if caching

          payload
        end

        def parse_completion_body(data, raw:)
          raise_failed_response(data) if data['error']
          raise Error.new('The provider reported a failed response', response: raw) if data['status'] == 'failed'

          output = data['output'] || []
          content = parse_output_text(output)
          server_tool_calls = parse_server_tool_items(output)

          finish_reason = parse_finish_reason(data)

          Message.new(
            role: :assistant,
            content: content,
            citations: parse_citations(data, output, content),
            thinking: Thinking.build(
              text: parse_reasoning_summary(output),
              signature: parse_reasoning_signature(output)
            ),
            tool_calls: parse_pending_tool_calls(output, response: raw, finish_reason: finish_reason),
            server_tool_calls: server_tool_calls,
            raw_content: keep_raw_output?(output, server_tool_calls) ? output : nil,
            phase: parse_phase(output),
            model: data['model'],
            raw: raw,
            finish_reason: finish_reason,
            content_filters: ChatCompletions::ContentFilters.parse_content_filters(data),
            **parse_completion_usage(data)
          )
        end

        def parse_completion_usage(data)
          parse_usage(data['usage'] || {}).merge(server_tool_use: parse_server_tool_use(data))
        end

        # context_management is an OpenAI parameter that only OpenAI's own
        # endpoints serve; the other services on this wire format reject it.
        COMPACTION_PROVIDERS = %w[openai azure].freeze

        # OpenAI names the threshold compact_threshold and takes the entries
        # as a flat array, where Anthropic nests a trigger object under
        # context_management.edits.
        def apply_compaction(payload, compaction)
          return super unless COMPACTION_PROVIDERS.include?(@provider.slug)

          entry = { type: 'compaction' }
          entry[:compact_threshold] = compaction[:at] if compaction[:at]
          payload.merge(context_management: [entry])
        end

        NATIVE_CALL_ITEM_TYPES = %w[computer_call apply_patch_call].freeze
        CLIENT_CALL_ITEM_TYPES = ['function_call', *NATIVE_CALL_ITEM_TYPES].freeze
        CLIENT_OUTPUT_ITEM_TYPES = (%w[message reasoning] + CLIENT_CALL_ITEM_TYPES).freeze
        TOOL_SEARCH_ITEM_TYPES = %w[tool_search_call tool_search_output].freeze

        PORTABLE_OUTPUT_ITEM_TYPES = (%w[message function_call computer_call] + TOOL_SEARCH_ITEM_TYPES).freeze

        # A message carries one thinking signature and one phase, so output
        # with more reasoning items or phases than that only replays whole
        # from its raw items.
        def keep_raw_output?(output, server_tool_calls)
          @continuing_turn || server_tool_calls.any? || Shell.local_shell_output?(output) ||
            output.any? { |item| raw_only_call?(item) } ||
            output.count { |item| item['type'] == 'reasoning' } > 1 || message_phases(output).uniq.size > 1
        end

        # A function call made by a program the model wrote, rather than by
        # the model itself. Its output has to name the same caller for the
        # program to resume.
        def program_call?(item)
          return false unless item['type'] == 'function_call'

          caller = item['caller']
          caller.is_a?(Hash) && caller['type'] != 'direct'
        end

        def parse_phase(output)
          message_phases(output).compact.last
        end

        # Structured output lives in the final_answer items, and a turn is
        # read whole only when none of its items carries a phase, as in
        # OpenAI's SDKs. Commentary, unphased text beside a final answer,
        # and phases OpenAI adds later are not the answer. A turn whose
        # items carry different phases keeps them in raw_content; otherwise
        # its one phase tells.
        def parse_answer_text(message)
          output = message.raw_content
          if output.is_a?(Array) && message_phases(output).any?
            parse_output_text(output.select { |item| item['phase'] == 'final_answer' }) || ''
          elsif !message.phase.nil? && message.phase != 'final_answer'
            ''
          end
        end

        def message_phases(output)
          output.select { |item| item['type'] == 'message' }.map { |item| item['phase'] }
        end

        def namespaced_call?(item)
          item['type'] == 'function_call' && !item['namespace'].nil?
        end

        def portable_raw_content(message)
          items = message.raw_content
          return unless items.is_a?(Array)
          return unless items.any? { |item| model_independent_call?(item) }

          kept = items.reject { |item| item['type'] == 'reasoning' }
          kept if kept.all? { |item| PORTABLE_OUTPUT_ITEM_TYPES.include?(item['type']) }
        end

        def raw_only_call?(item)
          namespaced_call?(item) || program_call?(item) || NATIVE_CALL_ITEM_TYPES.include?(item['type'])
        end

        def computer_call?(item)
          item['type'] == 'computer_call'
        end

        def model_independent_call?(item)
          TOOL_SEARCH_ITEM_TYPES.include?(item['type']) || namespaced_call?(item) || computer_call?(item)
        end

        # Output items beyond text, reasoning, and local calls record
        # provider-executed tool steps (web_search_call, code_interpreter_call,
        # and whatever OpenAI ships next). They are kept raw and replayed.
        def parse_server_tool_items(output)
          answered = Shell.answered_shell_calls(output)
          steps = output.reject do |item|
            CLIENT_OUTPUT_ITEM_TYPES.include?(item['type']) || Shell.local_shell_call?(item, answered)
          end
          steps.map do |item|
            ServerToolCall.new(
              type: item['type'],
              name: item['name'],
              id: item['id'],
              input: item['action'] || item['arguments'] || item['code'],
              result: server_tool_result(item),
              raw: item
            )
          end
        end

        # Result payloads differ by item type; compaction items carry an
        # opaque encrypted_content instead of a readable result, and a web
        # search keeps the sources it found in its action.
        SERVER_TOOL_RESULT_KEYS = %w[result results outputs output encrypted_content].freeze

        def server_tool_result(item)
          key = SERVER_TOOL_RESULT_KEYS.find { |candidate| item[candidate] }
          return item[key] if key

          action = item['action']
          action['sources'] if action.is_a?(Hash)
        end

        # Only what a search returned. The address in an open_page or
        # find_in_page action is the model's own choice and need not be a
        # result, so text the model read could steer it there.
        def parse_web_sources(message)
          searches = message.server_tool_calls.select { |call| call.type == 'web_search_call' }
          searches.flat_map { |call| Array(call.raw.dig('action', 'sources')) }.filter_map do |source|
            WebSource.new(url: source['url'], title: source['title']) if source['url']
          end
        end

        def parse_citations(data, output, content = nil, streamed_parts: {})
          citations = parse_output_citations(output, content, streamed_parts)
          citations.any? ? citations : parse_root_citations(data)
        end

        def parse_output_citations(output, content, streamed_parts)
          offset = 0
          seen_message = false
          output.each_with_index.flat_map do |message, output_index|
            next [] unless text_message?(message)

            offset += MESSAGE_SEPARATOR.length if seen_message
            seen_message = true
            Array(message['content']).each_with_index.flat_map do |part, content_index|
              key = MESSAGE_TEXT_KEYS[part['type']]
              next [] unless key

              if (part_state = streamed_parts[[output_index, content_index]])
                offset, length, markers = part_state
              else
                text, markers = CitationMarkers.strip(part[key].to_s)
                length = text.length
              end
              citations = offset_citations(parse_annotations(part['annotations'], nil), offset, content, markers)
              offset += length
              citations
            end
          end
        end

        def parse_annotations(annotations, content)
          Array(annotations).filter_map do |annotation|
            case annotation['type']
            when 'file_citation', 'container_file_citation'
              parse_file_citation(annotation, content)
            else
              super([normalize_annotation(annotation)], content).first
            end
          end
        end

        def parse_file_citation(annotation, content)
          start_index = annotation['start_index']
          end_index = annotation['end_index']

          Citation.new(
            source_id: annotation['file_id'],
            title: annotation['filename'],
            source_index: annotation['index'],
            text: annotated_text(content, start_index, end_index),
            start_index: start_index,
            end_index: end_index
          )
        end

        def offset_citations(citations, offset, content, markers = CitationMarkers.new)
          citations.map do |citation|
            start_index = citation.start_index && (markers.shift(citation.start_index) + offset)
            end_index = citation.end_index && (markers.shift(citation.end_index) + offset)

            Citation.new(citation.to_h.merge(
                           start_index: start_index,
                           end_index: end_index,
                           text: annotated_text(content, start_index, end_index)
                         ))
          end
        end

        def normalize_annotation(annotation)
          return annotation if annotation.key?('url_citation') || annotation['type'] != 'url_citation'

          { 'url_citation' => annotation }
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
                "Responses prompt caching accepts :key, :ttl, and :mode, got #{format_cache_option_keys(unsupported)}"
        end

        def cache_option_names = PROMPT_CACHE_OPTIONS

        def format_cache_option_keys(keys)
          keys.map { |key| ":#{key}" }.join(', ')
        end

        def parse_usage(usage)
          details = usage['input_tokens_details'] || usage['prompt_tokens_details'] || {}
          cached = details['cached_tokens']
          cache_writes = details['cache_write_tokens']
          input = usage['input_tokens']

          {
            input_tokens: input && [input.to_i - cached.to_i - cache_writes.to_i, 0].max,
            output_tokens: usage['output_tokens'],
            cache_read_tokens: cached,
            cache_write_tokens: cache_writes,
            thinking_tokens: usage.dig('output_tokens_details', 'reasoning_tokens')
          }
        end

        # Searches are billed by tool_usage, not by the web_search_call items
        # in the output, which can each run several.
        def parse_server_tool_use(response)
          response['tool_usage'].to_h.filter_map do |tool, usage|
            ["#{tool}_requests", usage['num_requests']] if usage['num_requests']
          end.to_h
        end

        def schema_format(schema)
          {
            type: 'json_schema',
            name: schema[:name],
            schema: schema[:schema],
            strict: schema_strict(schema)
          }
        end

        # The +instructions+ parameter is a plain string and cannot carry a
        # breakpoint marker or a file. When any system message needs one, every
        # system message rides along as an input item, so their order holds.
        def render_instructions(messages, caching: nil)
          system = messages.select { |msg| msg.role == :system }
          return if system.empty? || system_input_items?(system, caching:)

          system.map { |msg| msg.content.to_s }.join("\n\n")
        end

        def render_input(messages, caching: nil)
          system, conversation = messages.partition { |msg| msg.role == :system }
          system_items = if system_input_items?(system, caching:)
                           system.flat_map { |msg| [render_item(msg, caching:)].flatten(1) }
                         else
                           []
                         end

          system_items + with_callers(render_conversation(conversation, caching:))
        end

        # Each function_call_output names the caller of the call it answers,
        # copied from the replayed call, as the API requires.
        def with_callers(input)
          callers = {}
          input.map do |item|
            case wire_value(item, :type)
            when 'function_call' then remember_caller(callers, item)
            when 'function_call_output' then answer_caller(callers, item)
            else item
            end
          end
        end

        def remember_caller(callers, item)
          caller = wire_value(item, :caller)
          callers[wire_value(item, :call_id)] = caller if caller
          item
        end

        def answer_caller(callers, item)
          caller = callers[wire_value(item, :call_id)]
          caller && !wire_value(item, :caller) ? item.merge(caller:) : item
        end

        # Replayed items keep the String keys they were parsed with.
        def wire_value(item, key)
          item.fetch(key) { item[key.to_s] }
        end

        def render_conversation(messages, caching: nil)
          background = background_results(messages)
          ids = background.map(&:provider_call_id)
          native = native_calls(messages)
          messages.each_with_object([]) do |message, input|
            raw = message.raw_content
            if raw.is_a?(Hash) && raw['object'] == 'response.compaction'
              input.replace(raw.fetch('output'))
            elsif background.none? { |result| result.equal?(message) }
              input.concat(render_turn(message, messages, native:, background: ids, caching:))
            end
          end
        end

        def render_turn(message, messages, native:, background:, caching:)
          result = render_native_result(message, messages, native)
          return result if result

          items = [render_item(message, caching:)].flatten(1)
          if message.role == :assistant && items.any? { |item| wire_value(item, :type) == 'computer_call' }
            native[:answered] ||= messages.filter_map(&:tool_call_id).to_set
            items = paired_computer_calls(items, answered_computer_call_ids(message, native[:answered]))
          end
          background_calls(items, background)
        end

        # Provider IDs can repeat across turns. Only this turn's local calls
        # with results can supply the screenshot required for replay.
        def answered_computer_call_ids(message, answered)
          message.tool_calls.each_value.filter_map do |call|
            call.provider_call_id if computer_action?(call) && answered.include?(call.id)
          end
        end

        def paired_computer_calls(items, ids)
          reasoning_groups(items).flat_map do |group|
            kept = group.reject do |item|
              wire_value(item, :type) == 'computer_call' && !ids.include?(wire_value(item, :call_id))
            end
            next [] if kept.size < group.size && kept.all? { |item| wire_value(item, :type) == 'reasoning' }

            kept
          end
        end

        # Consecutive reasoning items can belong to several calls, up to
        # the next block of reasoning.
        def reasoning_groups(items)
          items.slice_when do |previous, item|
            wire_value(item, :type) == 'reasoning' && wire_value(previous, :type) != 'reasoning'
          end
        end

        # The results that say a background call runs, which the API takes
        # no output for. Where it can't take results later, they replay as
        # ordinary results.
        def background_results(messages)
          background_tool_calls? ? messages.select(&:background?) : []
        end

        # A background call has no result until it finishes, which the API
        # accepts only for a call it marked as async.
        def background_calls(items, background)
          return items if background.empty?

          items.map do |item|
            call_id = item[:call_id] || item['call_id']
            next item unless (item[:type] || item['type']) == 'function_call' && background.include?(call_id)

            item.merge((item.key?('type') ? 'async' : :async) => true)
          end
        end

        def native_calls(messages)
          { computer: computer_members(messages), batches: ComputerUse.batches(messages),
            shell: shell_calls(messages), patch: patch_calls(messages) }
        end

        # Results of the calls a native tool asked the application to run
        # answer in that tool's own output item.
        def render_native_result(message, messages, native)
          batch = native[:batches][message.tool_call_id]
          return [ComputerUse.render_result(batch, message)] if batch
          return render_computer_result(message, messages) if native[:computer].include?(message.tool_call_id)

          shell = shell_call_id(message, native[:shell])
          return render_shell_result(message, messages, native[:shell][shell]) if shell

          [render_patch_result(message)] if native[:patch].key?(message.provider_call_id)
        end

        def system_input_items?(messages, caching: nil)
          messages.any? { |msg| system_input_item?(msg, caching:) }
        end

        def system_input_item?(msg, caching: nil)
          msg.role == :system && ((caching != false && msg.cache_until_here?) || msg.attachments.any?)
        end

        def render_item(msg, caching: nil)
          case msg.role
          when :system
            item = { role: 'system', content: render_content(msg.content, msg.attachments) }
            caching != false && msg.cache_until_here? ? inject_cache_breakpoint(item) : item
          when :tool
            render_tool_items(msg)
          when :assistant
            render_assistant_items(msg)
          else
            item = { role: 'user', content: render_content(msg.content, msg.attachments) }
            caching != false && msg.cache_until_here? ? inject_cache_breakpoint(item) : item
          end
        end

        def inject_cache_breakpoint(item)
          parts = cache_breakpoint_parts(item[:content])
          return item unless parts&.last.is_a?(Hash)

          parts[-1] = parts.last.merge(prompt_cache_breakpoint: { mode: 'explicit' })
          item.merge(content: parts)
        end

        def cache_breakpoint_parts(content)
          case content
          when Array then content.dup
          when String then [{ type: 'input_text', text: content }] unless content.empty?
          end
        end

        # Function call outputs are text-only on the wire, so tool attachments
        # ride a user item spliced in right after the result.
        def render_tool_items(msg)
          return msg.raw_content if msg.raw_content

          items = [{
            type: 'function_call_output',
            call_id: msg.provider_call_id,
            output: render_content(msg.content)
          }]

          if msg.attachments.any?
            items << render_attachment_item("Attachments from tool call #{msg.provider_call_id}:", msg.attachments)
          end

          items
        end

        def render_attachment_item(label, attachments)
          parts = [{ type: 'input_text', text: label }]
          parts.concat(render_content(nil, attachments))
          { role: 'user', content: parts }
        end

        # Assistant output is text-only on the wire, so the attachments of a
        # replayed assistant turn ride a user item spliced in after it.
        def render_assistant_items(msg)
          # Turns that used server tools replay their output items verbatim,
          # reasoning and tool results included, as stateless chaining expects.
          return replayed_output(msg) if msg.raw_content

          items = []
          items << render_reasoning_item(msg.thinking) if own_signature(msg)
          items << render_output_item(msg) unless empty_content?(msg.content)
          items.concat(render_function_call_items(msg.tool_calls)) if msg.tool_call?
          items << render_attachment_item('Attachments from the assistant:', msg.attachments) if msg.attachments.any?
          items
        end

        def render_reasoning_item(thinking)
          {
            type: 'reasoning',
            summary: thinking.text ? [{ type: 'summary_text', text: thinking.text }] : [],
            encrypted_content: thinking.signature
          }
        end

        def replayed_output(msg)
          Protocol::ReplayedArguments.blank(msg.raw_content, msg,
                                            id: %w[call_id id], arguments: 'arguments', empty: '{}')
        end

        def render_function_call_items(tool_calls)
          tool_calls.map do |tc|
            next ComputerUse.render_call(tc) if ComputerUse.call?(tc)

            {
              type: 'function_call',
              call_id: tc.provider_call_id,
              name: tc.name,
              namespace: tc.namespace,
              arguments: JSON.generate(tc.arguments)
            }.compact
          end
        end

        def render_output_item(msg)
          { role: 'assistant', content: [{ type: 'output_text', text: msg.content }], phase: msg.phase }.compact
        end

        def empty_content?(content)
          content.nil? || content.strip.empty?
        end

        MESSAGE_TEXT_KEYS = { 'output_text' => 'text', 'refusal' => 'refusal' }.freeze
        MESSAGE_SEPARATOR = "\n\n"

        def parse_output_text(output)
          texts = text_messages(output).map do |message|
            Array(message['content']).filter_map do |part|
              key = MESSAGE_TEXT_KEYS[part['type']]
              CitationMarkers.strip(part[key]).first if key && part[key]
            end.join
          end

          texts.empty? ? nil : texts.join(MESSAGE_SEPARATOR)
        end

        def text_messages(output)
          output.select { |item| text_message?(item) }
        end

        def text_message?(item)
          item['type'] == 'message' && Array(item['content']).any? { |part| MESSAGE_TEXT_KEYS.key?(part['type']) }
        end

        FINISH_REASONS = {
          'completed' => :stop, 'function_call' => :tool_calls,
          'max_output_tokens' => :max_tokens, 'content_filter' => :content_filter, 'pause_turn' => :pause_turn
        }.freeze

        def finish_reasons = FINISH_REASONS

        def parse_finish_reason(data)
          normalize_finish_reason(data.dig('incomplete_details', 'reason') || parse_completed_reason(data))
        end

        def parse_completed_reason(data)
          return unless data['status'] == 'completed'

          output = Array(data['output'])
          calls = output.any? { |item| CLIENT_CALL_ITEM_TYPES.include?(item['type']) } ||
                  Shell.local_shell_output?(output)
          return 'function_call' if calls

          program_paused?(output) ? 'pause_turn' : 'completed'
        end

        # A program can finish without the model's answer, which then comes
        # from a request that continues the turn, unless the response asks
        # the application to approve a call first.
        def program_paused?(output)
          types = output.map { |item| item['type'] }
          types.include?('program_output') && !types.intersect?(%w[message mcp_approval_request])
        end

        def parse_function_calls(output, response: nil, finish_reason: nil)
          calls = output.select { |item| item['type'] == 'function_call' }
          return nil if calls.empty?

          ToolCall.index(calls.map do |item|
            parse_function_call(item, **ToolCall.parse_arguments(item['arguments'], response:, finish_reason:))
          end, by: :provider_call_id)
        end

        def parse_function_call(item, **arguments)
          if item['namespace'] == 'computer' && item['name'] == 'actions'
            raise Error, 'A function call cannot invoke the native computer tool'
          end

          ToolCall.new(provider_call_id: item['call_id'], name: item['name'], namespace: item['namespace'], **arguments)
        end

        def parse_computer_call(item, finish_reason:)
          return unless finish_reason == :tool_calls && item['status'] == 'completed'

          id = item['call_id']
          raise Error, 'A computer call requires a call_id' unless id.is_a?(String) && !id.empty?

          checks = item.fetch('pending_safety_checks', [])
          raise Error, 'Invalid computer safety checks' unless checks.is_a?(Array)

          # When provider(OpenAI) requests a function call, it tells us which function to
          # execute by providing its name and, optionally, its namespace.
          # For computer calls, provider(OpenAI) only tells us what actions to perform,
          # such as clicking or typing, without providing a name or namespace.
          # Since RubyLLM uses these fields to identify which tool to execute,
          # we chose to use 'computer' as the namespace and 'actions' as the name
          # to distinguish computer calls from ordinary function calls.
          ToolCall.new(
            provider_call_id: id,
            namespace: 'computer',
            name: 'actions',
            arguments: { 'actions' => item['actions'], 'pending_safety_checks' => checks }
          )
        end

        def parse_reasoning_summary(output)
          texts = output.select { |item| item['type'] == 'reasoning' }.flat_map do |item|
            Array(item['summary']).filter_map { |part| part['text'] }
          end

          texts.empty? ? nil : texts.join("\n\n")
        end

        def parse_reasoning_signature(output)
          output.find { |item| item['type'] == 'reasoning' }&.dig('encrypted_content')
        end

        def provider_file_references?
          true
        end

        def default_large_file_upload_threshold
          OPENAI_INLINE_FILE_LIMIT
        end

        def provider_file_attachable?(attachment)
          attachment.pdf? || attachment.document?
        end

        def provider_file_upload_options(_attachment)
          { purpose: 'user_data' }
        end
      end
    end
  end
end
