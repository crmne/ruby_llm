# frozen_string_literal: true

module RubyLLM
  class Chat
    # Checks each structured answer a turn ends with against the validator
    # given to Chat#with_schema. An answer that fails stays in the
    # conversation, and a steering message that lists its errors joins the
    # turn through the queue, so a persisted chat stores it like any other
    # user message. The model answers again, up to the retries allowed.
    module OutputValidation # :nodoc:
      private

      def apply_output_validation(validator, retries)
        unless validator.nil? || validator.respond_to?(:call)
          raise ArgumentError, 'with_schema validate: needs an object that responds to call'
        end
        unless retries.is_a?(Integer) && !retries.negative?
          raise ArgumentError, 'with_schema retries: needs an Integer of 0 or more'
        end

        @output_validator = (validator if @schema)
        @output_retries = retries
      end

      def json_schema_argument(schema, json_schema)
        return schema if json_schema.empty?
        raise ArgumentError, 'Pass the schema as one argument, without other keywords' unless schema.nil?

        json_schema
      end

      def answer_until_valid(previous, &)
        retried = 0
        paused = nil
        while paused.nil? && (reply = reply_to_validate(previous))
          errors = output_errors(reply)
          return if errors.empty?

          raise_invalid_output(errors, reply, retried) if retried >= @output_retries

          retried += 1
          queue(output_feedback(errors))
          paused = answer_with_steering(true, &)
        end
        paused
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

        errors = @output_validator.call(output)
        errors = errors.full_messages if errors.respond_to?(:full_messages)
        Array(errors).map(&:to_s).reject(&:empty?)
      end

      def output_feedback(errors)
        "Your answer did not pass validation:\n\n#{errors.map { |error| "- #{error}" }.join("\n")}\n\n" \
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
