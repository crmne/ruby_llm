# frozen_string_literal: true

module RubyLLM
  module ActiveRecord
    # Compares the system messages a chat record persisted with the
    # instructions about to be applied to it, and replays the instructions
    # set on one record instance without persisting them.
    module SystemInstructions # :nodoc:
      # Returns whether the persisted system messages are exactly
      # +instructions+, pairs of content and +cache_until_here+ in order.
      # An agent applied to a record on every request asks before it
      # rewrites them.
      def system_instructions_persisted?(instructions)
        records = messages_association.where(role: :system).order(:id).to_a
        records.size == instructions.size && records.zip(instructions).all? do |record, (content, cache_until_here)|
          system_instruction_attributes(record, content, cache_until_here).all? do |column, value|
            record[column] == value
          end
        end
      end

      private

      def system_instruction_attributes(record, instructions, cache_until_here)
        boundary = cache_boundary_attributes(cache_until_here)
        boundary.delete(:cache_until_here) unless record.has_attribute?(:cache_until_here)
        { content: instructions, **boundary }
      end

      def unpersisted_instructions
        @unpersisted_instructions ||= []
      end

      def store_unpersisted_instruction(instructions, append:, cache_until_here:)
        if instructions.nil?
          @unpersisted_instructions = []
          return
        end

        entry = [instructions, append, cache_until_here]
        if append
          unpersisted_instructions << entry
        else
          @unpersisted_instructions = [entry]
        end
      end

      # Persisted appends made after runtime instructions are replayed from
      # their rows in the order they were given.
      def layer_persisted_instruction(record, append:)
        return if unpersisted_instructions.empty?
        return unpersisted_instructions << [nil, true, nil, record.id] if append && record

        unpersisted_instructions.select! { |_, appended, _, record_id| appended && !record_id }
      end

      def reapply_runtime_instructions(chat, records)
        return if unpersisted_instructions.empty?

        persisted = records.zip(chat.messages).to_h { |record, message| [record.id, message] }
        layered = unpersisted_instructions.filter_map { |_, _, _, record_id| persisted[record_id] if record_id }
        chat.messages = chat.messages - layered
        unpersisted_instructions.each do |instructions, append, cache_until_here, record_id|
          next chat.with_instructions(instructions, append:, cache_until_here:) unless record_id

          reapply_persisted_instruction(chat, persisted[record_id])
        end
      end

      def reapply_persisted_instruction(chat, message)
        return unless message

        boundary = message.cache_ttl ? { ttl: message.cache_ttl } : true if message.cache_until_here?
        chat.with_instructions(message.content, append: true, cache_until_here: boundary || false)
      end
    end
  end
end
