# frozen_string_literal: true

module RubyLLM
  # A Batch is a provider-side batch of requests: chats awaiting a
  # response (or texts awaiting embeddings) go in together, answers come
  # back at batch prices, typically within hours. Persist the id, pick the
  # batch back up from any process, and collect the results once
  # processing ends.
  #
  #   chats = documents.map do |doc|
  #     RubyLLM.chat(model: "claude-haiku-4-5").ask_later(doc.text)
  #   end
  #   batch = RubyLLM.batch(chats)
  #   batch.id                # => "msgbatch_01EhcDuvb5XfWqcdJArbsfNX"
  #   batch.refresh.complete? # => false, check back later
  #   batch.messages          # the responses, in submission order
  #
  class Batch
    include Support::Inspectable

    AWAITING_ROLES = %i[user tool].freeze # :nodoc:

    # The provider's batch id. Persist it to load the batch again later
    # from any process with ::find.
    attr_reader :id

    # The provider-neutral lifecycle status: +:pending+, +:succeeded+,
    # +:failed+, or +:cancelled+. Refreshed by #refresh.
    attr_reader :status

    # The provider-reported status string, such as "in_progress".
    # Refreshed by #refresh.
    attr_reader :raw_status

    # The provider-reported request tallies by state, or +nil+ when the
    # provider does not report them.
    attr_reader :request_counts

    # The submitted Chat objects in order, or +nil+ when the batch was
    # loaded by id via ::find or holds embedding requests.
    attr_reader :chats

    # The submitted EmbeddingRequest objects in order, or +nil+ when the
    # batch was loaded by id via ::find or holds chats.
    attr_reader :requests

    # The normalized outcome of each collected request, in submission order.
    # Values are +:succeeded+, +:failed+, or +:cancelled+.
    attr_reader :statuses

    class << self
      # Submits chats or embedding requests to their shared provider as a
      # batch and returns a new Batch. Accepts a single Chat or an array.
      # Every chat must be awaiting the model (see Chat#ask_later), and all
      # requests must use the same provider.
      #
      #   chats = tickets.map do |ticket|
      #     RubyLLM.chat(model: "claude-haiku-4-5").ask_later(ticket.body)
      #   end
      #   batch = RubyLLM::Batch.submit(chats)
      #   batch.status     # => :pending
      #   batch.raw_status # => "in_progress"
      #
      # Raises ArgumentError if the batch is empty, mixes providers, mixes
      # chats with embedding requests, or includes a chat that is not
      # awaiting the model.
      def submit(chats)
        records = wrap_records(chats)
        return submit_embeddings(records) if records.any?(EmbeddingRequest)

        submit_chats(records)
      end

      # Returns a Batch reflecting the provider's current state for +id+.
      # Use it to pick a batch back up from any process.
      #
      #   batch = RubyLLM::Batch.find("msgbatch_01EhcDuvb5XfWqcdJArbsfNX",
      #                               provider: :anthropic)
      #   batch.complete? # => true
      #
      # Pass +context:+ to use a Context in place of the global
      # configuration. Raises ArgumentError if +provider+ is not given.
      def find(id, provider: nil, context: nil)
        config = context&.config || RubyLLM.config
        persisted = config.batch_store&.fetch(id, provider:, context:)
        return persisted if persisted

        unless provider
          raise ArgumentError, 'Provider must be specified to find a batch that is not persisted by RubyLLM'
        end

        provider = Provider.resolve!(provider).new(config)
        raise Error, "#{provider.slug} doesn't support batch requests" unless provider.batches?

        new(provider:, store: config.batch_store, **provider.find_batch(id))
      end

      def awaiting_response?(chat) # :nodoc:
        last = chat.messages.reverse.find { |message| message.role != :system }
        AWAITING_ROLES.include?(last&.role)
      end

      private

      def submit_chats(records)
        chats = normalize_chats(records)

        provider = shared_provider(chats)
        payload = { provider: provider.slug, provider_class: provider.name, requests: chats.size }
        RubyLLM.instrument('batch.ruby_llm', payload, config: provider.config) do |event|
          requests = chats.each_with_index.map do |chat, index|
            { custom_id: index.to_s, model: chat.model.id, payload: chat.render, headers: chat.headers }
          end
          store = provider.config.batch_store
          batch = new(provider:, chats:, store:, **provider.create_batch(requests))
          store&.persist(batch, records)
          event[:batch_id] = batch.id
          batch
        end
      end

      def submit_embeddings(requests)
        unless requests.all?(EmbeddingRequest)
          raise ArgumentError, 'A batch takes chats or embedding requests, not both'
        end

        provider = shared_provider(requests)
        payload = { provider: provider.slug, provider_class: provider.name, requests: requests.size }
        RubyLLM.instrument('batch.ruby_llm', payload, config: provider.config) do |event|
          lines = requests.each_with_index.map do |request, index|
            { custom_id: index.to_s, model: request.model.id, payload: request.render, text: request.text }
          end
          batch = new(provider:, requests:, store: provider.config.batch_store, **provider.create_batch(lines))
          event[:batch_id] = batch.id
          batch
        end
      end

      def wrap_records(records)
        return [records] if records.respond_to?(:to_llm)

        case records
        when Chat, EmbeddingRequest then [records]
        else Array(records)
        end
      end

      def normalize_chats(records)
        normalized = records.map { |chat| chat.respond_to?(:to_llm) ? chat.to_llm : chat }
        raise ArgumentError, 'Cannot submit an empty batch' if normalized.empty?

        unless normalized.all? { |chat| awaiting_model?(chat) }
          raise ArgumentError,
                'Every chat in a batch must be awaiting the model; stage one with ask_later, or run_tools first'
        end

        reject_code_tools(normalized)
      end

      def reject_code_tools(chats)
        return chats if chats.none? { |chat| code_tools?(chat) || chat.program_waiting? }

        raise ArgumentError, "A batch cannot return each result to code that calls a chat's tools while it waits"
      end

      def code_tools?(chat)
        options = chat.code_execution
        tools = options[:tools] if options && options[:native]
        tools == true || (tools.is_a?(Array) && tools.any?)
      end

      def awaiting_model?(chat)
        !chat.complete? && awaiting_response?(chat)
      end

      def shared_provider(chats)
        slugs = chats.map { |chat| chat.provider.slug }.uniq
        raise ArgumentError, "A batch takes one provider per submission, got: #{slugs.join(', ')}" if slugs.size > 1

        provider = chats.first.provider
        unless chats.all? { |chat| chat.provider.same_credentials?(provider) }
          raise ArgumentError, 'A batch takes one set of credentials per submission'
        end

        raise Error, "#{provider.slug} doesn't support batch requests" unless provider.batches?

        provider
      end
    end

    def initialize(provider:, chats: nil, requests: nil, batch_protocol: nil, store: nil, delivered: [], # :nodoc:
                   delivery: nil, **attributes)
      @provider = provider
      @chats = chats
      @requests = requests
      @batch_protocol = protocol_name(batch_protocol)
      @store = store
      @delivered = delivered.to_h { |index| [index, true] }
      @reported = {}
      @recorded = {}
      @delivery = delivery
      @statuses = []
      apply(attributes)
    end

    # The slug of the provider running the batch, as a String.
    def provider
      @provider.slug
    end

    attr_reader :batch_protocol, :reported_cost # :nodoc:

    # Returns whether the batch has finished processing, as of the last
    # state fetched from the provider. Never contacts the provider; poll
    # with #refresh.
    #
    #   sleep 60 until batch.refresh.complete?
    #
    def complete?
      @completed
    end

    # Returns whether the provider completed the batch successfully.
    def succeeded?
      status == :succeeded
    end

    # Returns whether the provider failed or expired the batch.
    def failed?
      status == :failed
    end

    # Returns whether the provider cancelled the batch.
    def cancelled?
      status == :cancelled
    end

    # Re-fetches the batch from the provider, updating #status, #raw_status,
    # #request_counts, and #complete?. Returns +self+.
    def refresh
      apply(@provider.find_batch(id))
      persist_state
      self
    end

    # Asks the provider to cancel the batch and applies the new state.
    # Requests already processed still return results. Returns +self+.
    def cancel
      apply(@provider.cancel_batch(id))
      persist_state
      self
    end

    # Returns the answers in submission order, +nil+ where a request
    # failed. In a chat batch the answers are Messages, each also appended
    # to its chat; in an embeddings batch they are Embeddings, each also
    # hydrated into its request's EmbeddingRequest#result. Fetches results
    # from the provider; cached once #complete? is true, so collecting
    # early keeps reading fresh.
    #
    #   batch.messages.each do |message|
    #     puts message.content
    #   end
    #
    # Raises Error when the provider returns malformed result indices.
    def messages
      return @messages if @messages

      @deferred = false
      collected = collect_results
      @messages = collected if @completed && !@deferred
      collected
    end

    alias results messages

    # Returns token usage aggregated across the batch's collected responses.
    def tokens
      Tokens.aggregate(messages.compact.map(&:tokens))
    end

    # Returns a Cost for the batch. Uses the provider's reported total when
    # available, otherwise aggregates collected response costs at batch rates.
    # The total is +nil+ until the batch ends or when pricing is unknown.
    def cost
      return Cost.aggregate([reported_cost], complete: complete?) if reported_cost
      return Cost.aggregate([], complete: false) unless complete?

      Cost.aggregate(messages.compact.map(&:cost))
    end

    private

    def persist_state
      @store&.sync(self)
    end

    def apply(attributes)
      @batch_protocol = protocol_name(attributes[:batch_protocol]) if attributes[:batch_protocol]
      @id = attributes.fetch(:id)
      @raw_status = attributes.fetch(:raw_status)
      @completed = attributes.fetch(:completed)
      @request_counts = attributes[:request_counts]
      @request_count = attributes[:request_count]
      @reported_cost = attributes[:reported_cost] if attributes[:reported_cost]
      @status = @provider.batch_status(@raw_status, completed: @completed, batch_protocol: @batch_protocol)
    end

    def protocol_name(protocol)
      return if protocol.nil?

      protocol.is_a?(Module) ? @provider.batch_protocol_name(protocol) : protocol.to_s
    end

    def collect_results
      results = @provider.batch_results(id, batch_protocol: @batch_protocol) { |index| chats&.[](index)&.tools }
      validate_result_indices(results)
      slots = Array.new(result_slot_count(results))

      results.each do |index, result, failure_status, billed|
        result, failure_status, billed = validate_embedding_result(index, result, failure_status, billed)
        result = Chat::ToolCallIds.new(namespace: [@provider.slug, id, index]).assign(result) if result.is_a?(Message)
        slots[index] = result
        deliver(index, result, failure_status)
        deliver_failed_usage(index, **billed) if billed
      end

      fill_missing_statuses(slots.size) if complete?

      slots
    end

    def validate_result_indices(results)
      count = known_request_count
      indices = results.map(&:first)
      invalid = indices.find { |index| index.negative? || (count && index >= count) }
      raise Error, "Invalid batch result index: #{invalid}" if invalid

      duplicate, = indices.tally.find { |_, occurrences| occurrences > 1 }
      raise Error, "Duplicate batch result index: #{duplicate}" if duplicate
    end

    def known_request_count
      chats&.size || requests&.size || @request_count
    end

    def result_slot_count(results)
      known_request_count || ((results.map(&:first).max || -1) + 1)
    end

    def fill_missing_statuses(size)
      missing_status = cancelled? ? :cancelled : :failed
      size.times { |index| statuses[index] ||= missing_status }
    end

    # Collecting early keeps reading fresh, so a result already delivered
    # comes back on every later poll: hand each one over once. A result with
    # no chat or request waits for completion, because a poller that finds
    # the batch by id gets a new object each time.
    def deliver(index, result, failure_status)
      statuses[index] = result ? :succeeded : failure_status
      return unless result

      if result.is_a?(Embedding)
        deliver_embedding(index, result)
      else
        deliver_message(index, result)
      end
    end

    def deliver_embedding(index, embedding)
      request = requests&.[](index)
      entry = attach_batch_usage(embedding, operation: :embedding, model: request&.model, category: :embeddings)
      return if settled?(index, request)

      @delivered[index] = true
      report_batch_usage(entry) if entry
      request&.result = embedding
    end

    def deliver_message(index, message)
      chat = chats&.[](index)
      entry = attach_batch_usage(message, operation: :chat, model: chat&.model, category: :text_tokens,
                                          owner: chat&.owner)
      return if settled?(index, chat) || (chat && already_in_chat?(chat, message))

      delivered = hand_off_message(index, chat, message, entry)
      delivered ? @delivered[index] = true : @deferred = true
    end

    def hand_off_message(index, chat, message, entry)
      appended = false
      exclusively(index) do
        @delivered[index] = true
        report_batch_usage(entry, chat:) if entry && !@reported[index]
        @reported[index] = true if chat
        record_usage = !@recorded[index]
        @recorded[index] = true if chat
        chat&.add_completion(message, record_usage:) { appended = true }
      end
    rescue StandardError
      release(index, appended:)
      raise
    end

    # A callback can collect this very batch before it raises, and a
    # rolled-back delivery takes its usage with it.
    def release(index, appended:)
      @messages = nil
      @delivered.delete(index) if @delivery || !appended
      @recorded.delete(index) if @delivery
    end

    # A slot RubyLLM could not parse still cost what the provider reported.
    def deliver_failed_usage(index, tokens:, model:, operation: :chat, category: :text_tokens)
      chat = chats&.[](index)
      owner = chat || requests&.[](index)
      entry = failed_usage_entry(tokens, model, chat, owner:, operation:, category:)
      return if entry.nil? || settled?(index, owner)

      delivered = exclusively(index, failed: true) do
        report_batch_usage(entry, chat:)
        chat&.add_usage_entry(entry)
      end
      delivered ? @delivered[index] = true : @deferred = true
    end

    def validate_embedding_result(index, result, failure_status, billed)
      request = requests&.[](index)
      return [result, failure_status, billed] unless result.is_a?(Embedding) && request.respond_to?(:text)
      return [result, failure_status, billed] if matching_embedding_count?(result.vectors, request.text)

      RubyLLM.logger.warn "Batch request #{index} failed: embedding count did not match staged input"
      [nil, :failed, failed_embedding_usage(result)]
    end

    def matching_embedding_count?(vectors, text)
      return false unless vectors.is_a?(Array)

      if text.is_a?(Array)
        vectors.size == text.size && vectors.all? { |vector| vector.is_a?(Array) && !vector.empty? }
      else
        !vectors.empty? && vectors.none?(Array)
      end
    end

    def failed_embedding_usage(embedding)
      tokens = embedding.tokens
      return unless tokens.to_h.any?

      { tokens:, model: embedding.model, operation: :embedding, category: :embeddings }
    end

    def settled?(index, owner)
      @delivered[index] || !(owner || complete?)
    end

    # A store may run this in its own turn, returning false when it could
    # not, so the next poll delivers the result. A callback that polls the
    # batch during a handoff delivers nothing: a failed handoff can undo
    # only its own slot.
    def exclusively(index, **, &deliver)
      return false if @handing_off

      begin
        @handing_off = true
        return @delivery.call(index, **, &deliver) if @delivery

        deliver.call
        true
      ensure
        @handing_off = false
      end
    end

    def attach_batch_usage(result, operation:, model:, category:, owner: nil)
      return unless result.ruby_llm_usage_entries.empty?

      model ||= result_model(result.model)
      entry = batch_usage_entry(
        operation:, model_id: result.model || model.id, model:, status: :succeeded, tokens: result.tokens,
        category:, message: result.is_a?(Message) ? result : nil, owner:
      )
      result.ruby_llm_usage_entries = [entry]
      entry
    end

    def failed_usage_entry(tokens, model_id, chat, owner:, operation:, category:)
      model = owner&.model || (result_model(model_id) if model_id)
      model_id ||= model&.id
      return unless model_id

      batch_usage_entry(operation:, model_id:, model:, status: :failed, tokens:, category:,
                        owner: chat&.owner)
    end

    def batch_usage_entry(operation:, model_id:, model:, status:, tokens:, category:, message: nil, owner: nil)
      Accounting::Usage::Entry.new(
        operation:,
        provider: @provider.slug,
        model: model_id,
        status:,
        tokens:,
        cost: @provider.batch_cost(tokens, model:, category:),
        message:,
        owner: owner || Accounting::Usage.owner,
        workflow: Accounting::Usage.workflow
      )
    end

    # A chat writes its own ledger row when it takes the answer. Anything
    # else, such as a batch picked up by id, gets a row with no chat.
    def report_batch_usage(entry, chat: nil)
      if chat
        Accounting::Usage.instrument(entry, config: @provider.config)
      else
        Accounting::Usage.report(entry, config: @provider.config)
      end
    end

    def result_model(model_id)
      RubyLLM.models.find(model_id, provider: @provider.slug, config: @provider.config)
    rescue ModelNotFoundError
      nil
    end

    # A plain answer is the chat's last non-system message once it arrives. A tool-call
    # answer is not: running its tools adds messages after it, so we match on its
    # tool-call ids instead.
    def already_in_chat?(chat, message)
      return !self.class.awaiting_response?(chat) unless message.tool_call?

      tool_calls_delivered?(chat, message)
    end

    def tool_calls_delivered?(chat, message)
      calls = chat.messages.flat_map { |existing| existing.tool_calls.to_a }
      legacy_ids = calls.select { |call| call.provider_call_id == call.id }.map(&:id)
      calls.map(&:id).intersect?(message.tool_calls.keys) ||
        legacy_ids.intersect?(message.tool_calls.map(&:provider_call_id))
    end

    module Helpers # :nodoc:
      private

      def batch_result_index(id)
        Integer(id)
      end

      def batch_failure(custom_id, detail, status: 'failed')
        RubyLLM.logger.warn ["Batch request #{custom_id} #{status}", detail].compact.join(': ')
        status.to_s.match?(/cancel/i) ? :cancelled : :failed
      end

      # One unreadable answer fails its own slot, so the others still arrive.
      # Pass a chat answer's +body+ to keep the usage the provider billed.
      def parsed_batch_result(index, custom_id, body = nil, parser: self)
        [index, yield]
      rescue Error => e
        [index, nil, batch_failure(custom_id, e.message), *billed_batch_usage(body, parser)]
      end

      def billed_batch_usage(body, parser)
        return [] unless body

        tokens = Message.new(role: :assistant, content: nil, **parser.send(:parse_completion_usage, body)).tokens
        tokens.to_h.any? ? [{ tokens:, model: body['model'] }] : []
      end

      def batch_response_succeeded?(response)
        response.is_a?(Hash) && response['status_code'].to_i.between?(200, 299)
      end

      def batch_error_message(line)
        response = line['response']
        body = response['body'] if response.is_a?(Hash)
        body_error = body['error'] if body.is_a?(Hash)
        response_error = response['error'] if response.is_a?(Hash)

        batch_error_value(line['error']) ||
          line['error_message'] ||
          batch_error_value(body_error) ||
          batch_error_value(response_error) ||
          batch_error_value(body)
      end

      def batch_error_value(error)
        case error
        when Hash then error['message']
        when String then error
        end
      end

      def single_batch_model!(requests, provider_name)
        models = requests.map { |request| request.fetch(:model) }.uniq
        return models.first if models.one?

        raise Error, "#{provider_name} batch requests must use one model per submission"
      end

      def batch_payload(request, except: [])
        excluded = (Array(except) + [:stream]).map(&:to_s)
        request.fetch(:payload).reject { |key, _| excluded.include?(key.to_s) }
      end
    end

    def inspect_attributes # :nodoc:
      { id: id, status: status, raw_status: raw_status, chats: chats&.count, requests: requests&.count }
    end
  end
end
