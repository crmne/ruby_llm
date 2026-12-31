# frozen_string_literal: true

module RubyLLM
  module ActiveRecord
    # The questions a persisted chat waits on, kept on its tool call rows:
    # approvals, and the questions tools and MCP servers ask (see
    # RubyLLM::Question). Any process reads them from the database, without
    # building the chat, and records answers on those rows under a row
    # lock, so a web request can answer what a job asked and another job
    # can carry the call on. ChatMethods includes it.
    #
    #   chat.pending_questions.each { |question| render "questions/question", question: }
    #   chat.answer(params[:question_id], params[:answer])
    #   ChatResponseJob.perform_later(chat.id)
    #
    module ChatQuestions
      # Returns the questions the chat waits on a person to answer, as
      # RubyLLM::Question objects in the order the model made their calls:
      # approvals, and the questions tools and MCP servers ask, as
      # RubyLLM::Chat#pending_questions describes. It reads the database
      # only, so it never builds the chat's tools or connects to its MCP
      # servers, and it lists what any process recorded. Each question
      # records its answer on this chat.
      #
      # Whether a call requires approval is decided when it is saved, by the
      # process that received it, so a call whose tool decides with a
      # Tool.requires_approval block stays listed until the chat runs again.
      def pending_questions
        remembered = remembered_tool_identities
        rows = RubyLLM::ActiveRecord::ToolCall.uncached { chat_tool_calls.where(result_id: nil).order(:created_at, :id).to_a }
        rows.flat_map do |row|
          tool_call = row.to_llm
          next [RubyLLM::Question.approval(tool_call, chat: self)] if persisted_pending_approval?(row, remembered)

          Array(row.mcp_state&.[]('requests')).filter_map do |data|
            RubyLLM::Question.from_h(data, tool_call:, chat: self) unless data['response']
          end
        end
      end

      # Answers +question+, a RubyLLM::Question from #pending_questions or
      # its id, on its tool call record, so the next +complete+ in any
      # process carries the call on, as RubyLLM::Chat#answer describes.
      # Answering an approval approves it, as +approve+ does, unless another
      # decision came first, in this process or another. Takes the
      # ActionController::Parameters a form sends for several fields, and
      # keeps only those the question asks for. Returns +self+.
      #
      #   chat.answer(params[:question_id], params[:answer])
      #
      # Raises ArgumentError for a question the chat never asked, and for an
      # answer the question can't take.
      def answer(question, value = nil, **values)
        pending = persisted_pending_question(question)
        response = pending&.response_to(value, values)
        return self unless pending && settle_persisted_question(pending, response)

        question.respond(response) if question.is_a?(RubyLLM::Question)
        self
      end

      # Declines +question+, a RubyLLM::Question from #pending_questions,
      # its id, or the call of an approval, on its tool call record, as
      # RubyLLM::Chat#decline describes, unless another decision came
      # first. The +note+ persists with it, so whichever process carries
      # the call on gives the model the same note. A call saved waiting for
      # approval before 2.2 is declined by its id, as +approve+ approves
      # it, though #pending_questions leaves it out. Returns +self+.
      #
      #   chat.decline(params[:question_id], params[:note])
      #
      # Raises ArgumentError for a question the chat never asked, and
      # RubyLLM::ToolCallRunningError for an approval still pending whose
      # call is already running.
      def decline(question, note = nil)
        pending = persisted_pending_question(question) || unmarked_approval(question)
        response = RubyLLM::Question.declined(note)
        return self unless pending && settle_persisted_question(pending, response)

        question.respond(response) if question.is_a?(RubyLLM::Question)
        self
      end

      def settle_persisted_input(tool_call) # :nodoc:
        transaction do
          # Writing first takes the row's lock on every database, SQLite
          # included, so the state read next is the latest.
          scope = chat_tool_calls.where(tool_call_id: tool_call.id, result_id: nil)
          next unless scope.update_all(updated_at: Time.current) == 1

          locked = RubyLLM::ActiveRecord::ToolCall.uncached { scope.lock.take }
          next if locked.mcp_state.nil?

          settled = yield(locked.mcp_state)
          next if settled == locked.mcp_state

          forget_stale_cancellation
          locked.update!(mcp_state: settled)
        end
      end

      # Returns the note +tool_call+ was declined with while it waits for
      # its refusal. It is kept in +mcp_result+, which the call's result
      # replaces, and never in +mcp_state+, where a note would look like
      # a question the call waits on.
      def persisted_decline_note(tool_call) # :nodoc:
        RubyLLM::ActiveRecord::ToolCall.uncached { find_tool_call(tool_call.id) }&.mcp_result&.[]('note')
      end

      def record_persisted_decline_note(id, note) # :nodoc:
        pending = chat_tool_calls.where(tool_call_id: id, result_id: nil)
        metadata = RubyLLM::ActiveRecord::ToolCall.uncached { pending.pick(:mcp_result) }
        pending.update_all(mcp_result: metadata.to_h.merge('note' => note), updated_at: Time.current)
      end

      # Returns the arguments +tool_call+ was approved to run with in place
      # of the model's, or +nil+. Like a decline note, they are kept in
      # +mcp_result+ until the call's result replaces them.
      def persisted_approved_arguments(tool_call) # :nodoc:
        record = RubyLLM::ActiveRecord::ToolCall.uncached { find_tool_call(tool_call.id) }
        return unless record

        record.attributes.dig('mcp_result', 'arguments')
      end

      private

      # The approval question of a program's call that +decision+, a
      # Question, its call, or its id, is about.
      def persisted_program_approval(decision)
        return (decision if decision.nested_approval?) if decision.is_a?(RubyLLM::Question)

        id = persisted_question_id(decision)
        pending_questions.find { |question| question.nested_approval? && question.id == id } if id.include?('/')
      end

      # A program's call has no row, so once its approval is decided only
      # the +run_code+ call it belongs to is left to find.
      def decided_program_call?(decision)
        id = persisted_question_id(decision)
        return false unless id.include?('/') && find_tool_call(id).nil? && persisted_question?(id)

        pending_questions.none? { |question| question.id == id }
      end

      # Approves +decision+ when it is about a program's call, and returns
      # whether it is, also when it was decided before.
      def approved_in_program?(decision, remember:, arguments:)
        question = persisted_program_approval(decision)
        return decided_program_call?(decision) unless question

        response = question.approval_response(remember:, arguments:)
        accept_question(decision, response) if record_persisted_answer(question, response)
        true
      end

      def accept_question(decision, response = RubyLLM::Question::ACCEPTED)
        decision.respond(response) if decision.is_a?(RubyLLM::Question)
      end

      # A different process can approve a computer call without the driver
      # registered, and its name alone doesn't distinguish it from a function.
      def pending_approval_attributes(call)
        return { approval: 'pending' } unless to_llm.computer_call?(call)

        if RubyLLM::ActiveRecord::ToolCall.column_names.include?('mcp_result')
          { approval: 'pending', mcp_result: { 'computer' => true } }
        else
          { approval: 'pending', arguments: ['computer', call.arguments] }
        end
      end

      def persistable_approved_arguments(record, arguments)
        unless record.has_attribute?(:mcp_result)
          raise ArgumentError, 'Approving with arguments needs the mcp_result column on ruby_llm_tool_calls'
        end

        call = record.to_llm
        RubyLLM::Chat::ToolCallState.started_call!(call) unless record.attributes['mcp_state'].nil?
        RubyLLM::Chat::ToolCallState.computer_call! if computer_approval?(record, call)
        RubyLLM::Chat::ToolCallState.approved_arguments(call, arguments)
      end

      # The +mcp_result+ an approval writes with its decision, in the same
      # update, so no process reads a decision without its arguments. An
      # approval without arguments clears whatever another one stored,
      # unless the call already started with them.
      def approved_arguments_change(record, arguments)
        return {} unless record.has_attribute?(:mcp_result)
        return {} if arguments.nil? && !record.attributes['mcp_state'].nil?
        return { mcp_result: record.mcp_result.except('note') } if record.mcp_result&.[]('computer')

        { mcp_result: arguments.nil? ? nil : { 'arguments' => arguments } }
      end

      # Records an approval with its arguments. The write leaves a call
      # that started since +record+ was loaded as it is, and arguments
      # given for one raise ArgumentError.
      def record_approval(record, decision, arguments)
        recorded = record_tool_call_decision(record, decision, **approved_arguments_change(record, arguments))
        return recorded if recorded || arguments.nil?

        persistable_approved_arguments(RubyLLM::ActiveRecord::ToolCall.uncached { record.reload }, arguments)
        false
      end

      def persisted_pending_question(question)
        id = persisted_question_id(question)
        pending_questions.find { |pending| pending.id == id } ||
          (persisted_question?(id) ? nil : raise(ArgumentError, "Unknown question: #{id.inspect}"))
      end

      def persisted_question_id(question)
        id = question.respond_to?(:tool_call_id) ? question.tool_call_id : question
        (id.respond_to?(:id) ? id.id : id).to_s
      end

      # A call saved before 2.2 waits for approval with no +pending+ mark,
      # so #pending_questions can't list it, but it can be declined as
      # +approve+ approves it.
      def unmarked_approval(question)
        record = RubyLLM::ActiveRecord::ToolCall.uncached { find_tool_call(persisted_question_id(question)) }
        return unless record && record.approval.nil? && record.result_id.nil?

        RubyLLM::Question.approval(record.to_llm, chat: self)
      end

      def persisted_question?(id)
        RubyLLM::ActiveRecord::ToolCall.uncached do
          [id, id.rpartition('/').first].any? { |tool_call_id| find_tool_call(tool_call_id) }
        end
      end

      def record_persisted_answer(question, response)
        settle_persisted_input(question.recorded_call) { |input| question.answered_input(input, response) }
      end

      # Records +response+ to +question+ and returns whether it did. An
      # approval is approved or denied only while it still waits, so of
      # two people deciding at once, in any processes, the first one's
      # decision stands.
      def settle_persisted_question(question, response)
        return record_persisted_answer(question, response) if !question.approval? || question.nested?

        waiting = RubyLLM::ActiveRecord::ToolCall.where(id: tool_call_record(question.tool_call.id).id,
                                                        approval: ['pending', nil], result_id: nil)
        transaction do
          # Writing first takes the row's lock on every database, SQLite
          # included, so a decision made at the same time waits for this
          # one and then finds the call decided.
          next false unless waiting.update_all(updated_at: Time.current) == 1

          response == RubyLLM::Question::ACCEPTED ? approve(question) : refuse(question, response['note'])
          true
        end
      end

      def refuse(question, note)
        record_tool_call_decision(question.tool_call, 'denied')
        record_persisted_decline_note(question.tool_call.id, note) if note
      end
    end
  end
end
