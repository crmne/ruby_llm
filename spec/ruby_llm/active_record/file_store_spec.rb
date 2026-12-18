# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::FileStore do
  include_context 'with configured RubyLLM'

  let(:chat) { Chat.create!(model: model_for(:openai)) }
  let(:store) { described_class.new(chat) }
  let(:image_path) { File.expand_path('../../fixtures/ruby.png', __dir__) }

  it_behaves_like 'a file store'
  it_behaves_like 'a file store that streams what it writes'

  def answer(content)
    RubyLLM::Message.new(role: :assistant, content:, input_tokens: 1, output_tokens: 1)
  end

  it 'keeps rows in ruby_llm_chat_files with their content in Active Storage' do
    store.write('notes/plan.md', '# Plan')

    row = chat.ruby_llm_chat_files.sole
    expect(row).to have_attributes(path: 'notes/plan.md', byte_size: 6, content_type: 'text/markdown',
                                   digest: Digest::SHA256.hexdigest('# Plan'))
    expect(row.file.download).to eq('# Plan')
    expect(row.to_stored_file).to have_attributes(path: 'notes/plan.md', updated_at: row.updated_at)
  end

  it 'uses an explicitly stored type when converting an extensionless file' do
    config = RubyLLM::Configuration.new
    config.file_converters['application/x-subrip'] = ->(attachment) { "Converted: #{attachment.content}" }
    store.write('captions', 'Hello', content_type: 'application/x-subrip')

    expect(store.attachment('captions').mime_type).to eq('application/x-subrip')
    expect(store.text('captions', config:)).to eq('Converted: Hello')
  end

  it 'keeps the digest of an IO it streams, wherever the IO stands' do
    png = File.binread(image_path)
    reader, writer = IO.pipe.each(&:binmode)
    writer.write(png)
    writer.close

    store.write('pipe.png', reader)
    File.open(image_path, 'rb') { |io| store.write('file', ChunkedReader.new(io)) }

    expect(store.list.map(&:digest)).to eq([Digest::SHA256.hexdigest(png)] * 2)
    expect(store.list.map(&:content_type)).to eq(['image/png'] * 2)
  ensure
    reader&.close
  end

  it 'copies a pipe whose position raises a broken pipe, as JRuby does' do
    png = File.binread(image_path)
    reader, writer = IO.pipe.each(&:binmode)
    writer.write(png)
    writer.close
    allow(reader).to receive(:pos).and_raise(Errno::EPIPE)

    store.write('pipe.png', reader)

    expect(store.list.map(&:digest)).to eq([Digest::SHA256.hexdigest(png)])
  ensure
    reader&.close
  end

  it 'uploads an IO at its start to Active Storage as it is' do
    allow(ActiveStorage::Blob).to receive(:create_and_upload!).and_call_original

    File.open(image_path, 'rb') do |io|
      store.write('logo.png', io)

      expect(ActiveStorage::Blob).to have_received(:create_and_upload!).with(hash_including(io:))
    end
  end

  it 'keeps the content type it is given in Active Storage, without identifying the content' do
    store.write('logo.txt', File.binread(image_path), content_type: 'text/plain')

    expect(chat.ruby_llm_chat_files.sole.file.content_type).to eq('text/plain')
  end

  it 'keeps converted text in the row until the file changes' do
    store.write('notes.md', 'ORCHID-97')
    store.text('notes.md')
    expect(chat.ruby_llm_chat_files.sole.text).to eq('ORCHID-97')

    store.write('notes.md', 'BLUE-LANTERN-42')
    expect(chat.ruby_llm_chat_files.sole.text).to be_nil
    expect(described_class.new(chat).text('notes.md')).to eq('BLUE-LANTERN-42')
  end

  it 'keeps no text for a version of the file it no longer has' do
    stale = store.write('notes.md', 'old')
    current = store.write('notes.md', 'new')
    store.cache_text(stale, 'old text')
    expect(chat.ruby_llm_chat_files.sole.text).to be_nil

    store.cache_text(current, 'new text')
    expect(store.cached_text(current)).to eq('new text')
    expect(store.cached_text(stale)).to be_nil

    store.delete(current.path)
    store.cache_text(current, 'late conversion')
    expect(store.cached_text(current)).to be_nil
  end

  it 'discards a conversion when another writer replaces the bytes after the cache lookup' do
    file = store.write('notes.md', 'old')
    allow(store).to receive(:row).and_wrap_original do |lookup, path|
      lookup.call(path).tap { write_elsewhere(path, 'new').value }
    end

    store.cache_text(file, 'old')

    expect(chat.ruby_llm_chat_files.sole.text).to be_nil
    expect(described_class.new(chat).text(file.path)).to eq('new')
  end

  it 'only uses converted text for the content type that produced it' do
    config = RubyLLM::Configuration.new
    config.file_converters['application/x-subrip'] = ->(attachment) { "Caption: #{attachment.content}" }
    plain = store.write('captions', 'Hello', content_type: 'text/plain')
    store.write('captions', 'Hello', content_type: 'application/x-subrip')

    store.cache_text(plain, 'Hello')
    expect(described_class.new(chat).text('captions', config:)).to eq('Caption: Hello')
    expect(store.cached_text(plain)).to be_nil
  end

  it 'only updates the preferred row when shared and owned files have the same version' do
    shared = store.write('notes.md', 'same')
    owned = described_class.new(chat, owner: chat)
    file = owned.write('notes.md', 'same')

    owned.cache_text(file, 'converted')

    expect(owned.cached_text(file)).to eq('converted')
    expect(store.cached_text(shared)).to be_nil
  end

  it 'remembers what the model read in the row, for every store of the chat' do
    store.write('notes.md', 'one')
    store.record_read('notes.md', 'abc123')

    expect(chat.ruby_llm_chat_files.sole.read_digest).to eq('abc123')
    expect(described_class.new(chat).read_digest('notes.md')).to eq('abc123')
    expect(described_class.new(Chat.create!(model: model_for(:openai))).read_digest('notes.md')).to be_nil
  end

  it 'locks the chat and reads past the query cache inside with_lock' do
    store.write('notes.md', 'one')
    RubyLLM::ActiveRecord::ChatFile.cache do
      store['notes.md']
      write_elsewhere('notes.md', 'theirs').join

      expect(store.with_lock { store.read('notes.md') }).to eq('theirs')
    end
  end

  it 'uploads the content before the transaction that writes the row commits' do
    RubyLLM::ActiveRecord::ChatFile.transaction do
      store.write('notes.md', 'one')

      key = chat.ruby_llm_chat_files.sole.file.key
      expect(ActiveStorage::Blob.service.exist?(key)).to be(true)
    end
    expect(store.read('notes.md')).to eq('one')
  end

  it 'applies concurrent edits of one file from two processes one after the other' do
    if Chat.connection.adapter_name.match?(/sqlite/i) && ActiveRecord.version < Gem::Version.new('8.0')
      skip 'Before Rails 8.0, SQLite waits for a lock holding the GVL, so threads in one process cannot take turns'
    end

    store.write('plan.md', "a\nb\n")
    store.record_read('plan.md', RubyLLM::FileStore.digest("a\nb\n"))
    allow_any_instance_of(described_class).to receive(:read).and_wrap_original do |original, *arguments| # rubocop:disable RSpec/AnyInstance
      original.call(*arguments).tap { sleep 0.1 }
    end

    edits = [%w[a A], %w[b B]].map do |old_text, new_text|
      Thread.new do
        Chat.connection_pool.with_connection do
          Chat.find(chat.id).with_file_store.to_llm.tools[:edit_file].call(path: 'plan.md', old_text:, new_text:)
        end
      end
    end

    expect(edits.map(&:value)).to all(start_with('Replaced 1'))
    expect(described_class.new(chat).read('plan.md')).to eq("A\nB\n")
  end

  it 'keeps the files an edit wrote, and says so, when a later write fails' do
    tools = chat.with_file_store.to_llm.tools
    files = chat.file_store
    %w[a.md b.md].each do |path|
      files.write(path, 'one')
      tools[:read_file].call(path:)
    end
    allow(files).to receive(:write).and_wrap_original do |original, path, content|
      raise RubyLLM::FileStoreFullError, 'The files are full.' if path == 'b.md'

      original.call(path, content)
    end

    expect(tools[:edit_file].call(edits: [{ path: 'a.md', old_text: 'one', new_text: 'two' },
                                          { path: 'b.md', old_text: 'one', new_text: 'two' }]))
      .to eq(error: 'The files are full. These files already changed: a.md.')
    expect(described_class.new(chat).read('a.md')).to eq('two')
  end

  context 'with a text attachment the model saw whole' do
    let(:notes) { RubyLLM::Attachment.new(StringIO.new('one'), filename: 'notes.txt') }

    before do
      chat.with_file_store
      llm = chat.to_llm
      allow(llm.provider).to receive(:complete).and_return(answer('Done'))
      llm.add_message(role: :user, content: 'Look', attachments: [notes])
      llm.complete
    end

    def edit_after_reload(old_text)
      Chat.find(chat.id).with_file_store.to_llm.tools[:edit_file].call(path: 'notes.txt', old_text:, new_text: 'two')
    end

    it 'counts as read after a reload' do
      expect(edit_after_reload('one')).to eq('Replaced 1 occurrence in notes.txt.')
    end

    it 'still refuses after a reload once the file changes' do
      described_class.new(chat).write('notes.txt', 'theirs')

      expect(edit_after_reload('theirs')).to eq(error: 'notes.txt changed since you read it. Read it again.')
    end
  end

  it 'lets the model change a file it read before the chat was reloaded' do
    chat.with_file_store.file_store.write('notes.md', 'one')
    chat.to_llm.tools[:read_file].call(path: 'notes.md')
    reloaded = Chat.find(chat.id).with_file_store

    expect(reloaded.to_llm.tools[:edit_file].call(path: 'notes.md', old_text: 'one', new_text: 'two'))
      .to eq('Replaced 1 occurrence in notes.md.')
  end

  it 'declares its attachment once' do
    allow(RubyLLM::ActiveRecord::ChatFile).to receive(:has_one_attached)

    RubyLLM::ActiveRecord::ChatFile.declare_attachments

    expect(RubyLLM::ActiveRecord::ChatFile).not_to have_received(:has_one_attached)
  end

  it 'removes the upload of a write it refuses over a folder' do
    store.write('reports/q3.md', 'Q3')

    expect { expect { store.write('reports', 'oops') }.to raise_error(ArgumentError, /is a folder/) }
      .not_to change(ActiveStorage::Blob, :count)
  end

  { 'write' => ->(store) { store.write('notes.txt', 'one') },
    'store_attachment' => lambda { |store|
      store.store_attachment(RubyLLM::Attachment.new(StringIO.new('one'), filename: 'notes.txt'))
    } }.each do |name, storing|
    it "rolls the row back before it removes the upload when the database rejects a statement of #{name}" do
      files = chat.ruby_llm_chat_files.where(path: 'notes.txt')
      rows_at_purge = nil
      key = nil
      allow(RubyLLM::ActiveRecord::ChatFile).to receive(:new).and_wrap_original do |original, *arguments, &block|
        original.call(*arguments, &block).tap do |row|
          allow(row).to receive(:to_stored_file) { row.class.connection.execute('SELECT * FROM missing_table') }
        end
      end
      allow(ActiveStorage::Blob).to receive(:create_and_upload!).and_wrap_original do |upload, **options|
        upload.call(**options).tap do |blob|
          key = blob.key
          allow(blob).to receive(:purge).and_wrap_original do |purge|
            rows_at_purge = files.count
            purge.call
          end
        end
      end

      RubyLLM::ActiveRecord::ChatFile.transaction do
        expect { storing.call(store) }.to raise_error(ActiveRecord::StatementInvalid, /missing_table/)

        expect(files).to be_empty
        expect(ActiveStorage::Blob.where(key:)).to be_empty
      end
      expect(rows_at_purge).to eq(0)
      expect(ActiveStorage::Blob.service.exist?(key)).to be(false)
    end
  end

  it 'keeps an attachment by its blob, given the blob itself' do
    blob = ActiveStorage::Blob.create_and_upload!(io: File.open(image_path), filename: 'logo.png')

    file = store.store_attachment(RubyLLM::Attachment.new(blob))

    expect(file.path).to eq('logo.png')
    expect(chat.ruby_llm_chat_files.sole.file.blob).to eq(blob)
    expect(store.store_attachment(RubyLLM::Attachment.new(blob))).to eq(file)
  end

  it 'finds a kept attachment by its blob without downloading it' do
    blob = ActiveStorage::Blob.create_and_upload!(io: File.open(image_path), filename: 'logo.png')
    store.store_attachment(RubyLLM::Attachment.new(blob))
    again = RubyLLM::Attachment.new(blob)
    allow(again).to receive(:content).and_call_original

    expect(store.store_attachment(again).path).to eq('logo.png')
    expect(again).not_to have_received(:content)
  end

  it 'keeps an attachment once when another process keeps it first' do
    blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('draft'), filename: 'report.txt')
    attachment = RubyLLM::Attachment.new(blob)
    allow(attachment).to receive(:content).and_wrap_original do |read|
      described_class.new(chat).store_attachment(RubyLLM::Attachment.new(blob))
      read.call
    end

    file = store.store_attachment(attachment) { raise 'the file is not new' }

    expect(file.path).to eq('report.txt')
    expect(chat.ruby_llm_chat_files.pluck(:path, :source_blob_key)).to eq([['report.txt', blob.key]])
  end

  it 'records the source on the file it found, not on one that took its path meanwhile' do
    blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('draft'), filename: 'report.txt')
    store.store_attachment(RubyLLM::Attachment.new(blob))
    chat.ruby_llm_chat_files.sole.update_columns(source_blob_key: nil)
    allow(store).to receive(:stored_from).and_wrap_original do |lookup, key|
      lookup.call(key).tap do |found|
        next unless found

        other = described_class.new(chat)
        other.delete('report.txt')
        other.write('report.txt', 'theirs')
      end
    end

    file = store.store_attachment(RubyLLM::Attachment.new(blob))

    expect(file.path).to eq('report-2.txt')
    expect(chat.ruby_llm_chat_files.pluck(:path, :source_blob_key).to_h)
      .to eq('report.txt' => nil, 'report-2.txt' => blob.key)
  end

  it 'ignores the original blob after another source adopts a legacy file' do
    original = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('draft'), filename: 'report.txt')
    other = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('draft'), filename: 'report.txt')
    store.store_attachment(RubyLLM::Attachment.new(original))
    chat.ruby_llm_chat_files.sole.update_columns(source_blob_key: nil)

    expect(store.store_attachment(RubyLLM::Attachment.new(other)).path).to eq('report.txt')
    expect(store.store_attachment(RubyLLM::Attachment.new(original)).path).to eq('report-2.txt')
  end

  it 'moves to a new path when another source claims the same file first' do
    blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('draft'), filename: 'report.txt')
    store.store_attachment(RubyLLM::Attachment.new(blob))
    chat.ruby_llm_chat_files.sole.update_columns(source_blob_key: nil)
    allow(store).to receive(:claim_source?).and_wrap_original do |claim, record, key|
      chat.ruby_llm_chat_files.where(id: record.id).update_all(source_blob_key: 'another')
      claim.call(record, key)
    end

    expect(store.store_attachment(RubyLLM::Attachment.new(blob)).path).to eq('report-2.txt')
    expect(chat.ruby_llm_chat_files.pluck(:path, :source_blob_key).to_h)
      .to eq('report.txt' => 'another', 'report-2.txt' => blob.key)
  end

  it 'keeps the files of each chat apart' do
    other = Chat.create!(model: model_for(:openai))
    store.write('a.txt', 'mine')

    expect(described_class.new(other).list).to be_empty
  end

  def write_elsewhere(path, content)
    Thread.new do
      Chat.connection_pool.with_connection { described_class.new(Chat.find(chat.id)).write(path, content) }
    end
  end

  it 'locks the chat row before it looks the file up' do
    store
    queries = []
    record = ->(*, payload) { queries << payload[:sql] unless payload[:name] == 'SCHEMA' }

    ActiveSupport::Notifications.subscribed(record, 'sql.active_record') { store.write('a.txt', 'mine') }

    locking = /\A(SELECT .* FROM ["`]?chats["`]? .*FOR UPDATE|UPDATE ["`]?chats["`]?)/
    chat_lock = queries.index { |sql| sql.match?(locking) }
    lookup = queries.index { |sql| sql.match?(/\ASELECT .* FROM ["`]?ruby_llm_chat_files["`]?/) }
    expect(chat_lock).to be < lookup
  end

  it 'uploads an attachment before it locks the chat row and looks for a free name after' do
    attachment = RubyLLM::Attachment.new(StringIO.new('new'), filename: 'report.txt')
    store
    events = []
    record = ->(name, *, payload) { events << (payload[:sql] || name) unless payload[:name] == 'SCHEMA' }

    ActiveSupport::Notifications.subscribed(record, /\A(sql\.active_record|service_upload\.active_storage)\z/) do
      store.store_attachment(attachment)
    end

    locking = /\A(SELECT .* FROM ["`]?chats["`]? .*FOR UPDATE|UPDATE ["`]?chats["`]?)/
    upload = events.index('service_upload.active_storage')
    chat_lock = events.index { |sql| sql.match?(locking) }
    row = events.index { |sql| sql.match?(/\AINSERT INTO ["`]?ruby_llm_chat_files["`]?/) }
    expect(upload).to be < chat_lock
    expect(events[chat_lock...row]).to include(/\ASELECT .* FROM ["`]?ruby_llm_chat_files["`]?/)
  end

  it 'takes no lock and keeps no row when the upload of an attachment fails' do
    allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(Errno::ECONNREFUSED)
    allow(store).to receive(:with_lock).and_call_original
    attachment = RubyLLM::Attachment.new(StringIO.new('one'), filename: 'notes.txt')

    expect { store.store_attachment(attachment) }.to raise_error(Errno::ECONNREFUSED)

    expect(store).not_to have_received(:with_lock)
    expect(chat.ruby_llm_chat_files).to be_empty
  end

  context 'when another writer takes the name of an attachment while it uploads' do
    let(:attachment) { RubyLLM::Attachment.new(StringIO.new('mine'), filename: 'report.txt') }

    def take_name_before_lock(content)
      allow(store).to receive(:with_lock).and_wrap_original do |lock, &block|
        described_class.new(chat).write('report.txt', content)
        lock.call(&block)
      end
    end

    it 'reuses the same content and removes its own upload after the lock is released' do
      take_name_before_lock('mine')
      open_transactions = RubyLLM::ActiveRecord::ChatFile.connection.open_transactions
      deletes = []
      record = lambda do |*, payload|
        deletes << [payload[:key], RubyLLM::ActiveRecord::ChatFile.connection.open_transactions]
      end

      file = ActiveSupport::Notifications.subscribed(record, 'service_delete.active_storage') do
        store.store_attachment(attachment) { raise 'the file is not new' }
      end

      key, open_transactions_at_delete = deletes.sole
      expect(file.path).to eq('report.txt')
      expect(chat.ruby_llm_chat_files.sole.file.key).not_to eq(key)
      expect(open_transactions_at_delete).to eq(open_transactions)
      expect(ActiveStorage::Blob.where(key:)).to be_empty
      expect(store.read('report.txt')).to eq('mine')
    end

    it 'keeps other content and names its own upload after the free name' do
      take_name_before_lock('theirs')

      file = store.store_attachment(attachment)

      expect(file.path).to eq('report-2.txt')
      expect(store.read('report.txt')).to eq('theirs')
      expect(store.read('report-2.txt')).to eq('mine')
      names = chat.ruby_llm_chat_files.order(:path).map { |row| row.file.filename.to_s }
      expect(names).to eq(%w[report-2.txt report.txt])
    end
  end

  it 'reuses a stored attachment where writes are prevented' do
    attachment = -> { RubyLLM::Attachment.new(StringIO.new('same'), filename: 'report.txt') }
    file = store.store_attachment(attachment.call)

    reused = ActiveRecord::Base.while_preventing_writes { store.store_attachment(attachment.call) }

    expect(reused.path).to eq(file.path)
  end

  { 'delete' => ->(store) { store.delete('a.txt') },
    'delete_folder' => ->(store) { store.delete_folder('reports') } }.each do |name, deletion|
    it "locks the chat row before #{name} looks the files up" do
      store.write('a.txt', 'mine')
      store.write('reports/q3.md', 'Q3')
      queries = []
      record = ->(*, payload) { queries << payload[:sql] unless payload[:name] == 'SCHEMA' }

      ActiveSupport::Notifications.subscribed(record, 'sql.active_record') { deletion.call(store) }

      chat_lock = queries.index { |sql| sql.match?(/\A(SELECT .* FROM|UPDATE) ["`]?chats["`]?/) }
      lookup = queries.index { |sql| sql.match?(/\ASELECT .* FROM ["`]?ruby_llm_chat_files["`]?/) }
      expect(chat_lock).to be < lookup
    end
  end

  it 'finds a row another process wrote after the query cache saw none' do
    RubyLLM::ActiveRecord::ChatFile.cache do
      expect(store.delete('a.txt')).to be_nil
      write_elsewhere('a.txt', 'theirs').join

      store.write('a.txt', 'mine')
    end

    expect(chat.ruby_llm_chat_files.where(path: 'a.txt').count).to eq(1)
  end

  it 'writes files on a table without a text column' do
    store.write('notes.md', 'one')
    allow_any_instance_of(RubyLLM::ActiveRecord::ChatFile).to receive(:has_attribute?).and_call_original # rubocop:disable RSpec/AnyInstance
    allow_any_instance_of(RubyLLM::ActiveRecord::ChatFile).to receive(:has_attribute?).with(:text).and_return(false) # rubocop:disable RSpec/AnyInstance

    file = store.write('notes.md', 'two')
    store.cache_text(file, 'converted')

    expect(store.cached_text(file)).to be_nil
    expect(chat.ruby_llm_chat_files.sole.text).to be_nil
    expect(store.read('notes.md')).to eq('two')
    expect(chat.ruby_llm_chat_files.sole.digest).to eq(Digest::SHA256.hexdigest('two'))
  end

  it 'sees a folder another process made after the query cache saw none' do
    blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('new'), filename: 'reports')
    allow(Chat.connection).to receive(:adapter_name).and_return('PostgreSQL')

    RubyLLM::ActiveRecord::ChatFile.cache do
      expect(store.list('reports')).to be_empty
      write_elsewhere('reports/q3.md', 'Q3').join

      file = store.store_attachment(RubyLLM::Attachment.new(blob))

      expect(file.path).to eq('reports-2')
    end

    expect(chat.ruby_llm_chat_files.pluck(:path)).to contain_exactly('reports/q3.md', 'reports-2')
  end

  it 'keeps one row when another process writes the same path at the same time' do
    skip 'SQLite locks the whole database for a write, so writers never interleave' if
      Chat.connection.adapter_name.match?(/sqlite/i)

    other_write = nil
    allow(RubyLLM::ActiveRecord::ChatFile).to receive(:new).and_wrap_original do |original, *arguments, &block|
      allow(RubyLLM::ActiveRecord::ChatFile).to receive(:new).and_call_original
      other_write = write_elsewhere('a.txt', 'theirs')
      other_write.join(0.5)
      original.call(*arguments, &block)
    end

    store.write('a.txt', 'mine')
    other_write.join

    expect(chat.ruby_llm_chat_files.where(path: 'a.txt').count).to eq(1)
    expect(store.read('a.txt')).to eq('theirs')
  end

  it 'lists a folder by its exact case' do
    store.write('reports/a.md', 'lower')
    store.write('Reports/b.md', 'upper')

    expect(store.list('reports').map(&:path)).to eq(%w[reports/a.md])
  end

  it 'matches a folder to delete by its exact case' do
    store.write('reports/a.md', 'lower')
    store.write('Reports/b.md', 'upper')

    expect(store.delete_folder('reports').map(&:path)).to eq(%w[reports/a.md])
    expect(store.list.map(&:path)).to eq(%w[Reports/b.md])
    expect(store.delete('reports')).to be_nil
  end

  it 'reads the underscore and percent sign of a folder literally' do
    store.write('tool_results/a.txt', 'x')
    store.write('toolXresults/b.txt', 'x')
    store.write('100%/c.txt', 'x')
    store.write('100 percent/d.txt', 'x')

    expect(store.list('tool_results').map(&:path)).to eq(['tool_results/a.txt'])
    expect(store.list('100%').map(&:path)).to eq(['100%/c.txt'])
  end

  describe 'owners' do
    let(:alice) { Chat.create!(model: model_for(:openai)) }
    let(:bob) { Chat.create!(model: model_for(:openai)) }

    it 'shows each owner their files and the shared ones, preferring their own' do
      store.write('shared.md', 'everyone')
      store.write('report.md', 'shared report')
      described_class.new(chat, owner: alice).write('report.md', "Alice's report")
      described_class.new(chat, owner: alice).write('alice.md', 'private')

      alices = described_class.new(chat, owner: alice)
      bobs = described_class.new(chat, owner: bob)

      expect(alices.list.map(&:path)).to eq(%w[alice.md report.md shared.md])
      expect(alices.read('report.md')).to eq("Alice's report")
      expect(alices.find('alice.md').owner).to eq(alice)
      expect(bobs.list.map(&:path)).to eq(%w[report.md shared.md])
      expect(bobs.read('report.md')).to eq('shared report')
      expect(bobs['alice.md']).to be_nil
      expect(store.list.map(&:path)).to eq(%w[report.md shared.md])
    end

    it "keeps an attachment again when the owner's own file hides the shared one it was kept in" do
      blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('draft'), filename: 'report.txt')
      store.store_attachment(RubyLLM::Attachment.new(blob))
      alices = described_class.new(chat, owner: alice)
      alices.write('report.txt', "Alice's report")

      file = alices.store_attachment(RubyLLM::Attachment.new(blob))

      expect(file).to have_attributes(path: 'report-2.txt', owner: alice)
      expect(alices.read('report-2.txt')).to eq('draft')
    end

    it 'deletes only files of its own owner' do
      store.write('shared.md', 'everyone')

      expect(described_class.new(chat, owner: alice).delete('shared.md')).to be_nil
      expect(store.exist?('shared.md')).to be(true)
    end

    it 'deletes only its own files from a folder' do
      store.write('reports/shared.md', 'for everyone')
      alices = described_class.new(chat, owner: alice)
      alices.write('reports/alice.md', 'private')

      expect(alices.delete_folder('reports').map(&:path)).to eq(%w[reports/alice.md])
      expect(alices.list.map(&:path)).to eq(%w[reports/shared.md])
    end

    it 'still calls a folder with only shared files a folder' do
      store.write('reports/shared.md', 'for everyone')

      expect { described_class.new(chat, owner: alice).delete('reports') }
        .to raise_error(ArgumentError, /is a folder/)
    end

    it "refuses to write over a folder of shared files, but not over another owner's folder" do
      store.write('reports/shared.md', 'for everyone')
      described_class.new(chat, owner: bob).write('drafts/bob.md', 'his file')
      alices = described_class.new(chat, owner: alice)

      expect { alices.write('reports', 'oops') }.to raise_error(ArgumentError, 'reports is a folder, not a file')
      alices.write('drafts', 'her file')

      expect(alices.list.map(&:path)).to eq(%w[drafts reports/shared.md])
    end
  end

  describe 'a persisted chat with files' do
    it 'keeps its files in Active Storage, or a store it is given' do
      expect(chat.with_file_store).to be(chat)
      expect(chat.file_store).to be_a(described_class)
      expect(chat.file_store.chat).to eq(chat)

      memory = RubyLLM::FileStore::Memory.new
      expect(chat.with_file_store(memory).file_store).to be(memory)
      expect(chat.with_file_store(inline_limit: 5).file_store).to be_a(described_class)
      expect(chat.to_llm.instance_variable_get(:@file_references).inline_limit).to eq(5)
      expect(chat.with_file_store(nil).file_store).to be_nil
    end

    it "keeps its files for the chat's owner, and takes no owner: of its own" do
      expect(chat.with_owner(chat).with_file_store.file_store.owner).to eq(chat)
      expect(chat.with_owner(nil).file_store.owner).to be_nil
      expect { chat.with_file_store(owner: chat) }.to raise_error(ArgumentError, /owner/)
    end

    it 'takes a folder path or :memory' do
      root = Dir.mktmpdir('ruby_llm-chat-record-files')

      expect(chat.with_file_store(root)).to be(chat)
      expect(chat.file_store).to be_a(RubyLLM::FileStore::Directory)
      expect(chat.with_file_store(:memory).file_store).to be_a(RubyLLM::FileStore::Memory)
    ensure
      FileUtils.rm_rf(root)
    end

    it 'takes an Active Storage store built for the chat and owner' do
      built = described_class.new(chat, owner: chat)

      expect(built).to have_attributes(chat:, owner: chat)
      expect(described_class.new(chat).owner).to be_nil
      expect(chat.with_file_store(built).file_store).to be(built)
      expect(chat.to_llm.file_store).to be(built)
    end

    it 'refuses an Active Storage store for anything but an acts_as_chat record' do
      expect { described_class.new(chat.to_llm) }
        .to raise_error(ArgumentError, /needs an acts_as_chat record, not RubyLLM::Chat/)
    end

    it 'refuses an Active Storage store when Active Storage is not loaded' do
      allow(RubyLLM::ActiveRecord::ChatFile).to receive(:reflect_on_attachment).with(:file).and_return(nil)

      expect { chat.with_file_store }.to raise_error(RubyLLM::ConfigurationError, /needs Active Storage/)
    end

    it "keeps its files for the agent's owner" do
      agent = Class.new(RubyLLM::Agent) do
        chat_class Chat
        file_store
        owner { chat }
      end
      agent.model model_for(:openai), provider: :openai

      record = agent.create!

      expect(record.file_store).to be_a(described_class)
      expect(record.file_store.owner).to eq(record)
    end

    it 'keeps an attachment by sharing its blob, which outlives the message' do
      allow(chat.to_llm.provider).to receive(:complete).and_return(answer('A logo.'))
      chat.ask('What is this?', with: image_path)
      job = Chat.find(chat.id).with_file_store
      allow(job.to_llm.provider).to receive(:complete).and_return(answer('Red.'))

      expect { job.ask('What color?') }.not_to change(ActiveStorage::Blob, :count)

      message = chat.messages.find_by(role: 'user', content: 'What is this?')
      file = chat.ruby_llm_chat_files.sole
      expect(file.path).to eq('ruby.png')
      expect(file.file.blob).to eq(message.attachments.first.blob)

      message.attachments.first.purge
      expect(file.reload.file.download).to eq(File.binread(image_path))
    end

    it 'sends earlier attachments as a line naming the file, across processes' do
      chat.with_file_store
      allow(chat.to_llm.provider).to receive(:complete).and_return(answer('A logo.'))
      chat.ask('What is this?', with: image_path)

      requests = []
      job = Chat.find(chat.id).with_file_store
      allow(job.to_llm.provider).to receive(:complete) do |messages, **|
        requests << messages
        answer('Red.')
      end
      job.ask('What color?')

      expect(requests.sole.first.attachments.sole.content).to start_with('ruby.png (image/png,')
      expect(chat.ruby_llm_chat_files.count).to eq(1)
    end

    context 'when the model changes an attached file' do
      let(:requests) { [] }

      def job
        Chat.find(chat.id).with_file_store.tap do |record|
          allow(record.to_llm.provider).to receive(:complete) do |messages, **|
            requests << messages
            answer('Ok')
          end
        end
      end

      def report(content = 'draft: total is 10')
        RubyLLM::Attachment.new(StringIO.new(content), filename: 'report.txt')
      end

      it 'keeps the attachment with the file the model edited, across processes' do
        first = job
        first.ask('Fix this', with: report)
        first.file_store.write('report.txt', 'final: total is 12')

        2.times { job.ask('And now?') }

        expect(store.list.map(&:path)).to eq(['report.txt'])
        expect(store.read('report.txt')).to eq('final: total is 12')
        expect(chat.ruby_llm_chat_files.sole.source_blob_key).to eq(chat.messages.first.attachments.sole.blob.key)
        expect(requests.last.first.attachments.sole.content).to start_with('report.txt (')
        expect(chat.messages.first.attachments.sole.download).to eq('draft: total is 10')
      end

      it 'keeps the attachment with its file once the file has another path' do
        job.ask('Fix this', with: report)
        chat.ruby_llm_chat_files.sole.update!(path: 'final/report.txt')

        job.ask('And now?')

        expect(store.list.map(&:path)).to eq(['final/report.txt'])
      end

      it 'keeps identical uploads in one message with their own blobs' do
        other = RubyLLM::Attachment.new(StringIO.new('same'), filename: 'copy.txt')
        job.ask('Compare', with: [report('same'), other, report('same')])

        blobs = chat.messages.first.attachments.blobs
        files = chat.ruby_llm_chat_files
        expect(files.pluck(:path)).to contain_exactly('report.txt', 'report-2.txt', 'copy.txt')
        expect(files.pluck(:source_blob_key)).to match_array(blobs.pluck(:key))
        expect(files.find_by!(path: 'copy.txt').source_blob_key).to eq(blobs.find_by!(filename: 'copy.txt').key)
      end

      it 'keeps another upload with the same name and content as a file of its own, sent in full' do
        job.ask('Fix this', with: report)

        job.ask('Compare with this one', with: report)

        expect(store.list.map(&:path)).to eq(['report-2.txt', 'report.txt'])
        expect(store.read('report-2.txt')).to eq('draft: total is 10')
        expect(requests.last.last.attachments.sole.content).to eq('draft: total is 10')
      end

      {
        'the blob it shares with its attachment' => -> {},
        'its name and content' => -> { store.write('report.txt', 'draft: total is 10') }
      }.each do |match, copy|
        it "gives a file kept before the source column its attachment, matched by #{match}" do
          job.ask('Fix this', with: report)
          instance_exec(&copy)
          chat.ruby_llm_chat_files.sole.update_columns(source_blob_key: nil)

          job.ask('And now?')
          store.write('report.txt', 'final: total is 12')
          job.ask('And now?')

          expect(store.list.map(&:path)).to eq(['report.txt'])
          expect(chat.ruby_llm_chat_files.sole.source_blob_key).to eq(chat.messages.first.attachments.sole.blob.key)
        end
      end

      it 'keeps attachments by their blob and content before the source column is migrated' do
        columns = RubyLLM::ActiveRecord::ChatFile.column_names - ['source_blob_key']
        allow(RubyLLM::ActiveRecord::ChatFile).to receive(:column_names).and_return(columns)
        job.ask('Fix this', with: report)

        job.ask('And now?')

        expect(chat.ruby_llm_chat_files.pluck(:path, :source_blob_key)).to eq([['report.txt', nil]])
      end
    end

    it 'saves a long tool result as a file and persists only its start' do
      tool = Class.new(RubyLLM::Tool) do
        description 'Lists everything'
        define_method(:name) { 'list_everything' }
        define_method(:execute) { 'item ' * 5_000 }
      end
      call = RubyLLM::ToolCall.new(id: 'call_1', name: 'list_everything', arguments: {})
      chat.with_file_store.with_tools(tool)
      allow(chat.to_llm.provider).to receive(:complete).and_return(
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { 'call_1' => call },
                             input_tokens: 1, output_tokens: 1),
        answer('Done')
      )

      chat.ask('List everything')

      result = Chat.find(chat.id).messages.find_by(role: 'tool')
      expect(result.spilled_path).to match(%r{\Aresults/list_everything-\w{8}\.txt\z})
      expect(result.content.length).to be < 2_500
      expect(chat.file_store.read(result.spilled_path)).to eq('item ' * 5_000)
    end

    it 'deletes its files with the chat' do
      chat.with_file_store.file_store.write('a.txt', 'x')

      expect { chat.destroy }.to change(RubyLLM::ActiveRecord::ChatFile, :count).by(-1)
    end
  end
end
