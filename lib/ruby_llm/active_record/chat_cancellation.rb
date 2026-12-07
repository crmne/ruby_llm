# frozen_string_literal: true

module RubyLLM
  module ActiveRecord
    # Reads a cancellation request another process persisted on the chat
    # record, at most once per poll interval, and clears it once observed.
    # A request is for the run holding the chat, or for the run about to
    # answer what waits. New work recorded while no run holds the chat, and
    # a run that finds nothing waiting, clear a request that is left over.
    module ChatCancellation # :nodoc:
      def poll_run_cancellation # :nodoc:
        note_watch_connection
        renew_run_claim
        consume_persisted_cancellation_request
      end

      # Polls from the thread that watches a request in flight: connected as
      # the run is, inside the claim-renewal callbacks, and without renewing
      # the claim, since waiting on a server isn't progress. It only reads:
      # the run clears the stop it sees, on its own connection, so a lock the
      # run holds never holds up the poll. A run inside a transaction is left
      # to poll for itself, and a run that lost its claim no longer polls for
      # the chat. With no connection free it skips the poll rather than wait
      # for one, so it takes none the application needs.
      def watch_run_cancellation # :nodoc:
        return false unless watch_due?

        seen = false
        self.class.connection_pool.with_connection do
          run_callbacks(:claim_renewal) { seen = watched_cancellation? }
        end
        seen
      rescue StandardError
        # A callback that fails after the block saw a stop mustn't hide it.
        seen || raise
      end

      def forget_stale_cancellation # :nodoc:
        return if @run_claim_token || !run_claims? || !has_attribute?(:cancelled)

        requested = unclaimed(chat_row.where(cancelled: true), Time.current)
        remember_cancellation(false) if requested.update_all(cancelled: false) == 1
      end

      private

      # A stop from the chat whose tool runs this one ends this run too,
      # whatever waits in its queue.
      def cancellation_ends_run?(stopped_before_run)
        Support::Cancellation.check
        stopped_before_run || ChatQueue.new(self).none?
      end

      def request_cancellation
        return request_run_cancellation if run_claims?

        persisted? ? update_column(:cancelled, true) : self[:cancelled] = true
        @chat&.cancel
      end

      # The conditional update can't land after the run's release, which
      # clears the request, so it can't outlive the run it was meant for.
      def request_run_cancellation
        claimed_until = chat_row.arel_table[:claimed_until]
        if chat_row.where(claimed_until.gt(Time.current)).update_all(cancelled: true) == 1
          remember_cancellation(true)
          @chat&.cancel if @run_claim_token
        elsif !nothing_to_stop?
          update_column(:cancelled, true)
        end
      end

      def nothing_to_stop?
        return false unless ChatQueue.new(self).none?

        messages_association.klass.uncached do
          latest = latest_records
          return true if latest.empty?

          reply = latest.detect { |record| !record.compaction? }
          !reply.nil? && finished_reply?(reply)
        end
      end

      # A summary stands after the turn it paused, so it is never the
      # reply that turn waits for: the check reads past summaries.
      def latest_records
        messages_association.where.not(role: :system).reorder(created_at: :desc, id: :desc).limit(10).to_a
      end

      def finished_reply?(message)
        message.role.to_s == 'assistant' && message.content.present? &&
          !unfinished_record?(message) && !message.tool_call?
      end

      def settle_cancellation_request
        return unless @run_claim_token && has_attribute?(:cancelled)

        remember_cancellation(self.class.uncached { chat_row.pick(:cancelled) })
        clear_cancellation_request if self[:cancelled] && to_llm.complete? && ChatQueue.new(self).none?
      end

      def remember_cancellation(requested)
        self[:cancelled] = requested
        clear_attribute_changes([:cancelled])
      end

      def consume_persisted_cancellation_request
        return unless self[:cancelled] || (persisted? && cancellation_poll_due? && persisted_cancellation_request?)

        clear_cancellation_request
        :cancelled
      end

      # Looks at the pool, under its lock, only once a poll is due, and
      # connects as the run is first, so the pool it looks at is the run's.
      # A full pool leaves the poll due for the next check.
      def watch_due?
        return false if !@watch_connected_to || (@run_claim_token && @run_claim_lost_token == @run_claim_token)
        return false unless self[:cancelled] || cancellation_poll_waiting?

        ::ActiveRecord::Base.connected_to_stack.replace(@watch_connected_to)
        return false unless connection_free?(self.class.connection_pool)

        self[:cancelled] || cancellation_poll_due?
      end

      # Sees a stop only while this run holds the chat, so a run whose claim
      # another process took leaves that run's stop alone. The run's next
      # checkpoint clears it.
      def watched_cancellation?
        return true if self[:cancelled]

        stop = chat_row.where(cancelled: true)
        stop = stop.where(claim_token: @run_claim_token) if @run_claim_token
        return false unless self.class.uncached { stop.exists? }

        remember_cancellation(true)
        true
      end

      # A thread holding no connection is in no transaction, so the check
      # never waits for one the poll may not need.
      def note_watch_connection
        connection = self.class.connection_pool.active_connection?
        @watch_connected_to = (::ActiveRecord::Base.connected_to_stack.dup unless connection&.transaction_open?)
      end

      # Jobs and requests run with the query cache on, which would replay the
      # first poll's answer for the rest of the run.
      def persisted_cancellation_request?
        self.class.uncached do
          self.class.unscoped.where(self.class.primary_key => id).pick(:cancelled)
        end
      end

      # Clears only this run's stop, so one that a run which took the chat
      # over received in the meantime stays.
      def clear_cancellation_request
        self[:cancelled] = false
        return unless persisted?

        stop = chat_row
        stop = stop.where(claim_token: @run_claim_token) if @run_claim_token
        stop.update_all(cancelled: false)
      end

      def cancellation_poll_due?
        return false unless cancellation_poll_waiting?

        @last_cancellation_poll_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        true
      end

      def cancellation_poll_waiting?
        return false unless persisted?

        !@last_cancellation_poll_at ||
          Process.clock_gettime(Process::CLOCK_MONOTONIC) - @last_cancellation_poll_at >=
            ChatMethods::CANCELLATION_POLL_INTERVAL
      end
    end
  end
end
