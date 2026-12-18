# frozen_string_literal: true

require 'rails_helper'
require_relative '../../support/query_helpers'
require 'stringio'

RSpec.describe RubyLLM::ActiveRecord::AttachmentHelpers do
  subject(:helpers) do
    Class.new do
      include RubyLLM::ActiveRecord::AttachmentHelpers

      public :prepare_for_active_storage, :convert_to_active_storage_format, :active_storage_blobs,
             :plain_text_content, :action_text_attachment_sources, :action_text_attachable_sources,
             :content_attachments?, :pending_upload_attachable?, :pending_upload_attachment,
             :attachment_hash_io, :attachment_hash_filename, :instance_of_class?, :persist_content
    end.new
  end

  let(:blob) do
    ActiveStorage::Blob.create_and_upload!(io: StringIO.new('hello'), filename: 'hello.txt',
                                           content_type: 'text/plain')
  end

  def message_with_attachment
    chat = Chat.create!(model: model_for(:openai, :temperature))
    message = chat.messages.create!(role: 'user', content: 'see attached')
    message.attachments.attach(blob)
    message
  end

  def message_with_attachments(count)
    chat = Chat.create!(model: model_for(:openai))
    message = chat.messages.create!(role: 'user', content: 'see attached')
    message.attachments.attach(Array.new(count) { |index| stored_blob("file#{index}.txt") })
    message
  end

  def stored_blob(filename)
    ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new("content of #{filename}"), filename: filename, content_type: 'text/plain'
    )
  end

  def uploaded_file
    tempfile = Tempfile.new(%w[upload .txt])
    tempfile.write('uploaded')
    tempfile.rewind
    ActionDispatch::Http::UploadedFile.new(tempfile: tempfile, filename: 'upload.txt', type: 'text/plain')
  end

  describe 'blob loading' do
    it 'loads every stored blob in one query' do
      message = message_with_attachments(4)

      queries = QueryHelpers.matching(/active_storage_blobs/) { Message.find(message.id).to_llm }

      expect(queries.size).to eq(1)
    end

    it 'keeps the eager loading the application already did' do
      message = message_with_attachments(4)
      loaded = Message.with_attached_attachments.find(message.id)

      queries = QueryHelpers.matching(/active_storage_attachments|active_storage_blobs/) { loaded.to_llm }

      expect(queries).to be_empty
    end

    it 'reads a pending attachment without querying for its blob' do
      chat = Chat.create!(model: model_for(:openai))
      message = chat.messages.build(role: 'user', content: 'see attached')
      message.attachments.attach([stored_blob('pending.txt')])

      queries = QueryHelpers.matching(/active_storage_blobs/) { message.to_llm }

      expect(queries).to be_empty
    end
  end

  describe '#persist_content' do
    it 'says how to add Active Storage for a record without an attachments association' do
      expect { helpers.persist_content(Object.new, [blob]) }
        .to raise_error(RubyLLM::ConfigurationError, /without Active Storage.*active_storage:install/)
    end

    it 'keeps the media resolution across a reload' do
      chat = Chat.create!(model: model_for(:openai))
      message = chat.messages.create!(role: 'user', content: 'see attached')
      page = RubyLLM::Attachment.new(StringIO.new('png'), filename: 'page.png', resolution: :high)

      helpers.persist_content(message, [page])

      expect(Message.find(message.id).to_llm.attachments.first.resolution).to eq(:high)
    end

    it 'keeps the media resolution before the record is saved' do
      chat = Chat.create!(model: model_for(:openai))
      message = chat.messages.build(role: 'user', content: 'see attached')
      page = RubyLLM::Attachment.new(StringIO.new('png'), filename: 'page.png', resolution: :low)

      helpers.persist_content(message, [page])

      expect(message.to_llm.attachments.first.resolution).to eq(:low)
    end

    it 'keeps the video processing mode across a reload' do
      chat = Chat.create!(model: model_for(:gemini))
      message = chat.messages.create!(role: 'user', content: 'see attached')
      video = RubyLLM::Attachment.new(StringIO.new('mp4'), filename: 'lecture.mp4', resolution: :low,
                                                           processing: :agentic)

      helpers.persist_content(message, [video])

      expect(Message.find(message.id).to_llm.attachments.first)
        .to have_attributes(resolution: :low, processing: :agentic)
    end

    it 'keeps the video processing mode before the record is saved' do
      chat = Chat.create!(model: model_for(:gemini))
      message = chat.messages.build(role: 'user', content: 'see attached')
      video = RubyLLM::Attachment.new(StringIO.new('mp4'), filename: 'lecture.mp4', processing: :static)

      helpers.persist_content(message, [video])

      expect(message.to_llm.attachments.first.processing).to eq(:static)
    end

    it 'reads the video processing mode an existing blob holds across a reload' do
      chat = Chat.create!(model: model_for(:gemini))
      message = chat.messages.create!(role: 'user', content: 'see attached')
      video = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('mp4'), filename: 'lecture.mp4',
                                                     content_type: 'video/mp4',
                                                     metadata: { 'processing' => 'agentic' })

      helpers.persist_content(message, [RubyLLM::Attachment.new(video, processing: :agentic)])

      expect(Message.find(message.id).to_llm.attachments.first.processing).to eq(:agentic)
    end
  end

  describe '#prepare_for_active_storage' do
    it 'passes an uploaded file straight through' do
      file = uploaded_file

      expect(helpers.prepare_for_active_storage(file)).to eq([file])
    end

    it 'passes a blob straight through' do
      expect(helpers.prepare_for_active_storage(blob)).to eq([blob])
    end

    it 'resolves an attachment to its blob' do
      message = message_with_attachment

      expect(helpers.prepare_for_active_storage(message.attachments.first)).to eq([blob])
      expect(helpers.prepare_for_active_storage(message.attachments)).to eq([blob])
    end

    it 'walks a hash of attachables' do
      expect(helpers.prepare_for_active_storage({ file: blob })).to eq([blob])
    end

    it 'converts anything else into an upload hash' do
      prepared = helpers.prepare_for_active_storage(RubyLLM::Attachment.new(StringIO.new('x'), filename: 'x.txt'))

      expect(prepared.first).to include(filename: 'x.txt', content_type: 'text/plain')
    end
  end

  describe 'ActiveStorage-backed attachments' do
    it 'inline as a base64 data URI' do
      expected = "data:text/plain;base64,#{Base64.strict_encode64('hello')}"

      expect(RubyLLM::Attachment.new(blob).url_or_data_uri).to eq(expected)
    end
  end

  describe '#convert_to_active_storage_format' do
    it 'ignores a blank source' do
      expect(helpers.convert_to_active_storage_format(nil)).to be_nil
      expect(helpers.convert_to_active_storage_format('')).to be_nil
    end

    it 'resolves an ActiveStorage-backed attachment to its blob' do
      expect(helpers.convert_to_active_storage_format(RubyLLM::Attachment.new(blob))).to eq(blob)
    end

    it 'leaves an empty collection without a key' do
      attachment = RubyLLM::Attachment.new(Message.new.attachments)

      expect(helpers.convert_to_active_storage_format(attachment)).to be_empty
      expect(attachment.blob_key).to be_nil
    end

    it 'remembers the blob behind a single-file collection' do
      message = message_with_attachment
      attachment = RubyLLM::Attachment.new(message.attachments)

      expect(helpers.convert_to_active_storage_format(attachment)).to eq([blob])
      expect(attachment.blob_key).to eq(blob.key)
    end

    it 'warns and drops an attachment it cannot read' do
      allow(RubyLLM.logger).to receive(:warn)

      expect(helpers.convert_to_active_storage_format('/nonexistent/path.txt')).to be_nil
      expect(RubyLLM.logger).to have_received(:warn).with(/Failed to process attachment/)
    end
  end

  describe '#active_storage_blobs' do
    it 'resolves every ActiveStorage shape' do
      message = message_with_attachment

      expect(helpers.active_storage_blobs(blob)).to eq(blob)
      expect(helpers.active_storage_blobs(message.attachments.first)).to eq(blob)
      expect(helpers.active_storage_blobs(message.attachments)).to eq([blob])
    end

    it 'ignores anything else' do
      expect(helpers.active_storage_blobs('not a blob')).to be_nil
    end
  end

  describe '#plain_text_content' do
    it 'renders rich text as plain text' do
      rich_text = ActionText::RichText.new(body: '<div>Hello <b>world</b></div>')

      expect(helpers.plain_text_content(rich_text)).to eq('Hello world')
    end

    it 'returns plain content untouched' do
      expect(helpers.plain_text_content('Hello')).to eq('Hello')
    end
  end

  describe '#action_text_attachment_sources' do
    it 'is empty for content without a body' do
      expect(helpers.action_text_attachment_sources('plain')).to eq([])
    end

    it 'is empty for a body that carries no attachables' do
      content = Struct.new(:body).new('just a string body')

      expect(helpers.action_text_attachment_sources(content)).to eq([])
    end

    it 'collects the blobs an ActionText body references' do
      rich_text = ActionText::RichText.new(
        body: ActionText::Content.new.append_attachables([blob])
      )

      expect(helpers.action_text_attachment_sources(rich_text)).to eq([blob])
    end

    it 'resolves blobs from a content wrapper without Active Record associations' do
      content = Struct.new(:body).new(ActionText::Content.new(ActionText::Attachment.from_attachable(blob).to_html))

      expect(helpers.plain_text_content(content)).to eq('[hello.txt]')
      expect(helpers.action_text_attachment_sources(content)).to eq([blob])
    end
  end

  describe '#action_text_attachable_sources' do
    it 'reads the blob off an attachable that exposes one' do
      attachable = Struct.new(:blob).new(blob)

      expect(helpers.action_text_attachable_sources(attachable)).to eq([blob])
    end

    it 'is empty for an attachable with no blob' do
      expect(helpers.action_text_attachable_sources('nothing')).to eq([])
    end
  end

  describe '#content_attachments?' do
    it 'is true when ActionText carries attachments' do
      expect(helpers.content_attachments?([blob])).to be(true)
    end

    it 'is false when neither ActionText nor ActiveStorage has any' do
      expect(helpers.content_attachments?([])).to be(false)
    end
  end

  describe '#pending_upload_attachable?' do
    it 'is false for nothing, a signed id, or a stored blob' do
      expect(helpers.pending_upload_attachable?(nil)).to be(false)
      expect(helpers.pending_upload_attachable?('signed-id')).to be(false)
      expect(helpers.pending_upload_attachable?(blob)).to be(false)
    end

    it 'is true for the shapes ActiveStorage has not written yet' do
      expect(helpers.pending_upload_attachable?(uploaded_file)).to be(true)
      expect(helpers.pending_upload_attachable?({ io: StringIO.new('x'), filename: 'x.txt' })).to be(true)
      expect(helpers.pending_upload_attachable?(File.new(__FILE__))).to be(true)
      expect(helpers.pending_upload_attachable?(Pathname.new(__FILE__))).to be(true)
    end

    it 'is false for a hash that is not an upload' do
      expect(helpers.pending_upload_attachable?({ key: 'value' })).to be(false)
    end
  end

  describe '#pending_upload_attachment' do
    it 'reads a string-keyed upload hash with the declared charset' do
      upload = { 'io' => StringIO.new("caf\xE9".b), 'filename' => 'menu.txt' }
      attachment = helpers.pending_upload_attachment(upload, mime_type: 'text/plain; charset=iso-8859-1')

      expect(attachment).to have_attributes(filename: 'menu.txt', mime_type: 'text/plain', content: 'café')
    end

    it 'wraps anything else directly' do
      attachment = helpers.pending_upload_attachment(Pathname.new(__FILE__), mime_type: nil)

      expect(attachment.filename).to eq(File.basename(__FILE__))
    end
  end

  describe '#attachment_hash_io and #attachment_hash_filename' do
    it 'accepts symbol and string keys' do
      io = StringIO.new('x')

      expect(helpers.attachment_hash_io({ io: io })).to eq(io)
      expect(helpers.attachment_hash_io({ 'io' => io })).to eq(io)
      expect(helpers.attachment_hash_filename({ filename: :report })).to eq('report')
      expect(helpers.attachment_hash_filename({})).to be_nil
    end
  end

  describe '#instance_of_class?' do
    it 'is false when the class is not loaded' do
      expect(helpers.instance_of_class?('anything', 'Totally::Missing::Class')).to be(false)
    end

    it 'checks against a loaded class' do
      expect(helpers.instance_of_class?('anything', 'String')).to be(true)
    end
  end

  describe 'Active Storage MIME normalization' do
    it 'keeps the media type and charset of a pending upload across a save' do
      chat = Chat.create!(model: model_for(:openai))
      message = chat.messages.build(role: 'user', content: 'see attached')
      io = StringIO.new("[\"caf\xE9\"]".b)
      message.attachments.attach(io: io, filename: 'menu.bin', content_type: 'application/json; charset=iso-8859-1',
                                 identify: false)

      expected = { mime_type: 'application/json', content: '["café"]' }
      expect(message.to_llm.attachments.first).to have_attributes(expected)

      io.rewind
      message.save!

      expect(message.reload.to_llm.attachments.first).to have_attributes(expected)
    end

    it 'uses the types Active Storage identified for pending uploads' do
      chat = Chat.create!(model: model_for(:openai))
      message = chat.messages.build(role: 'user', content: 'see attached')
      message.attachments.attach(
        { io: StringIO.new("%PDF-1.4\n"), filename: 'report.bin', content_type: 'application/json' },
        { io: StringIO.new('a,b'), filename: 'columns.csv' }
      )

      expect(message.to_llm.attachments.map(&:mime_type)).to eq(%w[application/pdf text/csv])
    end

    it 'uses the declared type of a pending form upload' do
      chat = Chat.create!(model: model_for(:openai))
      message = chat.messages.build(role: 'user', content: 'see attached')
      Tempfile.open do |io|
        io.write('{}')
        io.rewind
        upload = ActionDispatch::Http::UploadedFile.new(tempfile: io, filename: 'data.bin', type: 'application/json')
        message.attachments.attach(upload)

        expect(message.to_llm.attachments.first.mime_type).to eq('application/json')
      end
    end

    it 'normalizes parameterized mixed-case blob content types before classifying' do
      json_blob = ActiveStorage::Blob.create_and_upload!(
        io: StringIO.new('{"a":1}'), filename: 'export.bin',
        content_type: 'Application/JSON; charset=utf-8', identify: false
      )

      attachment = RubyLLM::Attachment.new(json_blob)

      expect(attachment.mime_type).to eq('application/json')
      expect(attachment).to be_text
    end

    it 'normalizes audio/x-wav blobs to audio/wav' do
      wav_blob = ActiveStorage::Blob.create_and_upload!(
        io: StringIO.new('RIFF'), filename: 'sound.bin',
        content_type: 'audio/x-wav', identify: false
      )

      attachment = RubyLLM::Attachment.new(wav_blob)

      expect(attachment.mime_type).to eq('audio/wav')
      expect(attachment).to be_audio
    end

    it 'decodes text blobs using the charset from their content type' do
      latin_blob = ActiveStorage::Blob.create_and_upload!(
        io: StringIO.new("caf\xE9".b), filename: 'menu.bin',
        content_type: 'text/plain; charset=iso-8859-1', identify: false
      )

      attachment = RubyLLM::Attachment.new(latin_blob)

      expect(attachment.mime_type).to eq('text/plain')
      expect(attachment.content).to eq('café')
    end
  end
end
