# frozen_string_literal: true

require 'stringio'
require 'tempfile'

module RubyLLM
  module ActiveRecord
    # Keeps a persisted chat's files in +ruby_llm_chat_files+, with their
    # content in Active Storage, so they live on whatever service Active
    # Storage uses: a disk now, a bucket later. A persisted chat uses one
    # when ChatFiles#with_file_store is given no store.
    #
    #   chat.with_file_store
    #   chat.file_store.list
    #
    # The store writes files for the chat's owner, the record
    # <tt>acts_as_chat owner:</tt> names or one set with
    # ChatMethods#with_owner, and sees only their files and the files
    # without an owner, so in a chat several people share, one person's
    # tool results stay theirs:
    #
    #   chat.with_owner(Current.user).with_file_store
    #
    # Each attachment is kept once. The row names the Active Storage blob
    # it came from in its +source_blob_key+ column, so the file stays that
    # attachment's in every process, whatever its content or path become,
    # and another upload with the same name and content gets a file of its
    # own.
    #
    # What the model last read of a file is kept in the row's
    # +read_digest+ column, so it holds across processes, and #with_lock
    # locks the chat's row. Converted text is kept in the row's +text+
    # column. Encrypt it, like
    # anything else the model reads, with
    # <tt>RubyLLM::ActiveRecord::ChatFile.encrypts :text</tt>.
    class FileStore < RubyLLM::FileStore
      # The chat record the files belong to.
      attr_reader :chat

      # Creates a store for the files of the +chat+ record, writing them for
      # +owner+ when given, and otherwise for the chat's owner.
      #
      # Raises ArgumentError when +chat+ is not an +acts_as_chat+ record,
      # and ConfigurationError when Active Storage is not loaded.
      def initialize(chat, owner: nil)
        unless chat.is_a?(ChatFiles)
          raise ArgumentError, "#{self.class} needs an acts_as_chat record, not #{chat.class}"
        end
        unless ChatFile.respond_to?(:reflect_on_attachment) && ChatFile.reflect_on_attachment(:file)
          raise ConfigurationError, "#{self.class} needs Active Storage. " \
                                    'Load it with require "active_storage/engine" in config/application.rb, ' \
                                    'then run bin/rails active_storage:install and bin/rails db:migrate.'
        end

        super()
        @chat = chat
        @owner = owner
      end

      # Returns the owner the store writes files for: the one it was
      # created with, or else the chat's owner when that is a record.
      # Returns +nil+ when there is neither.
      def owner
        return @owner unless @owner.nil?

        owner = @chat.to_llm.owner
        owner if owner.is_a?(::ActiveRecord::Base)
      end

      # Returns the files inside the folder +prefix+, or every file.
      def list(prefix = nil)
        rows = prefix.present? ? rows_in_folder(path(prefix)) : visible.includes(:owner).order(:path, :id).to_a
        preferred(rows).map(&:to_stored_file)
      end

      # Returns the StoredFile at +path+, or +nil+.
      def [](path)
        row(path)&.to_stored_file
      end

      # Returns the content of the file at +path+.
      def read(path)
        record = row(path) || raise(FileNotFoundError, "No file at #{path(path)}")
        record.file.download.b
      end

      # Writes +content+ to +path+ and returns its StoredFile.
      def write(path, content, content_type: nil)
        path = path(path)
        rewindable(content) do |io|
          type = content_type || RubyLLM::FileStore.content_type_for(path, io)
          digest = RubyLLM::FileStore.digest(io)
          io.rewind
          upload(path, io, type) do |blob|
            save(path, blob.byte_size, type, digest) { |record| record.file.attach(blob) }
          end
        end
      end

      # Deletes the file at +path+ and returns its StoredFile, or +nil+. A
      # store with an owner deletes only that owner's files.
      def delete(path)
        path = path(path)
        with_lock do
          record = owned.find_by(path:)
          refuse_folder(path) if record.nil? && rows_in_folder(path).any? { |row| row.path != path }
          record&.destroy
          record&.to_stored_file
        end
      end

      # Deletes everything inside the folder +path+ and returns the deleted
      # StoredFile objects. A store with an owner deletes only that
      # owner's files.
      def delete_folder(path)
        path = path(path)
        with_lock do
          refuse_file(path) if row(path)

          rows_in_folder(path, owned).each(&:destroy).map(&:to_stored_file)
        end
      end

      # Returns the digest of what the model last read at +path+, from the
      # file's row, or +nil+.
      def read_digest(path) # :nodoc:
        return super unless read_digests?

        row(path)&.read_digest
      end

      # Keeps +digest+ as what the model read at +path+, in the file's row.
      def record_read(path, digest) # :nodoc:
        return super unless read_digests?

        row(path)&.update_columns(read_digest: digest)
      end

      # Runs the block in a transaction that locks the chat's row, past
      # the query cache, so other processes wait for it.
      def with_lock
        super do
          ChatFile.uncached do
            ChatFile.transaction do
              lock_chat
              yield
            end
          end
        end
      end

      # Returns the text kept for +file+, or +nil+.
      def cached_text(file) # :nodoc:
        record = row(file.path)
        return unless record&.has_attribute?(:text)

        record.text if record.digest == file.digest && record.content_type == file.content_type
      end

      # Keeps +text+ for +file+ in its row.
      def cache_text(file, text) # :nodoc:
        record = row(file.path)
        return unless record&.has_attribute?(:text)

        ChatFile.where(id: record.id, digest: file.digest, content_type: file.content_type).update_all(text:)
      end

      # Returns the file an attachment was kept in, found by the blob it
      # came from before its content is downloaded, or keeps it.
      def store_attachment(attachment) # :nodoc:
        key = source_key(attachment)
        return super unless key

        with_lock { existing_source(key) } || super
      end

      private

      # Active Storage reads an IO from its start, so one that cannot
      # rewind, or stands past its start, is copied to a tempfile first.
      def rewindable(content)
        return yield StringIO.new(content.to_s.b) unless content.respond_to?(:read)
        return yield content if at_start?(content)

        Tempfile.create('ruby_llm-file-', binmode: true) do |copy|
          IO.copy_stream(content, copy)
          copy.rewind
          yield copy
        end
      end

      def at_start?(io)
        %i[rewind pos].all? { |method| io.respond_to?(method) } && io.pos.zero?
      rescue Errno::ESPIPE, Errno::EPIPE
        false
      end

      def read_digests?
        ChatFile.column_names.include?('read_digest')
      end

      def sources?
        ChatFile.column_names.include?('source_blob_key')
      end

      def locate_attachment(attachment, name, content, digest)
        key = source_key(attachment)
        return super unless key

        with_lock do
          found = existing_source(key)
          found ? [found, found.path] : super
        end
      end

      def reuse?(file, attachment, content, digest)
        return false unless super

        key = source_key(attachment)
        !key || !sources? || claim_source?(row(file.path), key)
      end

      def existing_source(key)
        found = stored_from(key)
        return unless found && row(found.path) == found
        return if sources? && !found.source_blob_key && !claim_source?(found, key)

        found.to_stored_file
      end

      # Rows kept before +source_blob_key+ existed are found by the blob
      # they still share with their attachment.
      def stored_from(key)
        return sourced(key) || by_blob(visible.where(source_blob_key: nil), key) if sources?

        by_blob(visible, key)
      end

      def by_blob(scope, key)
        scope.joins(:file_blob).find_by(active_storage_blobs: { key: })
      end

      def sourced(key)
        rows = visible.where(source_blob_key: key).order(:id).to_a
        rows.find(&:owner_id) || rows.first
      end

      def claim_source?(record, key)
        ChatFile.where(id: record.id, source_blob_key: nil).update_all(source_blob_key: key) == 1
      end

      def rows_in_folder(folder, scope = visible)
        inside(folder, scope).includes(:owner).order(:path, :id)
                             .select { |row| RubyLLM::FileStore.inside?(row.path, folder) }
      end

      def folder?(path)
        rows_in_folder(path).any? { |row| row.path != path }
      end

      # A slow upload would hold up every writer waiting for the lock, so
      # the content is uploaded before the lock is taken.
      def prepare_attachment(path, attachment, content)
        return super if blob_of(attachment)

        upload(path, StringIO.new(content), attachment.mime_type) do |blob|
          file = yield RubyLLM::Attachment.new(blob, mime_type: attachment.mime_type)
          blob.update_columns(filename: file.filename) if file && file.path != path
          file
        end
      end

      # Yields the blob in a savepoint, since PostgreSQL accepts no query
      # in a failed transaction, and removes it unless the block returns
      # the file that keeps it.
      def upload(path, io, type)
        blob = ::ActiveStorage::Blob.create_and_upload!(io:, filename: File.basename(path),
                                                        content_type: type, identify: false)
        file = ChatFile.transaction(requires_new: true) { yield blob }
      ensure
        blob&.purge unless file
      end

      def write_attachment(path, attachment, content)
        blob = blob_of(attachment)
        return super unless blob

        save(path, blob.byte_size, attachment.mime_type, RubyLLM::FileStore.digest(content)) do |record|
          record.file.attach(blob)
          record.source_blob_key = blob.key if sources?
        end
      end

      def save(path, byte_size, content_type, digest)
        ChatFile.uncached do
          ChatFile.transaction do
            lock_chat
            refuse_write_over_folder(path) if folder?(path)
            record = owned.lock.find_or_initialize_by(path:)
            record.assign_attributes(byte_size:, content_type:, digest:)
            record.text = nil if record.has_attribute?(:text)
            yield record
            record.save!
            record.to_stored_file
          end
        end
      end

      # SQLite has no row locks, and a deferred transaction that reads
      # first fails when it later writes beside another writer, so it takes
      # the write lock at once with a no-op update.
      def lock_chat
        key = @chat.class.primary_key
        scope = @chat.class.unscoped.where(key => @chat.id)
        return scope.lock.pick(key) unless @chat.class.connection.adapter_name.match?(/sqlite/i)

        column = @chat.class.connection.quote_column_name(key)
        scope.update_all("#{column} = #{column}")
      end

      def row(path)
        preferred(visible.where(path: path(path)).order(:id).to_a).first
      end

      def preferred(records)
        records.group_by(&:path).values.map { |same| same.find(&:owner_id) || same.first }
      end

      def rows
        ChatFile.where(chat: @chat)
      end

      def visible
        shared = rows.where(owner_type: nil, owner_id: nil)
        owner ? shared.or(rows.where(owner:)) : shared
      end

      def owned
        owner ? rows.where(owner:) : rows.where(owner_type: nil, owner_id: nil)
      end

      def inside(folder, scope = visible)
        inside = "#{ChatFile.sanitize_sql_like(folder, '!')}/%"
        scope.where("path = :folder OR path LIKE :inside ESCAPE '!'", folder:, inside:)
      end

      def path(name)
        RubyLLM::FileStore.path(name)
      end

      def blob_of(attachment)
        source = attachment.source
        return source if defined?(::ActiveStorage::Blob) && source.is_a?(::ActiveStorage::Blob)

        return source.blob if source.respond_to?(:blob) && source.blob.is_a?(::ActiveStorage::Blob)

        ::ActiveStorage::Blob.find_by(key: attachment.blob_key) if attachment.blob_key
      end

      def source_key(attachment)
        attachment.blob_key || blob_of(attachment)&.key
      end
    end
  end
end
