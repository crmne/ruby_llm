# frozen_string_literal: true

require 'stringio'

module RubyLLM
  class UIStream
    # The UI message stream of the Vercel AI SDK, which its +useChat+ hook
    # reads. A reply is one assistant message, with a step for each model
    # response. Approvals use the stream's own approval parts. A question a
    # tool asks goes out as a dynamic tool call named +question+, which the
    # front end answers with +addToolOutput+.
    class AISDK # :nodoc:
      HEADERS = {
        'content-type' => 'text/event-stream',
        'cache-control' => 'no-cache',
        'x-accel-buffering' => 'no',
        'x-vercel-ai-ui-message-stream' => 'v1'
      }.freeze
      QUESTION = 'question'
      FINISH_REASONS = { nil => 'stop', stop: 'stop', max_tokens: 'length', tool_calls: 'tool-calls',
                         content_filter: 'content-filter' }.freeze
      DATA_URL = /\Adata:(?<type>[^;,]*)(?:;(?!base64,)[^;,]*)*(?<base64>;base64)?,(?<data>.*)\z/m

      class << self
        def parse(body)
          last = body['message'] || Array(body['messages']).last
          raise ArgumentError, 'The request has no messages.' unless last.is_a?(Hash)

          parts = Array(last['parts'])
          raise ArgumentError, 'Each part of a message must be an object.' unless parts.all?(Hash)

          case last['role']
          when 'user' then user_input(parts)
          when 'assistant' then Input.new(format: :ai_sdk, answers: parts.filter_map { |part| answer(part) })
          else raise ArgumentError, "The request ends with a #{last['role'].inspect} message."
          end
        end

        def messages(messages, questions, denied:)
          pairs = messages.map { |message| [message, plain(message)] }.reject { |_, message| message.compaction? }
          results = results_by_call(pairs.map(&:last))
          calls = { results:, denied: denied.call(results.keys).to_set,
                    approvals: questions.select(&:approval?).to_h { |question| [question.tool_call.id, question] } }
          turns = pairs.each_with_index.with_object([]) do |((record, message), index), list|
            add_message(list, id_of(record, index), message, calls)
          end
          add_questions(turns, questions.reject(&:tool_call_approval?), index: pairs.size)
        end

        def plain(message)
          message.respond_to?(:to_llm) ? message.to_llm : message
        end

        def results_by_call(messages)
          messages.select(&:tool_result?).to_h { |message| [message.tool_call_id, message] }
        end

        def add_questions(turns, questions, index:)
          return turns if questions.empty?

          unless turns.dig(-1, :role) == 'assistant'
            turns << { id: unused_id(turns, index), role: 'assistant', parts: [] }
          end
          turns.last[:parts].concat(questions.map { |question| question_part(question) })
          turns
        end

        def unused_id(turns, index)
          ids = turns.map { |turn| turn[:id] }
          index += 1 while ids.include?("message-#{index}")
          "message-#{index}"
        end

        def add_message(turns, id, message, calls)
          case message.role
          when :user then turns << { id:, role: 'user', parts: user_parts(message) }
          when :assistant
            turns << { id:, role: 'assistant', parts: [] } unless turns.dig(-1, :role) == 'assistant'
            turns.last[:parts].concat(step_parts(message, calls))
          end
        end

        def output(content)
          parsed = JSON.parse(content.to_s)
          parsed.is_a?(Hash) || parsed.is_a?(Array) ? parsed : content
        rescue JSON::ParserError
          content
        end

        def question_input(question)
          { message: question.message, url: question.url, toolCallId: question.tool_call.id,
            toolName: question.tool_call.name,
            fields: question.fields.map { |field| field.to_h.compact } }.compact
        end

        def user_input(parts)
          text = parts.filter_map { |part| part['text'] if part['type'] == 'text' }.join("\n")
          files = parts.select { |part| part['type'] == 'file' }.map { |part| attachment(part) }
          Input.new(format: :ai_sdk, message: (text unless text.empty? && files.empty?), attachments: files)
        end

        def attachment(part)
          match = DATA_URL.match(part['url'].to_s)
          raise ArgumentError, 'Files must arrive as data: URLs.' unless match

          data = match[:base64] ? match[:data].unpack1('m0') : URI.decode_uri_component(match[:data])
          type = part['mediaType'] || match[:type]
          Attachment.new(StringIO.new(data), filename: part['filename'] || 'file', mime_type: type)
        end

        def answer(part)
          approval = part['approval']
          if part['state'] == 'approval-responded' && approval.is_a?(Hash)
            [approval['id'], decided(approval['approved']), approval['reason']]
          elsif part['type'] == 'dynamic-tool' && part['toolName'] == QUESTION
            question_output(part)
          end
        end

        def decided(approved)
          return approved ? :approve : :deny if [true, false].include?(approved)

          raise ArgumentError, 'An approval takes approved: true or false.'
        end

        def question_output(part)
          case part['state']
          when 'output-available' then [part['toolCallId'], :answer, part['output']]
          when 'output-error' then [part['toolCallId'], :decline, part['errorText']]
          end
        end

        def id_of(message, index)
          message.respond_to?(:id) && message.id ? message.id.to_s : "message-#{index}"
        end

        def user_parts(message)
          parts = message.content.to_s.empty? ? [] : [{ type: 'text', text: message.content }]
          parts + file_parts(message.attachments)
        end

        def file_parts(files)
          files.reject(&:provider_file?).map do |file|
            { type: 'file', mediaType: file.mime_type, url: file.url_or_data_uri, filename: file.filename }.compact
          end
        end

        def step_parts(message, calls)
          parts = [{ type: 'step-start' }]
          parts << { type: 'reasoning', text: message.thinking.text, state: 'done' } if message.thinking&.text
          parts << { type: 'text', text: message.content, state: 'done' } unless message.content.to_s.empty?
          parts.concat(sources(message))
          parts.concat(file_parts(message.attachments))
          parts + message.tool_calls.map { |call| tool_part(call, calls) }
        end

        def tool_part(call, calls)
          part = { type: "tool-#{call.name}", toolCallId: call.id, input: call.arguments }
          result = calls[:results][call.id]
          approval = calls[:approvals][call.id]
          return result_part(part, call, result, calls[:denied]) if result
          return part.merge(state: 'approval-requested', approval: { id: approval.id }) if approval

          part.merge(state: 'input-available')
        end

        def result_part(part, call, result, denied)
          if denied.include?(call.id)
            return part.merge(state: 'output-denied', approval: { id: call.id, approved: false })
          end

          part.merge(state: 'output-available', output: output(result.content))
        end

        def question_part(question)
          if question.approval?
            call = question.tool_call
            return { type: "tool-#{call.name}", toolCallId: call.id, input: call.arguments,
                     state: 'approval-requested', approval: { id: question.id } }
          end

          { type: 'dynamic-tool', toolName: QUESTION, toolCallId: question.id, state: 'input-available',
            input: question_input(question) }
        end

        def sources(message)
          urls = message.citations.filter_map { |citation| [citation.url, citation.title] if citation.url }
          urls += message.web_sources.map { |source| [source.url, source.title] }
          urls.uniq(&:first).each_with_index.map do |(url, title), index|
            { type: 'source-url', sourceId: "source-#{index}", url:, title: }.compact
          end
        end
      end

      def initialize(input)
        @input = input
        @parts = 0
        @sources = 0
        @tokens = []
        @streamed = []
        @called = []
      end

      def headers = HEADERS.dup

      def frame(event) = "data: #{JSON.generate(event)}\n\n"

      def done = "data: [DONE]\n\n"

      def start = [{ type: 'start' }]

      # Notes the calls the page's last message holds. A queued message that
      # joins the turn later does not start a new message on the page.
      def continue(messages)
        @continued_calls = messages.reverse_each.take_while { |message| message.role != :user }
                                   .flat_map { |message| message.tool_calls.keys }
      end

      def text(delta) = delta_events(:text, delta)

      def thinking(delta) = delta_events(:reasoning, delta)

      def reply(message)
        @last = message
        @tokens << message.tokens
        events = step_events + unstreamed(message) + close_part + source_events(message)
        events.concat(self.class.file_parts(message.attachments))
        events.concat(message.tool_calls.flat_map { |call| tool_call_events(call) })
        @called.concat(message.tool_calls.keys)
        @step = :answered
        @streamed = []
        events
      end

      def tool_result(message, messages:, denied:)
        missing_call_events(message.tool_call_id, messages) << result_event(message, denied)
      end

      def retry(_messages)
        @open = nil
        @streamed = []
        [{ type: 'reset-step' }]
      end

      def finish(questions, _messages)
        events = close_part + settled_program_calls(questions)
        events << { type: 'finish-step' } if @step
        events.concat(questions.flat_map { |question| question_events(question) })
        events << { type: 'finish', finishReason: finish_reason(questions), messageMetadata: metadata }.compact
      end

      def cancelled
        close_part + [{ type: 'abort' }]
      end

      def error(text)
        [{ type: 'error', errorText: text }]
      end

      private

      # +useChat+ keeps the reply to each message the person sends as a new
      # message, and fails on a result whose call is not in it.
      def missing_call_events(id, messages)
        return [] if @called.include?(id) || continued_calls(messages).include?(id)

        call = messages.find { |message| message.tool_calls.key?(id) }.tool_calls[id]
        events = step_events + tool_call_events(call)
        @step = :answered
        events
      end

      def continued_calls(messages)
        return [] if @input&.message

        @continued_calls || continue(messages)
      end

      def result_event(message, denied)
        id = message.tool_call_id
        return { type: 'tool-output-denied', toolCallId: id } if denied && !@input&.approved?(id)
        return { type: 'tool-output-error', toolCallId: id, errorText: message.content.to_s } if denied

        { type: 'tool-output-available', toolCallId: id, output: self.class.output(message.content) }
      end

      def unstreamed(message)
        { reasoning: message.thinking&.text, text: message.content }.flat_map do |kind, whole|
          @streamed.include?(kind) || !whole.is_a?(String) || whole.empty? ? [] : delta_events(kind, whole)
        end
      end

      def delta_events(kind, delta)
        @streamed << kind
        events = step_events
        unless @open&.first == kind
          events.concat(close_part)
          @parts += 1
          @open = [kind, "#{kind}-#{@parts}"]
          events << { type: "#{kind}-start", id: @open.last }
        end
        events << { type: "#{kind}-delta", id: @open.last, delta: }
      end

      def step_events
        return [] if @step == :open

        events = close_part
        events << { type: 'finish-step' } if @step == :answered
        @step = :open
        events << { type: 'start-step' }
      end

      def close_part
        return [] unless @open

        kind, id = @open
        @open = nil
        [{ type: "#{kind}-end", id: }]
      end

      def source_events(message)
        self.class.sources(message).map do |source|
          @sources += 1
          source.merge(sourceId: "source-#{@sources}")
        end
      end

      def tool_call_events(call)
        [{ type: 'tool-input-start', toolCallId: call.id, toolName: call.name },
         { type: 'tool-input-available', toolCallId: call.id, toolName: call.name, input: call.arguments }]
      end

      def question_events(question)
        if question.approval?
          [*(tool_call_events(question.tool_call) if question.nested?),
           { type: 'tool-approval-request', approvalId: question.id, toolCallId: question.tool_call.id }]
        else
          { type: 'tool-input-available', toolCallId: question.id, toolName: QUESTION, dynamic: true,
            input: self.class.question_input(question) }
        end
      end

      # A call a program made has no result message: its result went to the
      # program. The page still shows it waiting, so this ends it.
      def settled_program_calls(questions)
        return [] unless @input

        decided = @input.decided.reject { |id, _| !id.include?('/') || questions.any? { |question| question.id == id } }
        decided.map do |id, approved|
          if approved
            { type: 'tool-output-available', toolCallId: id,
              output: nil }
          else
            { type: 'tool-output-denied', toolCallId: id }
          end
        end
      end

      def finish_reason(questions)
        return 'tool-calls' if questions.any?
        return 'other' unless @last

        FINISH_REASONS.fetch(@last.finish_reason, 'other')
      end

      def metadata
        return unless @last

        tokens = Tokens.aggregate(@tokens)
        usage = { inputTokens: tokens.input, outputTokens: tokens.output, reasoningTokens: tokens.thinking,
                  cachedInputTokens: tokens.cache_read, cacheWriteInputTokens: tokens.cache_write }.compact
        { model: @last.model_id, usage: (usage unless usage.empty?) }.compact
      end
    end
  end
end
