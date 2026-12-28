# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::FileStore::Tools do
  include_context 'with configured RubyLLM'

  let(:sheet) { 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' }
  let(:chat) do
    RubyLLM.context do |config|
      config.file_converters[sheet] = ->(_file) { "## Sheet\n\nlabel\tvalue\nspreadsheet_code\tORCHID-97" }
    end.chat(model: model_for(:openai), provider: :openai).with_file_store
  end
  let(:files) { chat.file_store }

  def call(name, **arguments)
    chat.tools[name].call(**arguments)
  end

  def fixture(name)
    File.binread(File.expand_path("../../fixtures/#{name}", __dir__))
  end

  it 'gives the model five tools that send their results whole' do
    expect(chat.tools.keys).to eq(%i[list_files read_file search_files write_file edit_file])
    expect(chat.tools.values.map(&:inline_limit)).to all(be(false))
  end

  it 'tells the model to read only the lines around a match' do
    expect(chat.tools[:read_file].description)
      .to include('After search_files, read just the lines around a match with offset and limit.')
  end

  it 'keeps each tool description short' do
    expect(chat.with_file_store(tools: %i[read write edit delete]).tools.values.map(&:description))
      .to all(satisfy { |description| description.length <= 400 })
  end

  describe 'list_files' do
    it 'lists every file, or a folder, with sizes and types' do
      files.write('notes.md', 'hello')
      files.write('docs/a.csv', "a,b\n")

      expect(call(:list_files)).to eq("docs/a.csv\t4 bytes\ttext/csv\nnotes.md\t5 bytes\ttext/markdown")
      expect(call(:list_files, path: 'docs')).to eq("docs/a.csv\t4 bytes\ttext/csv")
      expect(call(:list_files, path: '/')).to include('notes.md')
    end

    it 'says when there is nothing to list' do
      expect(call(:list_files)).to eq('There are no files yet.')
      expect(call(:list_files, path: 'empty')).to eq('There are no files in empty.')
    end

    it 'stops after its limit' do
      stub_const('RubyLLM::FileStore::Tools::List::MAX_FILES', 2)
      3.times { |index| files.write("#{index}.txt", 'x') }

      expect(call(:list_files).lines.last).to eq('[1 more files. Narrow the list with path or pattern.]')
    end
  end

  describe 'read_file' do
    let(:text) { (1..30).map { |number| "line #{number}" }.join("\n") }

    before { files.write('log.txt', text) }

    it 'reads text with line numbers' do
      result = call(:read_file, path: 'log.txt', offset: 3, limit: 2)

      expect(result).to eq("log.txt, lines 3-4 of 30:\n     3\tline 3\n     4\tline 4\n" \
                           '[26 more lines. Continue with offset 5.]')
    end

    it 'reads from the first line by default' do
      expect(call(:read_file, path: 'log.txt').lines.first).to eq("log.txt, lines 1-30 of 30:\n")
    end

    it 'accepts the character offset at EOF and rejects offsets past it' do
      files.write('short.txt', '猫犬')

      expect(call(:read_file, path: 'short.txt', unit: 'characters',
                              offset: 2)).to eq("short.txt, characters 2-2 of 2:\n")
      expect(call(:read_file, path: 'short.txt', unit: 'characters', offset: 3))
        .to eq(error: 'short.txt has 2 characters; offset 3 is past the end.')
    end

    it 'reads by characters' do
      expect(call(:read_file, path: 'log.txt', offset: 5, limit: 3, unit: 'characters'))
        .to eq("log.txt, characters 5-8 of #{text.size}:\n1\nl\n" \
               "[#{text.size - 8} more characters. Continue with offset 8.]")
    end

    it 'cuts long lines and caps what one read returns' do
      stub_const('RubyLLM::FileStore::Tools::Read::MAX_LINE', 5)
      stub_const('RubyLLM::FileStore::Tools::Read::MAX_CHARACTERS', 12)
      files.write('wide.txt', "abcdefghij\nsecond\nthird")

      result = call(:read_file, path: 'wide.txt')
      expect(result).to include('abcde [line cut: 5 more characters, read them with unit characters]')
      expect(result).to end_with('[2 more lines. Continue with offset 2.]')
    end

    it 'reads the text a converter makes, with the type it came from' do
      files.write('sheet.xlsx', fixture('sample.xlsx'))

      expect(call(:read_file, path: 'sheet.xlsx'))
        .to start_with("sheet.xlsx (text read from #{sheet}), lines 1-4 of 4:\n     1\t## Sheet")
    end

    it 'returns an image as an attachment' do
      files.write('logo.png', fixture('ruby.png'))

      text, attachment = call(:read_file, path: 'logo.png')
      expect(text).to start_with('logo.png (image/png,')
      expect(attachment).to have_attributes(filename: 'logo.png', mime_type: 'image/png')
    end

    it 'returns extensionless directory media as attachments after reopening the store' do
      Dir.mktmpdir('ruby_llm-files') do |root|
        store = RubyLLM::FileStore::Directory.new(root)
        store.write('logo', fixture('ruby.png'))
        store.write('scan', fixture('sample.pdf'))
        chat.with_file_store(RubyLLM::FileStore::Directory.new(root))

        expect(call(:read_file, path: 'logo').last).to have_attributes(mime_type: 'image/png')
        expect(call(:read_file, path: 'scan').last).to have_attributes(mime_type: 'application/pdf')
      end
    end

    it 'returns a PDF it cannot read as an attachment' do
      files.write('scan.pdf', fixture('sample.pdf'))

      expect(call(:read_file, path: 'scan.pdf').last).to have_attributes(mime_type: 'application/pdf')
    end

    it 'explains what it cannot read' do
      files.write('song.mp3', fixture('ruby.mp3'))

      expect(call(:read_file, path: 'song.mp3')).to eq(error: 'song.mp3 is audio/mpeg and has no text to read. ' \
                                                              'Work with it in code if you can run code, or describe ' \
                                                              'it from its name.')
    end

    it 'says when a file is empty' do
      files.write('empty.txt', '')

      expect(call(:read_file, path: 'empty.txt')).to eq('empty.txt is empty.')
    end

    it 'reports missing files, folders, bad paths, offsets, and units' do
      files.write('docs/a.md', 'a')

      expect(call(:read_file,
                  path: 'nope.txt')[:error]).to eq('There is no file at nope.txt. List the files with list_files.')
      expect(call(:read_file, path: 'docs')[:error]).to include('docs is a folder')
      expect(call(:read_file, path: '../x')[:error]).to include('not a path inside')
      expect(call(:read_file, path: 'log.txt', offset: 99)[:error]).to include('offset 99 is past the end')
      expect(call(:read_file, path: 'log.txt', unit: 'bytes')[:error]).to include('unit is lines or characters')
    end

    it 'reads a whitespace-only text file so write_file and edit_file can change it' do
      files.write('blank.txt', "\n")

      expect(call(:read_file, path: 'blank.txt')).to eq("blank.txt, lines 1-1 of 1:\n     1\t")
      expect(call(:edit_file, path: 'blank.txt', old_text: "\n", new_text: "hello\n")).to include('Replaced 1')
      expect(files.read('blank.txt')).to eq("hello\n")

      files.write('spaces.txt', "   \n")
      expect(call(:read_file, path: 'spaces.txt')).to include('spaces.txt, lines 1-1 of 1:')
      expect(call(:write_file, path: 'spaces.txt', content: "updated\n")).to include('Wrote spaces.txt')
      expect(files.read('spaces.txt')).to eq("updated\n")
    end
  end

  describe 'search_files' do
    before do
      files.write('a.md', "Alpha\nthe ORCHID line\nomega")
      files.write('sub/sheet.xlsx', fixture('sample.xlsx'))
      files.write('logo.png', fixture('ruby.png'))
    end

    it 'finds lines in text and converted files, ignoring case' do
      call(:read_file, path: 'sub/sheet.xlsx')

      expect(call(:search_files, query: 'orchid')).to eq(
        "a.md:2: the ORCHID line\nsub/sheet.xlsx:4: spreadsheet_code\tORCHID-97\n[Not searched, no text: logo.png]"
      )
    end

    it 'never converts a file to search it, and names the files it skipped for that' do
      ocr = ->(_file) { raise 'search must not run a converter' }
      chat.context.config.file_converters['image/png'] = ocr

      expect(call(:search_files, query: 'orchid')).to eq(
        "a.md:2: the ORCHID line\n[Not searched, text not extracted yet: logo.png, sub/sheet.xlsx. " \
        'read_file extracts them.]'
      )
    end

    it 'reads text files as they are, without their converters or the conversion cache' do
      chat.context.config.file_converters['text/markdown'] = ->(_file) { raise 'search must not run a converter' }
      allow(files).to receive(:cache_text).and_call_original

      expect(call(:search_files, query: 'orchid', path: 'a.md')).to eq('a.md:2: the ORCHID line')
      expect(files).not_to have_received(:cache_text)
    end

    it 'searches the converted text of a text file once read_file converted it, with its line numbers' do
      chat.context.config.file_converters['text/markdown'] = ->(_file) { "Converted\nORCHID converted" }
      call(:read_file, path: 'a.md')

      expect(call(:search_files, query: 'orchid', path: 'a.md')).to eq('a.md:2: ORCHID converted')
    end

    it 'takes a regular expression, and plain words when it is not one' do
      call(:read_file, path: 'sub/sheet.xlsx')
      expect(call(:search_files, query: '^al.ha$')).to start_with('a.md:1: Alpha')
      expect(call(:search_files, query: 'ORCHID (')).to eq('No lines match ORCHID (.' \
                                                           "\n[Not searched, no text: logo.png]")
    end

    it 'matches end anchors on CRLF lines without dropping trailing spaces' do
      files.write('win.md', "Alpha\r\nBeta\r\nAlpha \r\n")

      expect(call(:search_files, path: 'win.md', query: '^al.ha$', context: 1)).to eq("win.md:1: Alpha\nwin.md-2- Beta")
      expect(call(:search_files, path: 'win.md', query: '^beta$', files_only: true)).to eq('win.md')
    end

    it 'searches one file or folder' do
      call(:read_file, path: 'sub/sheet.xlsx')
      expect(call(:search_files, query: 'orchid', path: 'sub')).to eq("sub/sheet.xlsx:4: spreadsheet_code\tORCHID-97")
      expect(call(:search_files, query: 'orchid', path: 'a.md')).to eq('a.md:2: the ORCHID line')
      expect(call(:search_files, query: 'orchid', path: '/')).to eq(call(:search_files, query: 'orchid'))
      expect(call(:search_files, query: 'orchid', path: '.')).to eq(call(:search_files, query: 'orchid'))
      expect(call(:search_files, query: 'x', path: 'missing')[:error]).to eq('There is no file or folder at missing.')
    end

    it 'stops after its limit' do
      stub_const('RubyLLM::FileStore::Tools::Search::MAX_MATCHES', 1)

      expect(call(:search_files, query: 'a').lines.last).to eq('[More matches. Narrow the query, path, or glob.]')
    end

    it 'refuses an empty query and a regular expression that runs too long' do
      expect(call(:search_files, query: ' ')[:error]).to eq('query is empty.')
      allow(Regexp).to receive(:new).and_return(Regexp.new('a'))
      allow_any_instance_of(Regexp).to receive(:match?).and_raise(Regexp::TimeoutError) # rubocop:disable RSpec/AnyInstance

      expect(call(:search_files, query: '(a+)+$')[:error]).to include('took too long')
    end
  end

  describe 'write_file and edit_file' do
    it 'answers write_file with the reason when the path is a folder' do
      root = Dir.mktmpdir('ruby_llm-store')
      chat.with_file_store(RubyLLM::FileStore::Directory.new(root))
      files.write('reports/q3.md', 'x')

      expect(call(:write_file, path: 'reports', content: 'oops')).to eq(error: 'reports is a folder, not a file')
      expect(files.read('reports/q3.md')).to eq('x')
    ensure
      FileUtils.rm_rf(root)
    end

    it 'answers write_file with the reason when the path is inside a file, and keeps the file' do
      root = Dir.mktmpdir('ruby_llm-store')
      chat.with_file_store(RubyLLM::FileStore::Directory.new(root))
      files.write('notes', 'kept')

      expect(call(:write_file, path: 'notes/a/todo.md', content: 'x')).to eq(error: 'notes is a file, not a folder')
      expect(files.read('notes')).to eq('kept')
    ensure
      FileUtils.rm_rf(root)
    end

    it 'writes a text file and tells the chat' do
      written = []
      chat.after_file_write { |file| written << file.path }

      expect(call(:write_file, path: 'notes/plan.md', content: '# Plan')).to eq('Wrote notes/plan.md (6 bytes).')
      expect(files.read('notes/plan.md')).to eq('# Plan')
      expect(written).to eq(['notes/plan.md'])
    end

    [ArgumentError, Errno::EACCES].each do |error|
      it "lets #{error} from an after_file_write callback through write_file" do
        chat.after_file_write { raise error }

        expect { call(:write_file, path: 'plan.md', content: '# Plan') }.to raise_error(error)
        expect(files.read('plan.md')).to eq('# Plan')
      end

      it "lets #{error} from an after_file_write callback through edit_file" do
        files.write('plan.md', 'one')
        call(:read_file, path: 'plan.md')
        chat.after_file_write { raise error }

        expect { call(:edit_file, path: 'plan.md', old_text: 'one', new_text: 'two') }.to raise_error(error)
        expect(files.read('plan.md')).to eq('two')
      end
    end

    it 'skips the after_file_write callback when the write fails' do
      written = []
      chat.after_file_write { |file| written << file.path }
      allow(files).to receive(:write).and_raise(Errno::EACCES)

      expect(call(:write_file, path: 'plan.md', content: '# Plan')[:error]).to eq('Permission denied')
      expect(written).to be_empty
    end

    it 'replaces one exact span' do
      files.write('plan.md', "one two\nthree two")
      call(:read_file, path: 'plan.md')

      expect(call(:edit_file, path: 'plan.md', old_text: 'three', new_text: 'four'))
        .to eq('Replaced 1 occurrence in plan.md.')
      expect(files.read('plan.md')).to eq("one two\nfour two")
    end

    it 'matches lines read from a CRLF file, and keeps its line endings' do
      files.write('plan.md', "one\r\ntwo\r\nthree\r\n")
      call(:read_file, path: 'plan.md')

      expect(call(:edit_file, path: 'plan.md', old_text: "one\ntwo", new_text: "1\n2\n2b"))
        .to eq('Replaced 1 occurrence in plan.md.')
      expect(call(:edit_file, path: 'plan.md', old_text: "2b\r\nthree", new_text: "3\r\n4"))
        .to eq('Replaced 1 occurrence in plan.md.')
      expect(files.read('plan.md')).to eq("1\r\n2\r\n3\r\n4\r\n")
    end

    it 'leaves the line endings of a mixed file alone' do
      files.write('plan.md', "one\r\ntwo\nthree\n")
      call(:read_file, path: 'plan.md')

      call(:edit_file, path: 'plan.md', old_text: "two\nthree", new_text: "2\n3")

      expect(files.read('plan.md')).to eq("one\r\n2\n3\n")
    end

    it 'refuses a span that is missing or not unique, unless replacing all' do
      files.write('plan.md', 'two \\1 two')
      call(:read_file, path: 'plan.md')

      expect(call(:edit_file, path: 'plan.md', old_text: 'six', new_text: 'x')[:error]).to include('does not appear')
      expect(call(:edit_file, path: 'plan.md', old_text: '', new_text: 'x')[:error]).to include('does not appear')
      expect(call(:edit_file, path: 'plan.md', old_text: 'two', new_text: 'x')[:error]).to include('appears 2 times')
      expect(call(:edit_file, path: 'plan.md', old_text: 'two', new_text: '\\0', replace_all: true))
        .to eq('Replaced 2 occurrences in plan.md.')
      expect(files.read('plan.md')).to eq('\\0 \\1 \\0')
    end

    it 'refuses binary files and missing ones' do
      files.write('logo.png', fixture('ruby.png'))
      call(:read_file, path: 'logo.png')

      expect(call(:edit_file, path: 'logo.png', old_text: 'PNG', new_text: 'x')[:error]).to include('not a text file')
      expect(call(:edit_file, path: 'missing.md', old_text: 'a', new_text: 'b')[:error]).to include('There is no file')
    end
  end

  describe 'edit_file with insert_line' do
    before do
      files.write('plan.md', "one\ntwo")
      call(:read_file, path: 'plan.md')
    end

    it 'inserts text after a line, ending lines where the file needs them' do
      expect(call(:edit_file, path: 'plan.md', insert_line: 1, new_text: 'one and a half'))
        .to eq('Inserted the text after line 1 of plan.md.')
      expect(call(:edit_file, path: 'plan.md', insert_line: 3, new_text: 'three'))
        .to eq('Inserted the text after line 3 of plan.md.')
      expect(files.read('plan.md')).to eq("one\none and a half\ntwo\nthree")
    end

    it 'refuses a line outside the file' do
      expect(call(:edit_file, path: 'plan.md', insert_line: 3, new_text: 'x'))
        .to eq(error: 'insert_line must be between 0 and 2, the lines in plan.md.')
    end

    it 'takes the path in any form the store accepts' do
      expect(call(:edit_file, path: './plan.md', insert_line: 0, new_text: 'zero'))
        .to eq('Inserted the text after line 0 of plan.md.')
    end

    it 'keeps the line endings of a CRLF file' do
      files.write('crlf.md', "one\r\ntwo\r\n")
      call(:read_file, path: 'crlf.md')

      call(:edit_file, path: 'crlf.md', insert_line: 1, new_text: "middle\n")

      expect(files.read('crlf.md')).to eq("one\r\nmiddle\r\ntwo\r\n")
    end

    it 'asks for the text to insert' do
      expect(call(:edit_file, path: 'plan.md', insert_line: 0)).to eq(error: 'Pass new_text, the text to insert.')
    end
  end

  describe 'edit_file with several edits' do
    before do
      files.write('a.md', "one two three\n")
      files.write('b.md', "alpha beta\n")
      call(:read_file, path: 'a.md')
      call(:read_file, path: 'b.md')
    end

    it 'applies edits to one file in order' do
      result = call(:edit_file, path: 'a.md', edits: [{ old_text: 'one', new_text: 'uno' },
                                                      { old_text: 'uno two', new_text: 'uno dos' }])

      expect(result).to eq('Replaced 2 occurrences in a.md.')
      expect(files.read('a.md')).to eq("uno dos three\n")
    end

    it 'changes nothing when one edit fails, and names it' do
      result = call(:edit_file, path: 'a.md', edits: [{ old_text: 'one', new_text: 'uno' },
                                                      { old_text: 'four', new_text: 'cuatro' }])

      expect(result).to eq(error: 'Edit 2: old_text does not appear in a.md.')
      expect(files.read('a.md')).to eq("one two three\n")
    end

    it 'edits several files at once, all or none' do
      expect(call(:edit_file, edits: [{ path: 'a.md', old_text: 'one', new_text: 'uno' },
                                      { path: 'b.md', old_text: 'beta', new_text: 'gamma' }]))
        .to eq('Replaced 2 occurrences in 2 files: a.md, b.md.')
      expect([files.read('a.md'), files.read('b.md')]).to eq(["uno two three\n", "alpha gamma\n"])

      files.write('c.md', 'unread')
      expect(call(:edit_file, edits: [{ path: 'a.md', old_text: 'uno', new_text: 'one' },
                                      { path: 'c.md', old_text: 'unread', new_text: 'read' }]))
        .to eq(error: 'Edit 2: Read c.md before you change it.')
      expect(files.read('a.md')).to eq("uno two three\n")
    end

    it 'tells the chat about each file it changed' do
      written = []
      chat.after_file_write { |file| written << file.path }

      call(:edit_file, edits: [{ path: 'a.md', old_text: 'one', new_text: 'uno' },
                               { path: 'b.md', old_text: 'beta', new_text: 'gamma' }])

      expect(written).to eq(%w[a.md b.md])
    end

    it 'refuses an edit without new_text, and takes an empty one to delete' do
      expect(call(:edit_file, path: 'a.md', old_text: 'one '))
        .to eq(error: 'Pass new_text, or an empty string to delete old_text.')
      expect(call(:edit_file, path: 'a.md', edits: [{ old_text: 'one ' }]))
        .to eq(error: 'Edit 1: Pass new_text, or an empty string to delete old_text.')
      expect(files.read('a.md')).to eq("one two three\n")

      expect(call(:edit_file, path: 'a.md', old_text: 'one ', new_text: '')).to start_with('Replaced 1')
      expect(files.read('a.md')).to eq("two three\n")
    end

    it 'says which files already changed when a later write fails, and tells the chat about them' do
      written = []
      chat.after_file_write { |file| written << file.path }
      allow(files).to receive(:write).and_wrap_original do |original, path, content|
        raise RubyLLM::FileStoreFullError, 'The files are full.' if path == 'b.md'

        original.call(path, content)
      end

      expect(call(:edit_file, edits: [{ path: 'a.md', old_text: 'one', new_text: 'uno' },
                                      { path: 'b.md', old_text: 'beta', new_text: 'gamma' }]))
        .to eq(error: 'The files are full. These files already changed: a.md.')
      expect(written).to eq(%w[a.md])
      expect(call(:edit_file, path: 'a.md', old_text: 'uno', new_text: 'one')).to start_with('Replaced 1')
    end

    it 'answers a failed first write with the reason alone' do
      allow(files).to receive(:write).and_raise(Errno::EACCES)

      expect(call(:edit_file, path: 'a.md', old_text: 'one', new_text: 'uno')).to eq(error: 'Permission denied')
    end

    it 'applies replace_all and the uniqueness rule to each edit' do
      files.write('d.md', 'x x y')
      call(:read_file, path: 'd.md')

      expect(call(:edit_file, path: 'd.md', edits: [{ old_text: 'x', new_text: 'z' }]))
        .to eq(error: 'Edit 1: old_text appears 2 times in d.md. Add the text around it to make it unique, ' \
                      'or set replace_all.')
      expect(call(:edit_file, path: 'd.md', edits: [{ old_text: 'x', new_text: 'z', replace_all: true }]))
        .to eq('Replaced 2 occurrences in d.md.')
    end

    it 'refuses edits mixed with old_text, and edits without a path' do
      expect(call(:edit_file, path: 'a.md', old_text: 'one', new_text: 'uno',
                              edits: [{ old_text: 'two', new_text: 'dos' }]))
        .to eq(error: 'Pass old_text and new_text, or edits, not both.')
      expect(call(:edit_file, edits: [{ old_text: 'one', new_text: 'uno' }]))
        .to eq(error: 'Edit 1 has no path. Pass path, or a path in each edit.')
    end

    it 'tells the model when an edit is not an object' do
      expect(call(:edit_file, path: 'a.md', edits: [{ old_text: 'one', new_text: 'uno' }, 'two to dos']))
        .to eq(error: 'Edit 2 is not an object. Pass each edit as an object with old_text and new_text.')
    end

    it 'tells the model when edits is not an array, or is empty' do
      expect(call(:edit_file, path: 'a.md', edits: '[{"old_text":"one","new_text":"uno"}]'))
        .to eq(error: 'edits must be an array of objects.')
      expect(call(:edit_file, path: 'a.md', edits: { old_text: 'one', new_text: 'uno' }))
        .to eq(error: 'edits must be an array of objects.')
      expect(call(:edit_file, path: 'a.md', edits: [])).to eq(error: 'edits is empty.')
    end
  end

  describe 'reading before changing' do
    it 'refuses to edit or overwrite a file the model has not read' do
      files.write('notes/plan.md', 'one')

      expect(call(:edit_file, path: 'notes/plan.md', old_text: 'one', new_text: 'two'))
        .to eq(error: 'Read notes/plan.md before you change it.')
      expect(call(:write_file, path: 'notes/plan.md', content: 'two'))
        .to eq(error: 'Read notes/plan.md before you change it.')
      expect(files.read('notes/plan.md')).to eq('one')
    end

    it 'refuses to change a file that changed since the model read it' do
      files.write('notes/plan.md', 'one')
      call(:read_file, path: 'notes/plan.md', limit: 1)
      files.write('notes/plan.md', 'theirs')

      expect(call(:edit_file, path: 'notes/plan.md', old_text: 'theirs', new_text: 'mine'))
        .to eq(error: 'notes/plan.md changed since you read it. Read it again.')
      expect(call(:write_file, path: 'notes/plan.md', content: 'mine'))
        .to eq(error: 'notes/plan.md changed since you read it. Read it again.')

      call(:read_file, path: 'notes/plan.md')
      expect(call(:edit_file, path: 'notes/plan.md', old_text: 'theirs', new_text: 'mine'))
        .to eq('Replaced 1 occurrence in notes/plan.md.')
    end

    it 'counts only a read that returned the file' do
      files.write('notes/plan.md', "one\n")

      expect(call(:read_file, path: 'notes/plan.md', offset: 9)).to have_key(:error)
      expect(call(:read_file, path: 'notes/plan.md', unit: 'bytes')).to have_key(:error)
      expect(call(:write_file, path: 'notes/plan.md', content: 'two'))
        .to eq(error: 'Read notes/plan.md before you change it.')
    end

    it 'creates a new file without a read, and keeps changing what it wrote' do
      expect(call(:write_file, path: 'plan.md', content: 'one')).to eq('Wrote plan.md (3 bytes).')
      expect(call(:edit_file, path: 'plan.md', old_text: 'one', new_text: 'two')).to start_with('Replaced 1')
      expect(call(:edit_file, path: 'plan.md', old_text: 'two', new_text: 'three')).to start_with('Replaced 1')
      expect(call(:write_file, path: 'plan.md', content: 'four')).to eq('Wrote plan.md (4 bytes).')
    end

    it 'applies concurrent edits of one file one after the other' do
      files.write('plan.md', "a\nb\n")
      call(:read_file, path: 'plan.md')
      allow(files).to receive(:read).and_wrap_original do |original, *arguments|
        original.call(*arguments).tap { sleep 0.05 }
      end

      edits = [%w[a A], %w[b B]].map do |old_text, new_text|
        Thread.new { call(:edit_file, path: 'plan.md', old_text:, new_text:) }
      end

      expect(edits.map(&:value)).to all(start_with('Replaced 1'))
      expect(files.read('plan.md')).to eq("A\nB\n")
    end

    it 'remembers reads in a folder store for as long as the store lives' do
      Dir.mktmpdir('ruby_llm-files') do |root|
        chat.with_file_store(root)
        files.write('plan.md', 'one')
        call(:read_file, path: 'plan.md')
        File.write(File.join(root, 'plan.md'), 'changed on disk')

        expect(call(:edit_file, path: 'plan.md', old_text: 'changed', new_text: 'x'))
          .to eq(error: 'plan.md changed since you read it. Read it again.')
      end
    end
  end

  describe 'search_files options' do
    before do
      files.write('notes/a.md', "Alpha\nthe ORCHID line\nomega")
      files.write('notes/b.md', "orchid\nmore orchid")
      files.write('notes/c.txt', 'orchid in text')
      files.write('log.txt', (1..9).map { |number| "line #{number}" }.join("\n"))
    end

    it 'searches the files a glob matches, by name anywhere or by path' do
      expect(call(:search_files, query: 'orchid', glob: '*.md'))
        .to eq("notes/a.md:2: the ORCHID line\nnotes/b.md:1: orchid\nnotes/b.md:2: more orchid")
      expect(call(:search_files, query: 'orchid', glob: 'notes/*.txt')).to eq('notes/c.txt:1: orchid in text')
      expect(call(:search_files, query: 'orchid', path: 'notes', glob: '*.{txt,csv}'))
        .to eq('notes/c.txt:1: orchid in text')
      expect(call(:search_files, query: 'orchid', glob: '*.pdf')).to eq('No files match *.pdf.')
    end

    it 'shows context lines around each match, merging close ones' do
      expect(call(:search_files, query: 'line [28]', path: 'log.txt', context: 1)).to eq(
        "log.txt-1- line 1\nlog.txt:2: line 2\nlog.txt-3- line 3\n--\n" \
        "log.txt-7- line 7\nlog.txt:8: line 8\nlog.txt-9- line 9"
      )
      expect(call(:search_files, query: 'line [45]', path: 'log.txt', context: 1))
        .to eq("log.txt-3- line 3\nlog.txt:4: line 4\nlog.txt:5: line 5\nlog.txt-6- line 6")
    end

    it 'caps the context it shows' do
      stub_const('RubyLLM::FileStore::Tools::Search::MAX_CONTEXT', 1)

      expect(call(:search_files, query: 'line 5', path: 'log.txt', context: 50).lines.size).to eq(3)
    end

    it 'matches case when asked' do
      expect(call(:search_files, query: 'orchid', path: 'notes/a.md', case_sensitive: true))
        .to eq('No lines match orchid.')
      expect(call(:search_files, query: 'ORCHID', path: 'notes/a.md', case_sensitive: true))
        .to eq('notes/a.md:2: the ORCHID line')
    end

    it 'names only the files that match with files_only' do
      expect(call(:search_files, query: 'orchid', path: 'notes', files_only: true))
        .to eq("notes/a.md\nnotes/b.md\nnotes/c.txt")
    end

    it 'keeps its output short' do
      stub_const('RubyLLM::FileStore::Tools::Search::MAX_CHARACTERS', 40)

      expect(call(:search_files, query: 'orchid', glob: '*.md'))
        .to eq("notes/a.md:2: the ORCHID line\n[More matches. Narrow the query, path, or glob.]")
    end

    it 'shows the lines it scanned in the file when time runs out' do
      allow(RubyLLM::FileStore::Tools::Search::Run).to receive(:new).and_wrap_original do |build, *args, **options|
        build.call(*args, **options).tap { |run| allow(run).to receive(:late?).and_return(false, true) }
      end

      expect(call(:search_files, query: 'orchid', path: 'notes/b.md', context: 1))
        .to eq("notes/b.md:1: orchid\n[The search took too long and stopped. Narrow it with path or glob.]")
    end

    it 'stops a search that runs too long' do
      stub_const('RubyLLM::FileStore::Tools::Search::MAX_SECONDS', 0)

      expect(call(:search_files, query: 'orchid')).to end_with('[The search took too long and stopped. Narrow ' \
                                                               'it with path or glob.]')
    end
  end

  describe 'list_files with a pattern' do
    before do
      %w[reports/2026/q3.csv reports/q2.csv reports/notes.md top.csv].each { |path| files.write(path, 'x') }
    end

    def paths(**arguments)
      call(:list_files, **arguments).lines.map { |line| line.split("\t").first.chomp }
    end

    it 'finds files by a glob, by name anywhere or by path inside the folder' do
      expect(paths(pattern: 'reports/**/*.csv')).to eq(%w[reports/2026/q3.csv reports/q2.csv])
      expect(paths(pattern: '*.csv')).to eq(%w[reports/2026/q3.csv reports/q2.csv top.csv])
      expect(paths(path: 'reports', pattern: '*.csv')).to eq(%w[reports/2026/q3.csv reports/q2.csv])
      expect(paths(path: 'reports', pattern: '2026/*')).to eq(%w[reports/2026/q3.csv])
    end

    it 'matches a whole path inside the folder too, and everything under a folder with a trailing **' do
      expect(paths(path: 'reports', pattern: 'reports/2026/*.csv')).to eq(%w[reports/2026/q3.csv])
      expect(paths(pattern: 'reports/**')).to eq(%w[reports/2026/q3.csv reports/notes.md reports/q2.csv])
    end

    it 'says when nothing matches' do
      expect(call(:list_files, pattern: '**/*.pdf')).to eq('No files match **/*.pdf.')
      expect(call(:list_files, path: 'reports', pattern: '*.pdf')).to eq('No files in reports match *.pdf.')
    end
  end

  describe 'delete_file' do
    let(:chat) do
      RubyLLM.chat(model: model_for(:openai), provider: :openai).with_file_store(tools: %i[read write edit delete])
    end

    it 'deletes one file' do
      files.write('old.md', 'x')

      expect(call(:delete_file, path: 'old.md')).to eq('Deleted old.md.')
      expect(files.exist?('old.md')).to be(false)
    end

    it 'refuses a folder and a missing file' do
      files.write('reports/q3.md', 'x')

      expect(call(:delete_file, path: 'reports')[:error]).to eq('reports is a folder. Delete its files one by one.')
      expect(call(:delete_file, path: 'nope.md')[:error])
        .to eq('There is no file at nope.md. List the files with list_files.')
      expect(files.exist?('reports/q3.md')).to be(true)
    end
  end

  describe 'on a folder store' do
    let(:root) { Dir.mktmpdir }
    let(:chat) do
      RubyLLM.chat(model: model_for(:openai), provider: :openai).with_file_store(RubyLLM::FileStore::Directory.new(root))
    end

    after { FileUtils.remove_entry(root) }

    it 'tells a folder from a file and from a path the store refuses' do
      files.write('src/a.rb', "one\n")

      expect(%w[src src/a.rb .env src/.env].map { |path| chat.tools[:read_file].folder?(path) })
        .to eq([true, false, false, false])
    end

    it 'shows the current version and marks only those bytes as read' do
      path = File.join(root, 'report.txt')
      stamp = Time.at(1_700_000_000)
      File.write(path, 'old')
      File.utime(stamp, stamp, path)
      expect(call(:read_file, path: 'report.txt')).to include("1\told")

      File.write(path, 'new')
      File.utime(stamp, stamp, path)
      expect(call(:read_file, path: 'report.txt')).to include("1\tnew")

      File.write(path, 'now')
      File.utime(stamp, stamp, path)
      expect(call(:write_file, path: 'report.txt', content: 'new')).to eq(
        error: 'report.txt changed since you read it. Read it again.'
      )
      expect(File.read(path)).to eq('now')
    end

    it 'rejects a write when the file changes just after the read takes its bytes' do
      path = File.join(root, 'report.txt')
      File.write(path, 'old')
      allow(files).to receive(:read).with('report.txt').and_wrap_original do |read, name|
        read.call(name).tap { File.write(path, 'new') }
      end

      expect(call(:read_file, path: 'report.txt')).to include("1\told")
      expect(call(:write_file, path: 'report.txt', content: 'old')).to eq(
        error: 'report.txt changed since you read it. Read it again.'
      )
      expect(File.read(path)).to eq('new')
    end

    it 'does not search a conversion of old contents with the same size and modification time' do
      path = File.join(root, 'report.txt')
      stamp = Time.at(1_700_000_000)
      RubyLLM.config.file_converters['text/plain'] = ->(attachment) { "Converted #{attachment.content}" }
      File.write(path, 'old')
      File.utime(stamp, stamp, path)
      expect(call(:read_file, path: 'report.txt')).to include('Converted old')
      expect(call(:search_files, query: 'Converted old')).to eq('report.txt:1: Converted old')

      File.write(path, 'new')
      File.utime(stamp, stamp, path)
      expect(call(:search_files, query: 'Converted old')).to eq('No lines match Converted old.')
      expect(call(:search_files, query: 'new')).to eq('report.txt:1: new')
    end

    it 'lets the model write a file it read while empty' do
      File.write(File.join(root, 'notes.txt'), '')

      expect(call(:read_file, path: 'notes.txt')).to eq('notes.txt is empty.')
      expect(call(:write_file, path: 'notes.txt', content: 'Hello')).to eq('Wrote notes.txt (5 bytes).')
    end

    it 'does not read unconverted files to check for cached search text' do
      converter = ->(attachment) { "Converted #{attachment.content}" }
      converter.define_singleton_method(:local?) { true }
      RubyLLM.config.file_converters['application/pdf'] = converter
      files.write('report.pdf', 'report')
      files.write('other.pdf', 'other')
      call(:read_file, path: 'report.pdf')
      allow(files).to receive(:read).and_call_original

      expect(call(:search_files, query: 'Converted')).to include('report.pdf:1: Converted report')
      expect(files).not_to have_received(:read).with('other.pdf')
    end

    it 'keeps eager conversions paired with the bytes they read' do
      converter = lambda do |attachment|
        attachment.content.tap { File.write(File.join(root, 'report.pdf'), 'new') }
      end
      converter.define_singleton_method(:local?) { true }
      RubyLLM.config.file_converters['application/pdf'] = converter
      attached = RubyLLM::Attachment.new(StringIO.new('old'), filename: 'report.pdf', mime_type: 'application/pdf')
      chat.ask_later('Read the report', with: attached)
      chat.render

      expect(files.text('report.pdf')).to eq('new')
    end

    it 'searches the other files when a converted one disappears during the search' do
      converter = ->(attachment) { "Converted #{attachment.content}" }
      converter.define_singleton_method(:local?) { true }
      RubyLLM.config.file_converters['application/pdf'] = converter
      files.write('report.pdf', 'report')
      files.write('notes.txt', 'Converted notes')
      call(:read_file, path: 'report.pdf')
      allow(files).to receive(:read).and_call_original
      allow(files).to receive(:read).with('report.pdf').and_raise(RubyLLM::FileNotFoundError, 'No file at report.pdf')

      expect(call(:search_files, query: 'Converted')).to eq(
        "notes.txt:1: Converted notes\n[Not searched, text not extracted yet: report.pdf. read_file extracts it.]"
      )
    end

    it 'leaves conversions that may cost money until the model reads the file' do
      converted = []
      RubyLLM.config.file_converters['application/pdf'] = ->(attachment) { converted << attachment.filename }
      attached = RubyLLM::Attachment.new(StringIO.new('report'), filename: 'report.pdf', mime_type: 'application/pdf')
      chat.ask_later('Read the report', with: attached)
      chat.render

      expect(converted).to be_empty
    end

    it 'answers the model when it reaches for a hidden path' do
      expect(call(:read_file, path: '.gitignore')[:error]).to eq(".gitignore is not inside the chat's files")
      expect(call(:write_file, path: '.notes', content: 'x')[:error]).to eq(".notes is not inside the chat's files")
      expect(call(:list_files, path: '.git')[:error]).to eq(".git is not inside the chat's files")
      expect(call(:search_files, query: 'x', path: '.git')[:error]).to eq(".git is not inside the chat's files")
      expect(call(:edit_file, path: '.notes', old_text: 'a',
                              new_text: 'b')[:error]).to eq(".notes is not inside the chat's files")
    end

    it 'answers delete_file with the reason for a hidden path, not as a folder' do
      chat.with_file_store(root, tools: %i[read delete])

      expect(call(:delete_file, path: '.notes')[:error]).to eq(".notes is not inside the chat's files")
    end

    it 'answers a write the file system refuses, without naming the folder on the host' do
      expect(call(:write_file, path: "#{'a' * 300}.md", content: 'x')[:error]).to eq('File name too long')
    end

    it 'answers a name too long that JRuby reports as an IOError' do
      allow(File).to receive(:rename).and_raise(IOError, "#{root}/.tmp -> #{root}/long.md: File name too long")

      expect(call(:write_file, path: 'long.md', content: 'x')[:error]).to eq('File name too long')
    end

    it 'raises any other IOError from a write' do
      allow(File).to receive(:rename).and_raise(IOError, 'closed stream')

      expect { call(:write_file, path: 'notes.md', content: 'x') }.to raise_error(IOError, 'closed stream')
    end
  end

  describe 'a full store' do
    it 'answers write_file and edit_file with the reason, and keeps the file as it was' do
      files.write('notes.md', 'hello')
      call(:read_file, path: 'notes.md')
      allow(files).to receive(:write).and_raise(RubyLLM::FileStoreFullError, 'The files are full: delete some.')

      expect(call(:write_file, path: 'big.txt', content: 'x')).to eq(error: 'The files are full: delete some.')
      expect(call(:edit_file, path: 'notes.md', old_text: 'hello', new_text: 'bye'))
        .to eq(error: 'The files are full: delete some.')
      expect(files.read('notes.md')).to eq('hello')
      expect(files.exist?('big.txt')).to be(false)
    end
  end
end
