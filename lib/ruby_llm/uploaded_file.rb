# frozen_string_literal: true

module RubyLLM
  # An UploadedFile is the metadata record for a file stored with a provider
  # through its Files API. Upload a file once with ::upload, then reuse its
  # provider id or URI, for example as a chat attachment or in a batch.
  #
  #   file = RubyLLM.upload("batch.jsonl", purpose: "batch")
  #   file.id         # => "file_..."
  #   file.filename   # => "batch.jsonl"
  #   file.byte_size  # => 1234
  #
  # File ids are provider-owned. Persist #provider alongside #id and pass it
  # back when finding, downloading, or deleting the file later. ::all lists
  # the files a provider stores.
  class UploadedFile
    include Support::Inspectable

    def inspect_attributes # :nodoc:
      { id: id, provider: provider, filename: filename, byte_size: byte_size }
    end

    # The provider-assigned file identifier, such as <tt>"file_..."</tt>.
    attr_reader :id

    # The slug of the provider that stores the file.
    attr_reader :provider

    # The filename reported by the provider.
    attr_reader :filename

    # The file size in bytes.
    attr_reader :byte_size

    # The Time the provider stored the file.
    attr_reader :created_at

    # The Time the provider will delete the file, or +nil+ if it does not
    # expire.
    attr_reader :expires_at

    # The provider-reported processing status of the file.
    attr_reader :status

    # The MIME type of the stored file. OpenAI, Azure, DeepSeek, Meta, and
    # xAI do not report one: ::upload returns the content type it sent, and
    # ::find returns +nil+.
    attr_reader :mime_type

    # The purpose the file was uploaded for, such as <tt>"batch"</tt>, when
    # the provider tracks one.
    attr_reader :purpose

    # The provider URI for the file, such as a Gemini Files API URI or a
    # <tt>gs://</tt> or <tt>s3://</tt> location for storage-backed providers.
    attr_reader :uri

    # Whether the provider allows downloading the file's content.
    attr_reader :downloadable

    # The raw provider response data for the file, as a Hash.
    attr_reader :metadata

    def initialize(id:, **attributes) # :nodoc:
      @id = id
      @provider = attributes[:provider]
      @filename = attributes[:filename]
      @byte_size = attributes[:byte_size]
      @created_at = attributes[:created_at]
      @expires_at = attributes[:expires_at]
      @status = attributes[:status]
      @mime_type = attributes[:mime_type]
      @purpose = attributes[:purpose]
      @uri = attributes[:uri]
      @downloadable = attributes[:downloadable]
      @metadata = attributes[:metadata] || {}
    end

    EXPIRY_MARGIN = 60 # :nodoc:

    # Returns +true+ once the provider's retention window for this file has
    # passed or is about to; a file expiring within the next minute cannot
    # safely serve a request. Files without a reported expiry never expire.
    def expired?
      !expires_at.nil? && expires_at <= Time.now + EXPIRY_MARGIN
    end

    # Uploads +file+ to the provider's Files API and returns an UploadedFile.
    # +file+ may be a path, an IO object, or an Attachment. When +provider:+
    # is omitted, the provider of the configured default model is used.
    # Also available as RubyLLM.upload.
    #
    #   RubyLLM::UploadedFile.upload("document.pdf", provider: :anthropic)
    #   RubyLLM::UploadedFile.upload(io, provider: :openai, purpose: "batch",
    #                                filename: "batch.jsonl")
    #
    # OpenAI, Meta, and Azure require +purpose:+. Cohere uses +purpose:+ for its
    # dataset type, such as <tt>"embed-input"</tt>.
    # Pass +expires_in:+ as a number of
    # seconds to have the provider delete the file automatically; OpenAI,
    # Meta, Anthropic, xAI, and Mistral support it, and Mistral rounds up to
    # whole hours.
    # Storage-backed providers (Vertex AI and Bedrock) store the file at
    # +uri:+ when given, otherwise at a generated object name under the
    # configured bucket. Providers that cannot carry +purpose:+,
    # +expires_in:+, or +uri:+ raise ArgumentError. +content_type:+
    # overrides the MIME type RubyLLM detects. +provider_options:+
    # carries the rest in the provider's own vocabulary: multipart form
    # fields on most providers, such as +visibility:+ on Mistral, File
    # resource fields on Gemini, such as +display_name:+, PutObject keywords
    # on Bedrock, and +create_file+ keywords on Vertex AI. RubyLLM sends them
    # as given, so the provider rejects what it does not recognize. They
    # cannot replace the file itself.
    def self.upload(file, provider: nil, context: nil, filename: nil, purpose: nil, expires_in: nil,
                    uri: nil, content_type: nil, provider_options: {})
      options = { filename:, purpose:, expires_in:, uri:, content_type: }.compact
      options[:provider_options] = provider_options unless provider_options.empty?
      provider_for(provider, context).upload_file(file, **options)
    end

    # Fetches metadata for an existing provider file by +id+ and returns an
    # UploadedFile. When +provider:+ is omitted, the provider of the
    # configured default model is used.
    #
    #   file = RubyLLM::UploadedFile.find("file_123")
    #
    def self.find(id, provider: nil, context: nil)
      provider_for(provider, context).find_file(id)
    end

    # Downloads the provider file +id+ and returns a DownloadedFile.
    # Also available as RubyLLM.download.
    #
    #   RubyLLM.download(file.id, provider: :openai).save("report.pdf")
    #
    # Not every provider allows downloads; see #downloadable. Cohere
    # downloads original uploaded bytes when preserved; generated datasets
    # return JSONL and require the optional +avro+ gem.
    def self.download(id, provider: nil, context: nil)
      DownloadedFile.new(provider_for(provider, context).download_file(id))
    end

    # Returns an Enumerator over the files stored with the provider, each an
    # UploadedFile. Pages are fetched as you iterate, so taking the first
    # few files makes only the requests those files need. When +provider:+
    # is omitted, the provider of the configured default model is used.
    #
    #   RubyLLM::UploadedFile.all(provider: :anthropic).first(10)
    #   RubyLLM::UploadedFile.all(provider: :openai).select { |file| file.purpose == "batch" }
    #
    # Storage-backed providers (Vertex AI and Bedrock) list the objects
    # under +uri:+, a bucket prefix such as <tt>gs://my-bucket/in/</tt>,
    # otherwise the objects under the configured bucket. Providers that
    # cannot carry +uri:+ raise ArgumentError. Providers without a file
    # listing raise RubyLLM::Error.
    def self.all(provider: nil, context: nil, uri: nil)
      provider_for(provider, context).list_files(uri:)
    end

    # Deletes the provider file +id+ and returns +nil+. When +provider:+ is
    # omitted, the provider of the configured default model is used.
    #
    #   RubyLLM::UploadedFile.delete("file_123", provider: :openai)
    #
    # In Rails, chats stop reusing the deleted file for their attachments
    # and upload them again when needed. Providers without file deletion
    # raise RubyLLM::Error.
    def self.delete(id, provider: nil, context: nil)
      provider_for(provider, context).delete_file(id)
      nil
    end

    # Deletes this file from its provider and returns +self+. Pass the
    # +context:+ the file was uploaded with, if any.
    #
    #   file = RubyLLM.upload("notes.pdf", provider: :anthropic)
    #   file.delete
    def delete(context: nil)
      self.class.delete(id, provider:, context:)
      self
    end

    def self.provider_for(provider, context)
      config = context&.config || RubyLLM.config

      if provider
        Provider.resolve!(provider).new(config)
      else
        Models.resolve(config.default_model, config:).last
      end
    end
    private_class_method :provider_for
  end
end
