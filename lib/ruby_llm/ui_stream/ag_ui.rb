# frozen_string_literal: true

require 'securerandom'
require 'stringio'

module RubyLLM
  class UIStream
    # The AG-UI event protocol, which CopilotKit and the AG-UI clients
    # read. A run is one RUN_STARTED and one RUN_FINISHED, with a text
    # message for each model response and a tool call for each call. The
    # questions the chat waits on end the run as interrupts, and the next
    # run resumes them.
    class AGUI # :nodoc:
      HEADERS = {
        'content-type' => 'text/event-stream',
        'cache-control' => 'no-cache',
        'x-accel-buffering' => 'no'
      }.freeze
      APPROVAL_SCHEMA = {
        type: 'object',
        properties: { approved: { type: 'boolean' }, reason: { type: 'string' } },
        required: ['approved']
      }.freeze
      SERVER_TOOL = { 'ag-ui:tool-execution' => 'server' }.freeze
      MEDIA = { 'image' => 'image', 'audio' => 'audio', 'video' => 'video' }.freeze

      class << self
        def parse(body)
          raise ArgumentError, 'The request is not an AG-UI run.' unless body['threadId'] && body['runId']

          run = { format: :ag_ui, strict: true, thread_id: body['threadId'].to_s, run_id: body['runId'].to_s }
          resume = Array(body['resume'])
          return Input.new(answers: resume.map { |entry| resumed(entry) }, **run) unless resume.empty?

          last = Array(body['messages']).last
          return Input.new(**run) unless last.is_a?(Hash) && last['role'] == 'user'

          Input.new(**user_message(last['content']), **run)
        end

        def messages(messages, _questions = nil, **)
          messages.each_with_index.flat_map do |record, index|
            message = record.respond_to?(:to_llm) ? record.to_llm : record
            next [] if message.compaction?

            id = record.respond_to?(:id) && record.id ? record.id.to_s : "message-#{index}"
            message_hashes(id, message)
          end
        end

        def interrupt(question)
          if question.approval?
            { id: question.id, reason: 'tool_call', toolCallId: question.recorded_call.id,
              message: approval_message(question), responseSchema: APPROVAL_SCHEMA, metadata: SERVER_TOOL }
          else
            { id: question.id, reason: 'input_required', message: question.message,
              toolCallId: question.recorded_call.id,
              responseSchema: question.to_h.dig('params', 'requestedSchema'),
              metadata: ({ url: question.url } if question.url?) }.compact
          end
        end

        private

        # The front end never saw a call made from code, so the message
        # carries its arguments.
        def approval_message(question)
          call = question.tool_call
          question.nested? ? "Approve #{call.name}(#{JSON.generate(call.arguments)})?" : "Approve #{call.name}?"
        end

        def resumed(entry)
          raise ArgumentError, 'Each resumed interrupt is an object with an interruptId.' unless entry.is_a?(Hash)

          id = entry['interruptId'].to_s
          entry['status'] == 'cancelled' ? [id, :cancel] : [id, :resolve, entry['payload']]
        end

        def user_message(value)
          text, files = content(value)
          { message: (text unless text.empty? && files.empty?), attachments: files }
        end

        def content(value)
          return [value.to_s, []] unless value.is_a?(Array)

          text = value.filter_map { |part| part['text'] if part['type'] == 'text' }.join("\n")
          files = value.reject { |part| part['type'] == 'text' }.map { |part| attachment(part) }
          [text, files]
        end

        def attachment(part)
          source = part['source'].to_h
          raise ArgumentError, 'Files must arrive as data sources.' unless source['type'] == 'data'

          Attachment.new(StringIO.new(source['value'].to_s.unpack1('m')),
                         filename: part.dig('metadata', 'filename') || 'file', mime_type: source['mimeType'])
        end

        def message_hashes(id, message)
          case message.role
          when :user then [{ id:, role: 'user', content: user_content(message) }]
          when :assistant then assistant_hashes(id, message)
          when :tool then [{ id:, role: 'tool', toolCallId: message.tool_call_id, content: message.content.to_s }]
          else []
          end
        end

        def user_content(message)
          files = message.attachments.reject(&:provider_file?)
          return message.content.to_s if files.empty?

          text = message.content.to_s.empty? ? [] : [{ type: 'text', text: message.content.to_s }]
          text + files.map { |file| file_part(file) }
        end

        def file_part(file)
          source = file.url? ? { type: 'url', value: file.url_or_data_uri } : { type: 'data', value: file.encoded }
          { type: MEDIA.fetch(file.type.to_s, 'document'), source: source.merge(mimeType: file.mime_type),
            metadata: { filename: file.filename } }
        end

        def assistant_hashes(id, message)
          thinking = message.thinking&.text.to_s
          calls = message.tool_calls.map { |call| tool_call(call) }
          reasoning = thinking.empty? ? [] : [{ id: "#{id}-reasoning", role: 'reasoning', content: thinking }]
          return reasoning if message.content.to_s.empty? && calls.empty?

          reasoning + [{ id:, role: 'assistant', content: (message.content.to_s unless message.content.to_s.empty?),
                         toolCalls: (calls if calls.any?) }.compact]
        end

        def tool_call(call)
          { id: call.id, type: 'function', function: { name: call.name, arguments: JSON.generate(call.arguments) } }
        end
      end

      def initialize(input)
        @thread_id = input&.thread_id || SecureRandom.uuid
        @run_id = input&.run_id || SecureRandom.uuid
        @tokens = []
        @streamed = []
      end

      def headers = HEADERS.dup

      def frame(event) = "data: #{JSON.generate(event)}\n\n"

      def done = nil

      def start = [{ type: 'RUN_STARTED', threadId: @thread_id, runId: @run_id }]

      def continue(_messages); end

      def text(delta) = delta_events(:text, delta)

      def thinking(delta) = delta_events(:reasoning, delta)

      def reply(message)
        @last = message
        @tokens << message.tokens
        events = unstreamed(message)
        parent = @step || SecureRandom.uuid
        @step = nil
        @streamed = []
        events + close_part + sources(message) + message.tool_calls.flat_map { |call| tool_call_events(call, parent) }
      end

      def tool_result(message, **)
        [{ type: 'TOOL_CALL_RESULT', messageId: SecureRandom.uuid, toolCallId: message.tool_call_id,
           content: message.content.to_s, role: 'tool' }]
      end

      def retry(messages)
        @step = nil
        @streamed = []
        close_part + [{ type: 'MESSAGES_SNAPSHOT', messages: self.class.messages(messages) }]
      end

      def finish(questions, messages)
        return close_part + [finished({ type: 'success' })] if questions.empty?

        interrupts = questions.map { |question| self.class.interrupt(question) }
        close_part + [{ type: 'MESSAGES_SNAPSHOT', messages: self.class.messages(messages) },
                      finished({ type: 'interrupt', interrupts: })]
      end

      def cancelled = close_part + [finished({ type: 'cancelled' })]

      def error(text) = [{ type: 'RUN_ERROR', message: text }]

      private

      def finished(outcome)
        { type: 'RUN_FINISHED', threadId: @thread_id, runId: @run_id, outcome:, usage: }.compact
      end

      def unstreamed(message)
        { reasoning: message.thinking&.text, text: message.content }.flat_map do |kind, whole|
          @streamed.include?(kind) || !whole.is_a?(String) || whole.empty? ? [] : delta_events(kind, whole)
        end
      end

      def delta_events(kind, delta)
        @streamed << kind
        events = []
        unless @open&.first == kind
          events.concat(close_part)
          @open = [kind, SecureRandom.uuid]
          @step = @open.last if kind == :text
          events.concat(opening(kind, @open.last))
        end
        events << { type: kind == :text ? 'TEXT_MESSAGE_CONTENT' : 'REASONING_MESSAGE_CONTENT',
                    messageId: @open.last, delta: }
      end

      def opening(kind, id)
        return [{ type: 'TEXT_MESSAGE_START', messageId: id, role: 'assistant' }] if kind == :text

        [{ type: 'REASONING_START', messageId: id },
         { type: 'REASONING_MESSAGE_START', messageId: id, role: 'reasoning' }]
      end

      def close_part
        return [] unless @open

        kind, id = @open
        @open = nil
        return [{ type: 'TEXT_MESSAGE_END', messageId: id }] if kind == :text

        [{ type: 'REASONING_MESSAGE_END', messageId: id }, { type: 'REASONING_END', messageId: id }]
      end

      def sources(message)
        cited = message.citations.select(&:url).map { |citation| { url: citation.url, title: citation.title }.compact }
        found = message.web_sources.map { |source| { url: source.url, title: source.title }.compact }
        urls = (cited + found).uniq { |source| source[:url] }
        urls.any? ? [{ type: 'CUSTOM', name: 'sources', value: urls }] : []
      end

      def tool_call_events(call, parent)
        [{ type: 'TOOL_CALL_START', toolCallId: call.id, toolCallName: call.name, parentMessageId: parent },
         { type: 'TOOL_CALL_ARGS', toolCallId: call.id, delta: JSON.generate(call.arguments) },
         { type: 'TOOL_CALL_END', toolCallId: call.id }]
      end

      def usage
        return unless @last

        tokens = Tokens.aggregate(@tokens)
        entry = { model: @last.model_id, inputTokens: tokens.input, outputTokens: tokens.output,
                  reasoningTokens: tokens.thinking, cachedInputTokens: tokens.cache_read,
                  cacheWriteInputTokens: tokens.cache_write }.compact
        [entry] if entry.any?
      end
    end
  end
end
