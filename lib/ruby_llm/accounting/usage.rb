# frozen_string_literal: true

require 'faraday'

module RubyLLM
  module Accounting # :nodoc:
    # Internal accounting for physical provider attempts.
    class Usage # :nodoc: all
      OWNER_KEY = :ruby_llm_usage_owner

      class << self
        # Persists finished entries that no chat records, when the
        # application provides a store, such as the Rails usage ledger.
        attr_accessor :ledger

        # The owner lives in fiber storage, which isolates concurrent
        # fibers and threads and is inherited by those started inside it.
        def owner
          Fiber[OWNER_KEY]
        end

        def with_owner(owner)
          previous = Fiber[OWNER_KEY]
          Fiber[OWNER_KEY] = owner
          yield
        ensure
          Fiber[OWNER_KEY] = previous
        end

        def owned_by(owner, &)
          owner.nil? ? yield : with_owner(owner, &)
        end

        def workflow
          Support::Instrumentation.current_workflow
        end

        def record(entry)
          ledger&.record(entry)
        end

        def report(entry, config:)
          record(entry)
          instrument(entry, config:)
        end

        # An attempt reports the workflow it started in, even when it
        # finishes outside that block, such as a polled video job.
        def instrument(entry, config:)
          Support::Instrumentation.with_workflow(entry.workflow || workflow) do
            RubyLLM.instrument(
              'usage.ruby_llm',
              {
                operation: entry.operation,
                provider: entry.provider,
                model: entry.model,
                status: entry.status,
                tokens: entry.tokens,
                cost: entry.cost,
                owner: entry.owner
              },
              config:
            )
          end
        end
      end

      # Shared storage for result objects carrying attempt accounting.
      module Result
        def ruby_llm_usage_entries # :nodoc:
          @ruby_llm_usage_entries ||= []
        end

        def ruby_llm_usage_entries=(entries) # :nodoc:
          @ruby_llm_usage_entries = Array(entries)
          @ruby_llm_usage_entries.each { |entry| entry.message = self if is_a?(Message) }
        end

        private

        def ruby_llm_usage_tokens
          Tokens.aggregate(ruby_llm_usage_entries.map(&:tokens))
        end

        def ruby_llm_usage_cost
          Cost.aggregate(
            ruby_llm_usage_entries.map(&:cost),
            complete: ruby_llm_usage_entries.all?(&:cost_available?)
          )
        end
      end

      # The registry Model of a result that names one. The usage tracker
      # assigns it; a result built by hand looks up #model.
      module ModelInfo
        attr_writer :model_info # :nodoc:

        def model_info # :nodoc:
          @model_info ||= RubyLLM.models.find(model)
        rescue ModelNotFoundError
          nil
        end
      end

      # One physical provider request attempt and its accounting facts.
      class Entry
        OPERATIONS = %i[
          chat embedding moderation image speech transcription ocr rerank judgment video research code_execution
          composition search fetch
        ].freeze
        STATUSES = %i[pending succeeded failed cancelled].freeze

        attr_reader :operation, :provider, :model, :status, :tokens, :owner, :workflow
        attr_accessor :message

        include Support::Inspectable

        def inspect_attributes # :nodoc:
          { operation: operation, provider: provider, model: model, status: status, tokens: tokens }
        end

        def initialize(operation:, provider:, model:, status: :pending, tokens: nil, cost: nil, message: nil,
                       owner: nil, workflow: nil)
          @operation = operation.to_sym
          @provider = provider.to_s
          @model = model&.to_s
          @status = status.to_sym
          @tokens = tokens || Tokens.new
          @cost = cost
          @message = message
          @owner = owner
          @workflow = workflow
          validate!
        end

        def cost
          @cost ||= Cost.new(tokens:)
        end

        def pending? = status == :pending
        def succeeded? = status == :succeeded
        def failed? = status == :failed
        def cancelled? = status == :cancelled
        def usage_available? = tokens.to_h.any?
        def cost_available? = !cost.total.nil?

        def to_h
          {
            operation: operation,
            provider: provider,
            model: model,
            status: status,
            tokens: tokens.to_h,
            cost: cost.to_h
          }
        end

        def finish(status:, tokens: nil, cost: nil) # :nodoc:
          @status = status.to_sym
          @tokens = tokens || Tokens.new
          @cost = cost
          validate!
          self
        end

        private

        def validate!
          raise ArgumentError, "Unknown usage operation: #{operation.inspect}" unless OPERATIONS.include?(operation)
          raise ArgumentError, "Unknown usage status: #{status.inspect}" unless STATUSES.include?(status)
        end
      end

      # Tracks the physical transport attempts belonging to one operation.
      class Tracker # :nodoc:
        CATEGORY_BY_OPERATION = {
          chat: :text_tokens,
          embedding: :embeddings,
          moderation: :text_tokens,
          image: :images,
          speech: :audio_tokens,
          composition: :audio_tokens,
          transcription: :audio_tokens,
          ocr: :text_tokens,
          rerank: :embeddings,
          judgment: :text_tokens,
          search: :search_units,
          fetch: :search_units
        }.freeze

        CONNECT_FAILURES = [
          Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, SocketError, Net::OpenTimeout
        ].freeze
        TLS_HANDSHAKE_FAILURE = /\ASSL_connect|does not match the server certificate/

        attr_reader :entries

        def initialize(operation:, provider:, model:, config:, on_finish: nil, model_id: nil)
          @operation = operation.to_sym
          @provider = provider
          @model_info = model
          @model_id = model_id
          @config = config
          @on_finish = on_finish
          @entries = []
          @pending = []
          @observed_cost_details = {}
        end

        def start
          entry = Entry.new(operation: @operation, provider: @provider.slug, model: @model_id || @model_info&.id,
                            owner: Usage.owner, workflow: Usage.workflow)
          @entries << entry
          @pending << entry
          entry
        end

        def observe(chunk)
          @answered = @pending.last
          observe_tokens(chunk.tokens) if chunk.respond_to?(:tokens)
        end

        # Keeps the usage a response reported for the current attempt, so an
        # attempt that fails after the provider answered, such as a blocked
        # one, still records what it billed.
        def observe_tokens(tokens, **cost_details)
          entry = @pending.last
          return unless entry

          cost_details = cost_details.compact
          @observed_cost_details[entry] = cost_details if cost_details.any?
          entry.finish(status: :pending, tokens: entry.tokens.merge(tokens))
        end

        def fail_attempt(entry, error)
          return unless entry&.pending?

          status = error.is_a?(CancelledError) ? :cancelled : :failed
          finish(entry, status:, tokens: failure_tokens(entry, error))
        end

        def fail_pending(error)
          @pending.dup.each { |entry| fail_attempt(entry, error) }
        end

        # Finishes the attempts an exception outside StandardError
        # interrupted, such as a stopped task or a shutdown.
        def cancel_pending
          @pending.dup.each { |entry| finish(entry, status: :cancelled, tokens: entry.tokens) }
        end

        def succeed(result)
          # A request that produced several results, like a multi-image
          # generation, is billed once: the first result carries the call.
          results = result.is_a?(Array) ? result : [result]
          results.each { |item| item.model_info = result_model(item) if item.respond_to?(:model_info=) }
          billed = results.first
          pending = @pending.dup
          if pending.empty?
            attach_to_result(billed)
            return result
          end

          tokens = billed.respond_to?(:tokens) ? billed.tokens : Tokens.new
          cost = billed.cost if billed.respond_to?(:cost)
          pending[0...-1].each do |entry|
            finish(entry, status: :succeeded, tokens: Tokens.new)
          end
          finish(pending.last, status: :succeeded, tokens:, cost:)
          attach_to_result(billed)
          result
        end

        def succeed_attempts(tokens:)
          @pending.dup.zip(tokens).each do |entry, usage|
            finish(entry, status: :succeeded, tokens: usage)
          end
        end

        # Records usage another model ran up within the current attempt,
        # ahead of it, so the last entry still names the requested model.
        def add(model:, tokens:)
          entry = Entry.new(operation: @operation, provider: @provider.slug, model:,
                            owner: Usage.owner, workflow: Usage.workflow)
          @entries.unshift(entry)
          finish(entry, status: :succeeded, tokens:, model: find_model(model))
        end

        private

        def result_model(result)
          return @model_info if result.model.nil? || result.model == @model_info&.id
          return @model_info if @model_info&.configured_prices?

          find_model(result.model) || @model_info
        end

        def find_model(id)
          RubyLLM.models.find(id, provider: @provider.slug, config: @config)
        rescue ModelNotFoundError
          nil
        end

        # A request that never reached the provider, or that the provider
        # answered with an error before streaming anything, cannot have been
        # billed; possibly-billed failures keep their usage unknown.
        def failure_tokens(entry, error)
          return entry.tokens unless @model_info
          return entry.tokens if entry.usage_available? || (!never_sent?(entry, error) && !refused?(entry, error))

          Tokens.new(input: 0, output: 0)
        end

        # Faraday also raises its connection errors for a connection that
        # drops after the request was sent, so only the wrapped cause tells
        # whether the connection was ever established.
        def never_sent?(entry, error)
          return false if entry.equal?(@answered)

          error = transport_error(error)
          return false unless error.is_a?(Faraday::ConnectionFailed) || error.is_a?(Faraday::SSLError)

          cause = error.wrapped_exception || error.cause
          CONNECT_FAILURES.any? { |failure| cause.is_a?(failure) } ||
            (cause.is_a?(OpenSSL::SSL::SSLError) && cause.message.match?(TLS_HANDSHAKE_FAILURE))
        end

        def transport_error(error)
          error.is_a?(ConnectionError) ? error.cause : error
        end

        def refused?(entry, error)
          return false unless error.is_a?(Error) && error.response.respond_to?(:status)

          status = error.response.status
          return @provider.refused_request?(error.response) if (200..299).cover?(status)

          (400..499).cover?(status) || ((500..599).cover?(status) && !entry.equal?(@answered))
        end

        def finish(entry, status:, tokens:, model: @model_info, **details)
          supplied = details[:cost]
          observed_details = @observed_cost_details.delete(entry) || {}
          cost = (supplied if supplied&.total || supplied&.detailed_tokens?) || Cost.new(
            tokens:,
            model:,
            category: CATEGORY_BY_OPERATION.fetch(@operation),
            **observed_details
          )
          entry.finish(status:, tokens:, cost:)
          @pending.delete(entry)
          if @on_finish
            @on_finish.call(entry)
            Accounting::Usage.instrument(entry, config: @config)
          else
            Accounting::Usage.report(entry, config: @config)
          end
        end

        def attach_to_result(result)
          result&.ruby_llm_usage_entries = entries
        end
      end
    end
  end
end
