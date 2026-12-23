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

      class InvalidAnswer < ArgumentError; end # :nodoc:

      APPROVALS = %i[approve deny].freeze
      private_constant :APPROVALS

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
      end

      # Records the person's answers on +chat+: declines with
      # Chat#decline, and approvals and other answers with Chat#answer.
      # Answers to questions +chat+ no longer waits on are left out, and
      # of two decisions on one question the first stands, so a front end
      # that sends an old answer again, or two at once, changes nothing.
      # Returns +self+. Raises ArgumentError, with a sentence to show the
      # person, for an answer the question can't take, before it records
      # any of them, so the front end can send them all again. An AG-UI
      # run that answers must answer every question the chat waits on, and
      # can't send a message while it waits, as the protocol asks.
      def apply(chat)
        pending = chat.pending_questions.to_h { |question| [question.id, question] }
        check(pending) if @strict
        decisions = answers.filter_map { |id, action, value| decision(pending[id], action, value) }
        decisions.each do |question, action, value|
          record(chat, question, action, value)
          note_decision(question)
        end
        self
      end

      # Returns whether the request approved the call with the id
      # +tool_call_id+, whatever the chat recorded.
      def approved?(tool_call_id) # :nodoc:
        answers.any? { |id, action| id == tool_call_id && action == :approve }
      end

      # Returns the ids of the calls #apply decided, each with whether it
      # approved the call. One decided elsewhere first is left out.
      def decided = @decided ||= {} # :nodoc:

      private

      def note_decision(question)
        return unless question.approval? && question.response

        decided[question.id] = question.response == Question::ACCEPTED unless decided.key?(question.id)
      end

      def check(pending)
        if message && pending.any?
          raise InvalidAnswer, 'The chat waits on answers to its questions: answer them before you send a message.'
        end

        given = answers.map(&:first)
        return if given.empty? || given.sort == pending.keys.sort

        raise InvalidAnswer, 'Answer every question the chat waits on, and only those, once each.'
      end

      def decision(question, action, value)
        return unless question

        action, value = resolved(question, action, value)
        return unless APPROVALS.include?(action) == question.approval?

        question.response_to(value, {}) if action == :answer
        [question, action, value]
      rescue ArgumentError => e
        raise InvalidAnswer, e.message
      end

      def resolved(question, action, value)
        return [question.approval? ? :deny : :decline, value] if action == :cancel
        return [action, value] unless action == :resolve
        return [:answer, (value unless question.url?)] unless question.approval?

        approval(value)
      end

      def approval(value)
        unless value.is_a?(Hash) && [true, false].include?(value['approved'])
          raise ArgumentError, 'An approval takes approved: true or false.'
        end

        [value['approved'] ? :approve : :deny, value['reason']]
      end

      def record(chat, question, action, value)
        case action
        when :approve then chat.answer(question)
        when :answer then chat.answer(question, value)
        else chat.decline(question, value)
        end
      end

      def inspect_attributes
        { format:, message:, attachments: attachments.size, answers: answers.size }
      end
    end
  end
end
