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

      attr_reader :answers, :thread_id, :run_id # :nodoc:

      def initialize(format:, message: nil, attachments: [], answers: [], thread_id: nil, run_id: nil, # :nodoc:
                     strict: false)
        @format = format
        @message = message
        @attachments = attachments
        @answers = answers
        @thread_id = thread_id
        @run_id = run_id
        @strict = strict
        @declined = []
      end

      # Records the person's answers on +chat+: approvals with
      # Chat#approve, declines with Chat#decline, and answers with
      # Chat#answer. Answers to questions +chat+ no longer waits on are
      # left out, so a front end that sends an old answer again changes
      # nothing. Returns +self+. Raises ArgumentError, with a sentence to
      # show the person, for an answer the question can't take, and then
      # records none of the answers, so the front end can send them all
      # again. An AG-UI run that answers must answer every question the
      # chat waits on, and can't send a message while it waits, as the
      # protocol asks.
      def apply(chat)
        pending = chat.pending_questions.to_h { |question| [question.id, question] }
        check(pending) if @strict
        decisions = answers.filter_map { |id, action, value| decision(pending[id], action, value) if pending[id] }
        decisions.each { |question, action, value| record(chat, question, action, value) }
        self
      end

      def declined?(tool_call_id) # :nodoc:
        @declined.include?(tool_call_id)
      end

      private

      def check(pending)
        if message && pending.any?
          raise ArgumentError, 'The chat waits on answers to its questions: answer them before you send a message.'
        end

        given = answers.map(&:first)
        return if given.empty? || given.sort == pending.keys.sort

        raise ArgumentError, 'Answer every question the chat waits on, and only those, once each.'
      end

      def decision(question, action, value)
        action, value = resolved(question, value) if action == :resolve
        question.response_to(value, {}) if action == :answer && !question.approval?
        [question, action, value]
      end

      def resolved(question, value)
        return [:answer, (value unless question.url?)] unless question.approval?
        unless value.is_a?(Hash) && [true, false].include?(value['approved'])
          raise ArgumentError, 'An approval takes approved: true or false.'
        end

        [value['approved'] ? :approve : :decline, value['reason']]
      end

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
