# frozen_string_literal: true

require 'base64'
require 'pathname'
require 'uri'

module RubyLLM
  # An Attachment is a file sent to the model alongside a message. The source
  # can be a local path, an http(s) URL, an IO-like object, an ActiveStorage
  # object, or a provider-managed UploadedFile. Chat#ask builds attachments
  # for you from its +with:+ option:
  #
  #   chat.ask "What's in this image?", with: "ruby_conf.jpg"
  #
  # Build one explicitly to return a file from a Tool:
  #
  #   RubyLLM::Attachment.new(doc.download_path)
  #
  class Attachment
    include Support::Inspectable

    # The underlying source: a URI, Pathname, IO-like object, ActiveStorage
    # object, or UploadedFile.
    attr_reader :source

    # The filename given at construction or derived from the source.
    # May be +nil+.
    attr_reader :filename

    # The detected MIME type string, such as <tt>"image/png"</tt>.
    attr_reader :mime_type

    # The requested media resolution: +:low+, +:medium+, +:high+,
    # +:ultra_high+, +:original+, or +nil+ for the provider default.
    attr_reader :resolution

    # Media resolutions accepted by +resolution:+.
    RESOLUTIONS = %i[low medium high ultra_high original].freeze

    # How the model reads a video: +:static+, +:agentic+, or +nil+ for the
    # provider default.
    attr_reader :processing

    # Video processing modes accepted by +processing:+.
    PROCESSING_MODES = %i[static agentic].freeze

    ATTRIBUTE_ESCAPES = { # :nodoc:
      '&' => '&amp;', '<' => '&lt;', '>' => '&gt;', "'" => '&#39;', '"' => '&quot;'
    }.freeze
    CLOSING_FILE_TAG = %r{</(file)}i # :nodoc:

    # File extensions recognized as document attachments when the MIME type
    # alone is inconclusive.
    DOCUMENT_EXTENSIONS = %w[
      doc docx dot key numbers odp ods odt pages pot pps ppt pptx rtf xls xlsx
    ].freeze

    # :stopdoc:
    ACTIVE_STORAGE_CLASS_NAMES = %w[
      ActiveStorage::Blob
      ActiveStorage::Attachment
      ActiveStorage::Attached::One
      ActiveStorage::Attached::Many
    ].freeze
    # :startdoc:

    def self.wrap(sources, config: nil) # :nodoc:
      case sources
      when nil then []
      when Hash then sources.values.flat_map { |group| wrap(group, config:) }
      else Support::Utils.to_safe_array(sources).filter_map { |source| coerce(source, config:) }
      end
    end

    def self.coerce(source, config:) # :nodoc:
      return if source.nil? || (source.is_a?(String) && source.strip.empty?)
      return source.with_default_config(config) if source.is_a?(Attachment)
      return source.to_attachment if source.respond_to?(:to_attachment)
      return from_h(source, config:) if source.is_a?(Hash)

      new(source, config:)
    end
    private_class_method :coerce

    def self.from_h(data, config: nil) # :nodoc:
      data = data.transform_keys(&:to_sym)
      new(data.fetch(:source), filename: data[:filename], mime_type: data[:mime_type],
                               resolution: data[:resolution]&.to_sym,
                               processing: data[:processing]&.to_sym, config:)
    end

    # Creates an attachment from +source+: a file path, URL, IO-like object,
    # ActiveStorage object, or UploadedFile. Derives the filename from the
    # source when +filename:+ is not given, then detects the MIME type.
    #
    #   RubyLLM::Attachment.new("diagram.png")
    #   RubyLLM::Attachment.new(StringIO.new(data), filename: "report.pdf")
    #
    # +resolution:+ asks the provider to spend more or fewer tokens on an
    # image, video, or PDF. +:original+ requests original image detail where
    # supported, or the highest available resolution. Providers without
    # the setting ignore it.
    #
    #   RubyLLM::Attachment.new("page-3.png", resolution: :ultra_high)
    #
    # +processing:+ chooses how the model reads a video. +:static+ samples
    # frames across the whole video up front. +:agentic+ lets the model
    # navigate a long video and load only the parts it needs. Providers
    # without the setting ignore it.
    #
    #   RubyLLM::Attachment.new("lecture.mp4", processing: :agentic)
    #
    # +mime_type:+ states the file's type, for a source RubyLLM cannot tell
    # it from, such as an IO, instead of detecting it. A <tt>charset</tt>
    # says how to read binary text; #mime_type leaves parameters out. A
    # Rails attachment's type comes from its blob, so set it there for one.
    #
    #   RubyLLM::Attachment.new(io, filename: "export.csv", mime_type: "text/csv")
    #
    # +config:+ is the Configuration a URL source is downloaded with. It
    # defaults to that of the chat or operation the attachment is given to,
    # then to the global one.
    #
    # Paths and URLs must be trusted and authorized by the application.
    # They can be read or fetched during construction to detect the MIME type.
    # Validate upload parameters before passing them here: an unchecked String
    # can access local files or internal network endpoints.
    def initialize(source, filename: nil, mime_type: nil, resolution: nil, processing: nil, config: nil)
      check_option(:resolution, resolution, RESOLUTIONS)
      check_option(:processing, processing, PROCESSING_MODES)

      @config = config
      @resolution = resolution
      @processing = processing
      @source = source
      @source = source_type_cast
      @filename = filename || source_filename

      @given_mime_type = mime_type
      @mime_type = media_type(mime_type)
      determine_mime_type unless @mime_type
    end

    def config # :nodoc:
      @config || RubyLLM.config
    end

    def with_default_config(config) # :nodoc:
      @config ||= config
      self
    end

    def url? # :nodoc:
      @source.is_a?(URI) || (@source.is_a?(String) && @source.match?(%r{\Ahttps?://}i))
    end

    def provider_file? # :nodoc:
      @source.is_a?(UploadedFile)
    end

    # Files this attachment has been auto-uploaded to, keyed by provider and
    # credentials. Kept on the attachment so request-time preprocessing
    # uploads once per account while history keeps the original source.
    def provider_uploads # :nodoc:
      @provider_uploads ||= {}
    end

    # Where uploads of this attachment outlive the process: an object that
    # responds to <tt>fetch(provider:, account:)</tt>,
    # <tt>store(upload, provider:, account:)</tt>, and
    # <tt>forget(id, provider:, account:)</tt>. The Rails integration sets
    # one for files kept in Active Storage.
    attr_accessor :provider_file_store # :nodoc:

    # Returns the key of the Active Storage blob that keeps this
    # attachment, or +nil+, from the block given to #find_blob_key the
    # first time something asks.
    def blob_key # :nodoc:
      return unless @find_blob_key

      @blob_key = @find_blob_key.call unless defined?(@blob_key)
      @blob_key
    end

    # Names how to find #blob_key, unless that is already named. The Rails
    # integration calls it for each attachment it stores.
    def find_blob_key(&block) # :nodoc:
      @find_blob_key ||= block
    end

    def provider_file_id # :nodoc:
      @source.id if provider_file?
    end

    def provider_file_uri # :nodoc:
      @source.uri if provider_file?
    end

    def path? # :nodoc:
      !provider_file? && (@source.is_a?(Pathname) || (@source.is_a?(String) && !url?))
    end

    def io_like? # :nodoc:
      @source.respond_to?(:read) && !path? && !url? && !active_storage? && !provider_file?
    end

    def active_storage? # :nodoc:
      ACTIVE_STORAGE_CLASS_NAMES.any? { |class_name| source_is_a?(class_name) }
    end

    # Returns the raw bytes of the attachment, fetching or reading the source
    # on the first call. Text content is returned as UTF-8.
    #
    # Raises RubyLLM::Error if the attachment is a provider-managed file,
    # which has no local content.
    def content
      if provider_file?
        raise Error, "Provider-managed file #{provider_file_id} cannot be read as inline attachment content"
      end

      load_content if !defined?(@content) || @content.nil?
      normalize_text_encoding
      @content
    end

    def encoded # :nodoc:
      Base64.strict_encode64(content)
    end

    def for_llm # :nodoc:
      case type
      when :text
        "<file name='#{escape_attribute(filename)}' mime_type='#{escape_attribute(mime_type)}'>" \
        "#{content.to_s.gsub(CLOSING_FILE_TAG, '<\/\1')}</file>"
      else
        data_uri
      end
    end

    def url_or_data_uri # :nodoc:
      url? ? @source.to_s : data_uri
    end

    # Returns the attachment category as a Symbol: +:image+, +:video+,
    # +:audio+, +:pdf+, +:text+, +:document+, or +:unknown+.
    def type
      return :image if image?
      return :video if video?
      return :audio if audio?
      return :pdf if pdf?
      return :text if text?
      return :document if document?

      :unknown
    end

    # Returns whether the attachment is an image.
    def image?
      RubyLLM::Files::MimeType.image? mime_type
    end

    # Returns whether the attachment is a video.
    def video?
      RubyLLM::Files::MimeType.video? mime_type
    end

    # Returns whether the attachment is audio.
    def audio?
      RubyLLM::Files::MimeType.audio? mime_type
    end

    def format # :nodoc:
      case mime_type
      when 'audio/mpeg'
        'mp3'
      when 'audio/wav', 'audio/wave', 'audio/x-wav'
        'wav'
      else
        mime_type.split('/').last
      end
    end

    # Returns whether the attachment is a PDF.
    def pdf?
      RubyLLM::Files::MimeType.pdf? mime_type
    end

    # Returns whether the attachment is a non-PDF, non-text document format
    # such as Word or Excel, judged by MIME type or file extension.
    def document?
      return false if pdf? || text?

      RubyLLM::Files::MimeType.document?(mime_type) || DOCUMENT_EXTENSIONS.include?(extension)
    end

    def extension # :nodoc:
      extension = File.extname(filename.to_s).delete_prefix('.').downcase
      extension.empty? ? nil : extension
    end

    # Returns whether the attachment is textual, like source code or CSV.
    def text?
      RubyLLM::Files::MimeType.text? mime_type
    end

    # Returns whether the attachment holds only the start of a text, the
    # way a chat with a file store sends a file longer than its inline
    # limit (see Chat#with_file_store). The whole file stays in the chat's
    # files, and the text says where. An attachment you make is never
    # partial.
    def partial?
      @partial == true
    end

    def mark_partial # :nodoc:
      @partial = true
      self
    end

    def to_h # :nodoc:
      { type: type, source: @source, filename: filename, mime_type: @given_mime_type, resolution: resolution,
        processing: processing }.compact
    end

    def byte_size # :nodoc:
      file_byte_size || loaded_byte_size || content_byte_size
    end

    private

    def escape_attribute(value)
      value.to_s.gsub(/[&<>'"]/, ATTRIBUTE_ESCAPES)
    end

    def check_option(name, value, allowed)
      return if value.nil? || allowed.include?(value)

      raise ArgumentError, "#{name} must be one of #{allowed.join(', ')}, got #{value.inspect}"
    end

    def data_uri
      "data:#{mime_type};base64,#{encoded}"
    end

    def file_byte_size
      return @source.byte_size if provider_file?
      return File.size(@source) if path?

      active_storage_byte_size || io_byte_size
    end

    def active_storage_byte_size
      blob = active_storage_blob
      blob.byte_size if blob.respond_to?(:byte_size)
    end

    def io_byte_size
      return unless io_like?

      return @source.size if @source.respond_to?(:size)

      @source.stat.size if @source.respond_to?(:stat) && @source.stat.respond_to?(:size)
    end

    def loaded_byte_size
      @content.bytesize if defined?(@content) && @content
    end

    def content_byte_size
      return nil if url?

      content&.bytesize
    end

    def load_content
      if url?
        fetch_content
      elsif path?
        load_content_from_path
      elsif active_storage?
        load_content_from_active_storage
      elsif io_like?
        load_content_from_io
      else
        RubyLLM.logger.warn "Source is neither a URL, path, ActiveStorage, nor IO-like: #{@source.class}"
        nil
      end
    end

    # Text content loaded as binary is retagged so payloads serialize as
    # UTF-8. An IO can return text already tagged, with bytes its encoding
    # does not allow.
    def normalize_text_encoding
      return unless text? && @content.is_a?(String)

      @content = decoded_text(@content) if @content.encoding == Encoding::ASCII_8BIT
      @content = @content.scrub unless @content.valid_encoding?
    end

    def decoded_text(bytes)
      charsets = [@given_mime_type, source_mime_type].filter_map { |type| type.to_s[/charset="?([^";\s]+)/i, 1] }
      charset = charsets.first || Encoding::UTF_8
      bytes.dup.force_encoding(charset).encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
    rescue ArgumentError, EncodingError
      bytes.dup.force_encoding(Encoding::UTF_8)
    end

    def media_type(mime_type)
      type = mime_type.to_s.split(';').first.to_s.strip.downcase
      return if type.empty?

      type == 'audio/x-wav' ? 'audio/wav' : type
    end

    def determine_mime_type
      if (normalized = media_type(source_mime_type))
        return @mime_type = normalized
      end

      @mime_type = RubyLLM::Files::MimeType.for(url? ? nil : @source, name: @filename)
      @mime_type = content_mime_type if @mime_type == 'application/octet-stream'
      @mime_type = media_type(@mime_type)
    end

    def source_mime_type
      return provider_file_mime_type if provider_file?
      return active_storage_content_type if active_storage?

      nil
    end

    # An IO's bytes were examined already, so it isn't read in full for a
    # second look.
    def content_mime_type
      io_like? ? @mime_type : RubyLLM::Files::MimeType.for(content)
    end

    def fetch_content
      @content = Transport::Connection.download(@source, config)
    end

    def load_content_from_path
      @content = File.binread(@source)
    end

    def load_content_from_io
      @source.rewind if @source.respond_to? :rewind
      @content = @source.read
    end

    def load_content_from_active_storage
      @content = active_storage_blob&.download
    end

    def source_type_cast
      if url?
        URI(@source)
      elsif path?
        Pathname.new(@source)
      else
        @source
      end
    end

    def source_filename
      if url?
        File.basename(@source.path).delete('/')
      elsif provider_file?
        @source.filename.to_s
      elsif path?
        @source.basename.to_s
      elsif io_like?
        extract_filename_from_io
      elsif active_storage?
        extract_filename_from_active_storage
      end
    end

    def extract_filename_from_io
      if defined?(ActionDispatch::Http::UploadedFile) && @source.is_a?(ActionDispatch::Http::UploadedFile)
        @source.original_filename.to_s
      elsif @source.respond_to?(:path)
        File.basename(@source.path).to_s
      else
        'attachment'
      end
    end

    def extract_filename_from_active_storage
      active_storage_blob&.filename&.to_s || 'attachment'
    end

    def active_storage_content_type
      active_storage_blob&.content_type
    end

    def provider_file_mime_type
      media_type(@source.mime_type) || RubyLLM::Files::MimeType.for(name: @source.filename)
    end

    def active_storage_blob
      return @source if source_is_a?('ActiveStorage::Blob')
      return @source.blob if source_is_a?('ActiveStorage::Attachment')
      return @source.blob if source_is_a?('ActiveStorage::Attached::One')

      @source.blobs.first if source_is_a?('ActiveStorage::Attached::Many')
    end

    def source_is_a?(class_name)
      klass = RubyLLM::Support::Utils.safe_constantize(class_name)
      klass ? @source.is_a?(klass) : false
    end

    def inspect_attributes # :nodoc:
      { filename: filename, mime_type: mime_type, resolution: resolution, processing: processing, source: @source }
    end
  end
end
