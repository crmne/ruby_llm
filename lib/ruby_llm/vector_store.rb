# frozen_string_literal: true

module RubyLLM
  # A VectorStore is a document index hosted by a provider, which the
  # provider's +file_search+ tool searches during a chat. Create one, add
  # documents, wait for the provider to index them, and pass the store to
  # Chat#with_provider_tools:
  #
  #   store = RubyLLM::VectorStore.create("Handbook", provider: :openai)
  #   store.add("handbook.pdf", attributes: { team: "support" })
  #   store.wait
  #
  #   chat = RubyLLM.chat(model: "gpt-5.4").with_provider_tools(file_search: store)
  #   chat.ask "How do I reset a customer's password?"
  #
  # OpenAI and Azure call these vector stores, Gemini file search stores,
  # xAI collections, and Mistral libraries. Store ids are provider-owned:
  # persist #provider alongside #id and pass both back to ::find.
  #
  # A VectorStore is unrelated to FileStore, which keeps files a chat
  # reads and writes through local tools.
  class VectorStore
    include Support::Inspectable

    def inspect_attributes # :nodoc:
      { id: id, provider: provider, name: name, document_count: document_count }
    end

    # The provider-assigned identifier, such as <tt>"vs_..."</tt> or
    # <tt>"fileSearchStores/..."</tt>.
    attr_reader :id

    # The slug of the provider that hosts the store.
    attr_reader :provider

    # The store's display name.
    attr_reader :name

    # The Time the provider created the store.
    attr_reader :created_at

    # The number of documents in the store, when the provider reports it.
    attr_reader :document_count

    # The size of the indexed documents in bytes, when the provider reports
    # it.
    attr_reader :byte_size

    # The raw provider response data for the store, as a Hash.
    attr_reader :metadata

    def initialize(id:, **attributes) # :nodoc:
      @id = id
      @provider_instance = attributes[:provider_instance]
      @provider = attributes[:provider] || @provider_instance&.slug
      @name = attributes[:name]
      @created_at = attributes[:created_at]
      @document_count = attributes[:document_count]
      @byte_size = attributes[:byte_size]
      @metadata = attributes[:metadata] || {}
    end

    # Creates a store named +name+ on the provider and returns a
    # VectorStore. When +provider:+ is omitted, the provider of the
    # configured default model is used. +provider_options:+ adds fields in
    # the provider's own vocabulary to the create request, such as
    # +expires_after:+ on OpenAI or +field_definitions:+ on xAI.
    #
    #   RubyLLM::VectorStore.create("Handbook", provider: :gemini)
    #
    def self.create(name, provider: nil, context: nil, provider_options: {})
      provider_for(provider, context).create_vector_store(name, provider_options:)
    end

    # Fetches the store with +id+ and returns a VectorStore.
    #
    #   store = RubyLLM::VectorStore.find("vs_123", provider: :openai)
    #
    def self.find(id, provider: nil, context: nil)
      provider_for(provider, context).find_vector_store(id)
    end

    # Returns every store on the provider's account, as an Array of
    # VectorStore objects.
    #
    #   RubyLLM::VectorStore.all(provider: :mistral).map(&:name)
    #
    def self.all(provider: nil, context: nil)
      provider_for(provider, context).list_vector_stores
    end

    # Adds +file+ to the store and returns its VectorStore::Document.
    # +file+ may be anything RubyLLM.upload accepts: a path, an IO object,
    # or an Attachment. +attributes:+ sets key-value pairs that
    # +file_search+ can filter on. The provider indexes the document after
    # it is added; call #wait before searching.
    #
    #   store.add("refunds.md", attributes: { team: "billing", year: 2026 })
    #
    def add(file, attributes: {})
      @provider_instance.add_vector_store_document(id, file, attributes:)
    end

    # Removes +document+, a VectorStore::Document or its id, from the store.
    # Where the document is a file in the provider's Files API (OpenAI,
    # Azure, xAI), deletes that file too, whoever uploaded it. Returns +self+.
    def remove(document)
      document_id = document.is_a?(Document) ? document.id : document
      @provider_instance.remove_vector_store_document(id, document_id)
      self
    end

    # Returns the store's documents, as an Array of VectorStore::Document
    # objects.
    def documents
      @provider_instance.list_vector_store_documents(id)
    end

    # Blocks until the provider has indexed every document, checking every
    # +interval+ seconds. Returns +self+. Raises Error when a document
    # fails to index or +timeout+ seconds pass first.
    #
    #   store.wait(timeout: 120)
    #
    def wait(timeout: 600, interval: 2)
      deadline = monotonic_time + timeout
      loop do
        listed = documents
        failed = listed.select(&:failed?)
        raise Error, "#{failed.join(', ')} failed to index in #{id}" if failed.any?
        return self if listed.none?(&:processing?) && listed.size >= reload.document_count.to_i

        remaining = deadline - monotonic_time
        raise Error, "#{id} is still indexing after #{timeout} seconds" unless remaining.positive?

        sleep [interval, remaining].min
      end
    end

    # Deletes the store from the provider, then every file its documents
    # point to in the provider's Files API (OpenAI, Azure, xAI), whoever
    # uploaded them. Returns +self+.
    def delete
      @provider_instance.delete_vector_store(id)
      self
    end

    def self.provider_for(provider, context)
      config = context&.config || RubyLLM.config
      return Provider.resolve!(provider).new(config) if provider

      Models.resolve(config.default_model, config:).last
    end
    private_class_method :provider_for

    private

    # A provider can list a new document after the store counts it, so
    # waiting compares the listing with the store's own count.
    def reload
      current = @provider_instance.find_vector_store(id)
      @name = current.name
      @document_count = current.document_count
      @byte_size = current.byte_size
      @metadata = current.metadata
      self
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
