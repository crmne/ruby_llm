# frozen_string_literal: true

module RubyLLM
  class Chat
    # Holds what a chat knows about its tool calls beyond the transcript, in
    # memory. A copy of the chat gets a copy of the state. The Rails
    # integration swaps in ActiveRecord::ChatToolCallState, which keeps it
    # on the tool call records so any process can read it.
    class ToolCallState # :nodoc:
      def initialize
        @inputs = {}
        @decisions = {}
        @notes = {}
        @arguments = {}
        @started = {}
        @remembered = []
        @spent_escalations = []
        @lock = Mutex.new
      end

      def initialize_copy(source)
        super
        @inputs = @inputs.dup
        @decisions = @decisions.dup
        @notes = @notes.dup
        @arguments = @arguments.dup
        @started = {}
        @remembered = @remembered.dup
        @spent_escalations = @spent_escalations.dup
      end

      def input(tool_call)
        @inputs[tool_call.id]
      end

      def record_input(tool_call, input)
        @inputs[tool_call.id] = input
      end

      # Replaces the input +tool_call+ is paused on with what the block
      # returns for it, while the call is still paused. Answers recorded
      # from several threads at once take turns, each on the input the one
      # before left.
      def settle(tool_call)
        exclusively do
          input = @inputs[tool_call.id]
          @inputs[tool_call.id] = yield(input) if input
        end
      end

      # Runs the block while no other thread settles or decides through
      # this state, so a check and the write it leads to stay together.
      def exclusively(&)
        @lock.synchronize(&)
      end

      def record_decision(id, decision)
        @decisions[id] = decision
      end

      def decision(tool_call)
        @decisions[tool_call.id]
      end

      # The note a person gave when declining +tool_call+, kept apart from
      # its input so a declined call never looks paused on a question.
      def decline_note(tool_call)
        @notes[tool_call.id]
      end

      def record_decline_note(tool_call, note)
        @notes[tool_call.id] = note
      end

      # The arguments a person approved +tool_call+ to run with in place
      # of the model's, or +nil+.
      def approved_arguments(tool_call)
        @arguments[tool_call.id]
      end

      def record_approved_arguments(id, arguments)
        @arguments[id] = arguments
      end

      def self.started_call!(call)
        raise ArgumentError, "#{call.name} has already started, so its arguments cannot change"
      end

      def self.computer_call!
        raise ArgumentError, 'Computer actions cannot be edited during approval'
      end

      # Returns +arguments+ as the JSON object +call+ runs with, raising
      # ArgumentError for a call the provider runs, whose arguments no
      # approval can change, and for arguments that are not an object.
      def self.approved_arguments(call, arguments)
        raise ArgumentError, "#{call.name} runs on the provider, so its arguments cannot change" if call.remote?
        raise ArgumentError, "arguments must be a Hash, not #{arguments.class}" unless arguments.is_a?(Hash)

        JSON.parse(JSON.generate(arguments))
      end

      def denied?(tool_call)
        decision(tool_call) == false
      end

      def denied_ids(tool_calls)
        tool_calls.select { |tool_call| denied?(tool_call) }.map(&:id)
      end

      # Returns the identity a remembered approval of +call+ applies to:
      # later calls to the same tool. A computer approval covers only the
      # current call: the same click can do something else once the screen changes.
      def self.remembered_identity(call, computer:)
        raise ArgumentError, 'Computer calls are approved one at a time and cannot be remembered' if computer

        if call.name == CodeExecution.tool_name && call.namespace.nil?
          raise ArgumentError, "#{call.name} calls are approved one at a time and cannot be remembered"
        end

        [call.namespace, call.name.to_s]
      end

      def remember(identity)
        @remembered |= [identity]
      end

      def remembered?(call)
        @remembered.include?([call.namespace, call.name.to_s])
      end

      def escalation_spent?(tool_call)
        @spent_escalations.include?(tool_call.id)
      end

      def spend_escalation(tool_call)
        @spent_escalations << tool_call.id
      end

      def claim(requested, **)
        requested
      end

      def concurrent?
        true
      end

      # Frees the claims on +ids+ once their round ends, whether it ended
      # normally or by +stopped_by+, the signal, exit or error that stopped it.
      # A round that +finished+ left only calls that paused unanswered.
      def release(ids, _stopped_by = nil, **)
        ids.each { |id| @started.delete(id) }
      end

      # Notes that +tool_call+, claimed with its round, starts running now.
      def started(tool_call)
        @started[tool_call.id] = true
      end

      # Whether +tool_call+ is running in this round, so the arguments it
      # started with stay as they are.
      def started?(tool_call)
        @started.key?(tool_call.id)
      end

      # Whether +tool_call+, claimed with its round, had started in a
      # process that stopped before saving its result, so it is answered
      # as interrupted instead of running again.
      def interrupted?(_tool_call)
        false
      end

      def running_elsewhere?(_tool_call)
        false
      end

      # Whether the state can keep the first result of a background call
      # apart from the result it ends with.
      def background_results?
        true
      end
    end
  end
end
