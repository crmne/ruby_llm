# frozen_string_literal: true

module RubyLLM
  class Chat
    # Checks each structured answer a turn ends with against the validator
    # given to Chat#with_schema. An answer that fails stays in the
    # conversation, and a steering message that lists its errors joins the
    # turn through the queue, so a persisted chat stores it like any other
    # user message. The model answers again, up to the retries allowed.
    module OutputValidation # :nodoc:
      OUTPUT_FEEDBACK = 'Your answer did not pass validation:'
      private_constant :OUTPUT_FEEDBACK

      private

      def check_output_validation(validator, retries)
        unless validator.nil? || validator.respond_to?(:call) || validator.is_a?(Class)
          raise ArgumentError, 'with_schema validate: needs a class or an object that responds to call'
        end
        return if retries.is_a?(Integer) && !retries.negative?

        raise ArgumentError, 'with_schema retries: needs an Integer of 0 or more'
      end

      def apply_output_validation(validator, retries)
        @output_validator = (validator if @schema)
        @output_retries = retries
      end

      def json_schema_argument(schema, json_schema)
        return schema if json_schema.empty?
        raise ArgumentError, 'Pass the schema as one argument, without other keywords' unless schema.nil?

        json_schema
      end

      def answer_until_valid(previous, &)
        paused = nil
        while paused.nil? && (reply = reply_to_validate(previous))
          stop_if_cancelled
          errors = output_errors(reply)
          return if errors.empty?

          spent = retries_spent
          raise_invalid_output(errors, reply, spent) if spent >= @output_retries

          queue(output_feedback(errors))
          paused = answer_with_steering(true, &)
          raise_invalid_output(errors, reply, spent) if paused.nil? && retries_spent == spent
        end
        paused
      end

      def stop_if_cancelled
        raise_if_cancelled!
      rescue CancelledError
        @cancelled = false
        raise
      end

      def retries_spent
        spent = 0
        groups = messages.reverse.slice_when { |later, earlier| (later.role == :user) != (earlier.role == :user) }.to_a
        groups.each_with_index do |group, index|
          next unless group.first.role == :user
          break if starts_turn?(group, groups[index + 1])

          spent += group.count { |message| output_feedback?(message) }
        end
        spent
      end

      def starts_turn?(joined, earlier)
        return false if joined.any? { |message| output_feedback?(message) }

        earlier&.first&.role != :tool || earlier.take_while(&:tool_result?).any?(&:halted?)
      end

      def output_feedback?(message)
        message.role == :user && message.content.is_a?(String) && message.content.start_with?(OUTPUT_FEEDBACK)
      end

      def reply_to_validate(previous)
        return if @output_validator.nil? || waiting?

        reply = last_conversation_message
        reply if final_answer?(reply) && !reply.equal?(previous)
      end

      def final_answer?(message)
        message&.role == :assistant && !message.tool_call?
      end

      def output_errors(reply)
        output = reply.parsed
      rescue JSON::ParserError
        ['The answer is not valid JSON.']
      else
        return ['The answer is empty.'] if output.nil?

        errors = validation_errors(output)
        errors = errors.full_messages if errors.respond_to?(:full_messages)
        Array(errors).map(&:to_s).reject(&:empty?)
      end

      def validation_errors(output)
        return @output_validator.call(output) if @output_validator.respond_to?(:call)
        return 'The answer is not a JSON object.' unless output.is_a?(Hash)

        record = @output_validator.new(output)
        record.errors unless record.valid?
      end

      def output_feedback(errors)
        "#{OUTPUT_FEEDBACK}\n\n#{errors.map { |error| "- #{error}" }.join("\n")}\n\n" \
          'Answer again with output that fixes these errors.'
      end

      def raise_invalid_output(errors, reply, retried)
        raise OutputValidationError.new(
          "The answer failed validation after #{retried} #{retried == 1 ? 'retry' : 'retries'}: #{errors.join('; ')}",
          errors:, reply:
        )
      end
    end
  end
end
