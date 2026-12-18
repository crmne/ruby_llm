# frozen_string_literal: true

module RubyLLM
  class UIStream
    # What a front end sent with its request, as UIStream.parse reads it:
    # the person's new message, with its files, or their answers to the
    # questions the chat waits on.
    #
    #   input = RubyLLM::UIStream.parse(request.body, format: :ai_sdk)
    #   input.message     # => "What's in this picture?"
    #   input.attachments # => [#<RubyLLM::Attachment ...>]
    #
    # The front end's copy of the conversation is never read: the chat's
    # own messages are the history, so a request can't rewrite what the
    # model said or add tool results of its own. Only the newest message
    # counts, and only answers to questions the chat still waits on.
    class Input
      include Support::Inspectable

      # The protocol the front end spoke, such as <tt>:ai_sdk</tt>.
      attr_reader :format

      # The text of the person's new message, or +nil+ when the request
      # answers questions instead.
      attr_reader :message

      # The files sent with the message, as Attachment objects.
      attr_reader :attachments

      attr_reader :answers # :nodoc:

      def initialize(format:, message: nil, attachments: [], answers: []) # :nodoc:
        @format = format
        @message = message
        @attachments = attachments
        @answers = answers
        @declined = []
      end

      # Records the person's answers on +chat+: approvals with
      # Chat#approve, declines with Chat#decline, and answers with
      # Chat#answer. Answers to questions +chat+ no longer waits on are
      # left out, so a front end that sends an old answer again changes
      # nothing. Returns +self+. Raises ArgumentError, with a sentence to
      # show the person, for an answer the question can't take.
      def apply(chat)
        pending = chat.pending_questions.to_h { |question| [question.id, question] }
        answers.each do |id, action, value|
          question = pending[id]
          record(chat, question, action, value) if question
        end
        self
      end

      def declined?(tool_call_id) # :nodoc:
        @declined.include?(tool_call_id)
      end

      private

      def record(chat, question, action, value)
        if action == :decline
          chat.decline(question, value)
          @declined << question.tool_call.id if question.approval?
        elsif question.approval?
          chat.approve(question) if action == :approve
        elsif action == :answer
          chat.answer(question, value)
        end
      end

      def inspect_attributes
        { format:, message:, attachments: attachments.size, answers: answers.size }
      end
    end
  end
end
