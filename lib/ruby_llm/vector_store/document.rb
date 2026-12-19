# frozen_string_literal: true

module RubyLLM
  class VectorStore
    # A Document is one file in a VectorStore, with the provider's indexing
    # status. VectorStore#add returns one and VectorStore#documents lists
    # them.
    #
    #   document = store.add("handbook.pdf")
    #   document.status  # => :processing
    class Document
      include Support::Inspectable

      STATUSES = %i[processing ready failed].freeze # :nodoc:

      def inspect_attributes # :nodoc:
        { id: id, filename: filename, status: status }
      end

      # The provider-assigned identifier of the document.
      attr_reader :id

      # The filename the provider reports, or +nil+ when it reports none.
      attr_reader :filename

      # The document's size in bytes, when the provider reports it.
      attr_reader :byte_size

      # The indexing status: +:processing+, +:ready+, or +:failed+.
      attr_reader :status

      # The key-value pairs +file_search+ can filter on, as a Hash.
      attr_reader :attributes

      # The provider's explanation when indexing failed, or +nil+.
      attr_reader :error

      # The Time the provider added the document.
      attr_reader :created_at

      # The raw provider response data for the document, as a Hash.
      attr_reader :metadata

      def initialize(id:, status:, **attributes) # :nodoc:
        raise ArgumentError, "Unknown document status #{status.inspect}" unless STATUSES.include?(status)

        @id = id
        @status = status
        @filename = attributes[:filename]
        @byte_size = attributes[:byte_size]
        @attributes = attributes[:attributes] || {}
        @error = attributes[:error]
        @created_at = attributes[:created_at]
        @metadata = attributes[:metadata] || {}
      end

      # Returns +true+ while the provider is indexing the document.
      def processing?
        status == :processing
      end

      # Returns +true+ once the document is indexed and searchable.
      def ready?
        status == :ready
      end

      # Returns +true+ when the provider could not index the document.
      def failed?
        status == :failed
      end

      def to_s # :nodoc:
        [filename || id, error].compact.join(': ')
      end
    end
  end
end
