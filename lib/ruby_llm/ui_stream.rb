# frozen_string_literal: true

module RubyLLM
  # Streams a chat's reply to a JavaScript front end, in the event format
  # its chat library reads. A UIStream is a Rack body: hand it to Rack or a
  # Rails controller with its #headers, and the reply streams as the model
  # writes it.
  #
  #   input = RubyLLM::UIStream.parse(request.body, format: :ai_sdk)
  #   stream = RubyLLM::UIStream.new(chat, input:)
  #   [200, stream.headers, stream]
  #
  # +format:+ names the front end's protocol. <tt>:ai_sdk</tt> is the UI
  # message stream that the Vercel AI SDK's +useChat+ reads, and
  # <tt>:ag_ui</tt> is the AG-UI event protocol that CopilotKit and the
  # AG-UI clients read.
  #
  # Given the Input the front end sent, the stream records the person's
  # decisions on the chat's pending questions, sends their message with
  # Chat#ask, or continues the chat with Chat#complete when there is no
  # message. Give a block to run the chat yourself. It receives the block
  # each chunk goes to:
  #
  #   RubyLLM::UIStream.new(chat, format: :ai_sdk) do |stream|
  #     chat.ask("Summarize the ticket", &stream)
  #   end
  #
  # The stream carries the reply's text and thinking as they arrive, its
  # tool calls and their results, its sources, the questions the chat
  # waits on when it stops, and how it finished, with its token usage. A
  # front end that disconnects cancels the chat with Chat#cancel, so the
  # reply keeps the text the person saw.
  #
  # An error ends the stream with an error event and is raised again. The
  # event carries the message of a RubyLLM::Error, or of an answer the
  # chat can't take, and a generic message for any other error, so the
  # front end never shows the internals of your app.
  class UIStream
    GENERIC_ERROR = 'An error occurred.' # :nodoc:
    BUSY = 'Another request is answering this chat. Reload the page to see its reply.' # :nodoc:

    class << self
      # Returns the Input a front end sent in +body+, a JSON String, an IO
      # such as <tt>request.body</tt>, or a parsed Hash, in the protocol
      # +format:+ names. Raises ArgumentError for a body the protocol
      # does not describe.
      #
      #   input = RubyLLM::UIStream.parse(request.body, format: :ai_sdk)
      #   input.message # => "What's the weather in Berlin?"
      #
      def parse(body, format:)
        protocol(format).parse(read(body))
      end

      # Returns the messages of +chat+ as the front end's library keeps
      # them, ready for JSON, so a page that reloads shows the conversation
      # and the questions it waits on.
      #
      #   render json: RubyLLM::UIStream.messages(@chat, format: :ai_sdk)
      #
      def messages(chat, format:)
        denied = conversation(chat).method(:denied_tool_call_ids)
        protocol(format).messages(chat.messages.to_a, chat.pending_questions, denied:)
      end

      def conversation(chat) # :nodoc:
        chat = chat.chat if chat.is_a?(Agent)
        chat.respond_to?(:to_llm) ? chat.to_llm : chat
      end

      def protocol(format) # :nodoc:
        { ai_sdk: AISDK, ag_ui: AGUI }.fetch(format.to_s.to_sym) do
          raise ArgumentError, "Unknown UI stream format #{format.inspect}. Use :ai_sdk or :ag_ui."
        end
      end

      private

      def read(body)
        return body if body.is_a?(Hash)

        parsed = JSON.parse(body.respond_to?(:read) ? body.read : body.to_s)
        raise ArgumentError, 'The request body is not a JSON object.' unless parsed.is_a?(Hash)

        parsed
      rescue JSON::ParserError
        raise ArgumentError, 'The request body is not JSON.'
      end
    end

    # Returns a stream of the reply of +chat+, in the protocol +format:+
    # names, or the protocol of +input:+. Without a block, the stream
    # answers +input+ as the class description says. Raises ArgumentError
    # without either.
    def initialize(chat, format: nil, input: nil, &run)
      raise ArgumentError, 'Pass input: or a block that runs the chat.' unless input || run

      @chat = chat
      @input = input
      @run = run
      @encoder = self.class.protocol(format || input.format).new(input)
      @lock = Mutex.new
    end

    # Returns the HTTP headers the response needs, such as its content
    # type, and those that keep middleware and proxies from buffering it.
    def headers
      # Rack's ETag middleware can read the whole body of a response without one.
      @encoder.headers.merge('etag' => %("#{SecureRandom.uuid}"))
    end

    # Runs the chat and yields each event as a String, as a Rack body does.
    # Without a block, returns an Enumerator and runs nothing yet.
    def each(&write)
      write ? stream_to(write) : enum_for(:each)
    end

    private

    def stream_to(write)
      @write = write
      @connected = true
      emit @encoder.start
      finish(run) if @connected
    rescue CancelledError
      emit @encoder.cancelled
    rescue StandardError => e
      emit @encoder.error(e.is_a?(Error) || e.is_a?(Input::InvalidAnswer) ? e.message : GENERIC_ERROR)
      failure = e
    ensure
      deliver @encoder.done
      @write = @input = @run = nil
      raise failure if failure
    end

    def run
      @running = true
      stream = method(:chunk).to_proc
      conversation = self.class.conversation(@chat)
      @encoder.continue(conversation.messages) if @input
      conversation.scoped_callbacks(observers) do
        next @run.call(stream) if @run

        @input.apply(@chat)
        @input.message ? @chat.ask(@input.message, with: @input.attachments, &stream) : @chat.complete(&stream)
      end
    ensure
      @running = false
    end

    def observers
      { after_message: ->(message) { received(message) },
        before_fallback: ->(fallback) { fell_back if fallback.chunks_yielded? } }
    end

    def fell_back
      emit @encoder.retry(@chat.messages.to_a)
    end

    def chunk(chunk)
      emit @encoder.thinking(chunk.thinking.text) if chunk.thinking&.text.to_s != ''
      emit @encoder.text(chunk.content) if chunk.content.is_a?(String) && !chunk.content.empty?
    end

    def received(message)
      return if message.compaction?

      emit @encoder.reply(message) if message.role == :assistant
      return unless message.tool_result?

      conversation = self.class.conversation(@chat)
      denied = conversation.denied_tool_call_ids([message.tool_call_id]).any?
      emit @encoder.tool_result(message, messages: conversation.messages, denied:)
    end

    def finish(_result)
      questions = @chat.pending_questions
      return emit(@encoder.error(BUSY)) if questions.empty? && @chat.pending_tasks.empty? && @chat.waiting?

      emit @encoder.finish(questions, @chat.messages.to_a)
    end

    def emit(events)
      Array(events).each { |event| deliver @encoder.frame(event) }
    end

    def deliver(text)
      return unless text && @connected

      @lock.synchronize { @write.call(text) }
    rescue StandardError
      @connected = false
      self.class.conversation(@chat).cancel if @running
    end
  end
end
