# frozen_string_literal: true

require 'fileutils'
require 'find'

module RubyLLM
  class FileStore
    # Keeps files in a folder on disk, created when missing. Files someone
    # puts in the folder are the chat's files too. Hidden files and
    # folders, whose names start with a dot, are left out, and symbolic
    # links are never followed. Code execution runs in the folder itself
    # and can change anything in it, so give each store a folder of its
    # own.
    #
    #   chat.with_file_store("tmp/chats/42")
    #
    class Directory < FileStore
      OPEN_FLAGS = File::RDONLY | File::BINARY | (defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0)
      WRITE_FLAGS = File::WRONLY | File::CREAT | File::EXCL | File::BINARY
      private_constant :OPEN_FLAGS, :WRITE_FLAGS

      # The folder holding the files, as an absolute path.
      attr_reader :root

      # Creates a store for the folder +root+.
      def initialize(root)
        super()
        FileUtils.mkdir_p(root)
        @root = File.realpath(root)
      end

      # Returns #root: code execution runs in this folder.
      def local_root # :nodoc:
        root
      end

      # Returns the files inside the folder +prefix+, or every file.
      def list(prefix = nil)
        start = prefix.to_s.empty? ? root : full_path(FileStore.path(prefix))
        return [self[prefix]].compact unless File.lstat(start).directory?

        walk(start).sort_by(&:path)
      rescue SystemCallError
        []
      end

      # Returns the StoredFile at +path+, or +nil+.
      def [](path)
        full = full_path(FileStore.path(path))
        stat = File.lstat(full)
        stored_file(full, stat) if stat.file?
      rescue SystemCallError
        nil
      end

      # Returns the content of the file at +path+.
      def read(path)
        path = FileStore.path(path)
        full = full_path(path)
        refuse_link(full)
        File.open(full, OPEN_FLAGS) do |file|
          refuse_link(full)
          file.read.b
        end
      rescue SystemCallError
        raise FileNotFoundError, "No file at #{path}"
      end

      # Writes +content+ to +path+ and returns its StoredFile. Raises
      # ArgumentError when +path+ is a folder.
      def write(path, content, content_type: nil)
        path = FileStore.path(path)
        file = with_lock { write_file(path, content) }
        content_type ? StoredFile.new(**file.to_h, content_type:) : file
      end

      # Deletes the file at +path+ and returns its StoredFile, or +nil+.
      def delete(path)
        path = FileStore.path(path)
        with_lock do
          refuse_folder(path) if folder?(path)

          file = self[path]
          File.delete(full_path(path)) if file
          file
        end
      end

      # Deletes the folder +path+ with everything in it, hidden files
      # included, and returns the deleted StoredFile objects. Links are
      # removed, never followed.
      def delete_folder(path)
        path = FileStore.path(path)
        with_lock do
          refuse_file(path) if self[path]
          next [] unless folder?(path)

          full = full_path(path)
          walk(full).sort_by(&:path).tap { FileUtils.rm_r(full) }
        end
      end

      # Runs the block with the store locked, against other threads and,
      # through a lock on #root, other processes, and returns its value.
      def with_lock
        super do
          next yield if @locked

          File.open(root, File::RDONLY) do |folder|
            folder.flock(File::LOCK_EX)
            @locked = true
            yield
          ensure
            @locked = false
          end
        end
      end

      private

      def write_file(path, content)
        raise ArgumentError, "#{path} is a folder, not a file" if folder?(path)

        full = full_path(path)
        make_room(full)
        temporary = File.join(File.dirname(full), ".#{SecureRandom.hex(16)}.tmp")
        File.open(temporary, WRITE_FLAGS, binmode: true) do |io|
          content.respond_to?(:read) ? IO.copy_stream(content, io) : io.write(content)
        end
        rename(temporary, full)
        stored_file(full, File.lstat(full))
      ensure
        FileUtils.rm_f(temporary) if temporary
      end

      def rename(from, to)
        File.rename(from, to)
      rescue IOError => e
        raise unless e.message.end_with?(Errno::ENAMETOOLONG.new.message)

        raise Errno::ENAMETOOLONG, File.basename(to)
      end

      def full_path(path)
        parent = root
        path.split('/').each do |part|
          if part.start_with?('.') || linked_folder?(parent)
            raise ArgumentError, "#{path} is not inside the chat's files"
          end

          parent = File.join(parent, part)
        end
        parent
      end

      def linked_folder?(path)
        File.symlink?(path) && File.directory?(path)
      end

      def walk(start)
        files = []
        Find.find(start) do |path|
          next if path == root

          Find.prune if File.basename(path).start_with?('.')
          stat = File.lstat(path)
          files << stored_file(path, stat) if stat.file?
        rescue Errno::ENOENT, Errno::ENOTDIR
          next
        end
        files
      end

      def make_room(full)
        parent = root
        File.dirname(full).delete_prefix(root).split('/').reject(&:empty?).each do |part|
          parent = File.join(parent, part)
          File.delete(parent) if File.symlink?(parent) || File.file?(parent)
        end
        FileUtils.mkdir_p(File.dirname(full))
      end

      def folder?(path)
        File.lstat(full_path(path)).directory?
      rescue SystemCallError
        false
      end

      def file_content_type(full, path)
        type = FileStore.content_type_for(path, '')
        return type unless type == 'application/octet-stream'

        File.open(full, sniff_flags) { |io| io.stat.file? ? Files::MimeType.for(io, name: path) : type }
      rescue SystemCallError
        type
      end

      # Where File::NOFOLLOW is missing, as on Windows, opening a file
      # follows a link, so the path is checked before and after.
      def refuse_link(full)
        raise Errno::ELOOP, full if File.lstat(full).symlink?
      end

      # Windows defines File::NONBLOCK as File::WRONLY.
      def sniff_flags
        File::NONBLOCK.anybits?(File::WRONLY | File::RDWR) ? OPEN_FLAGS : OPEN_FLAGS | File::NONBLOCK
      end

      def stored_file(full, stat)
        path = full.delete_prefix("#{root}/")
        StoredFile.new(path:, byte_size: stat.size, content_type: file_content_type(full, path),
                       updated_at: stat.mtime)
      end
    end
  end
end
