# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Gemini::Media do
  describe '.render_content' do
    it 'raises a clear error for unsupported rich documents' do
      attachment = RubyLLM::Attachment.new(StringIO.new('docx bytes'), filename: 'proposal.docx')

      expect do
        described_class.render_content('Summarize this file', [attachment])
      end.to raise_error(
        RubyLLM::UnsupportedAttachmentError,
        %r{Unsupported attachment type: application/vnd.openxmlformats-officedocument.wordprocessingml.document}
      )
    end

    {
      'xls' => 'application/vnd.ms-excel',
      'xlsx' => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
    }.each do |extension, mime_type|
      it "sends .#{extension} workbooks as inline data" do
        attachment = RubyLLM::Attachment.new(StringIO.new('xls bytes'), filename: "sales.#{extension}")

        parts = described_class.render_content('Compare sales', [attachment])

        expect(parts.second).to eq(inline_data: { mime_type: mime_type, data: Base64.strict_encode64('xls bytes') })
      end
    end

    it 'passes PDFs through as native inline data' do
      attachment = RubyLLM::Attachment.new(StringIO.new('pdf bytes'), filename: 'proposal.pdf')

      parts = described_class.render_content('Summarize this file', [attachment])

      expect(parts.first).to eq(text: 'Summarize this file')
      expect(parts.second).to eq(
        inline_data: {
          mime_type: 'application/pdf',
          data: Base64.strict_encode64('pdf bytes')
        }
      )
    end

    it 'keeps text files as text parts' do
      attachment = RubyLLM::Attachment.new(StringIO.new('hello'), filename: 'note.txt')

      parts = described_class.render_content('Read this file', [attachment])

      expect(parts.second).to eq(
        text: "<file name='note.txt' mime_type='text/plain'>hello</file>"
      )
    end

    it 'formats provider-managed files as file_data parts' do
      file = RubyLLM::UploadedFile.new(
        id: 'files/abc',
        filename: 'video.mp4',
        mime_type: 'video/mp4',
        uri: 'https://generativelanguage.googleapis.com/v1beta/files/abc'
      )
      parts = described_class.render_content('Watch this', RubyLLM::Attachment.wrap(file))

      expect(parts.second).to eq(
        file_data: {
          mime_type: 'video/mp4',
          file_uri: 'https://generativelanguage.googleapis.com/v1beta/files/abc'
        }
      )
    end

    it 'formats provider-managed text files as file_data parts' do
      file = RubyLLM::UploadedFile.new(
        id: 'files/abc',
        filename: 'notes.txt',
        mime_type: 'text/plain',
        uri: 'https://generativelanguage.googleapis.com/v1beta/files/abc'
      )
      parts = described_class.render_content('Summarize this', RubyLLM::Attachment.wrap(file))

      expect(parts.second).to eq(
        file_data: {
          mime_type: 'text/plain',
          file_uri: 'https://generativelanguage.googleapis.com/v1beta/files/abc'
        }
      )
    end

    it 'sends high resolution when ultra high is requested for a PDF' do
      attachment = RubyLLM::Attachment.new(StringIO.new('pdf bytes'), filename: 'page.pdf', resolution: :ultra_high)

      parts = described_class.render_content('Read this page', [attachment])

      expect(parts.second[:media_resolution]).to eq(level: 'MEDIA_RESOLUTION_HIGH')
    end

    it 'sets media_resolution on provider-managed files' do
      file = RubyLLM::UploadedFile.new(id: 'files/abc', filename: 'video.mp4', mime_type: 'video/mp4')
      attachment = RubyLLM::Attachment.new(file, resolution: :low)

      parts = described_class.render_content('Watch this', [attachment])

      expect(parts.second[:media_resolution]).to eq(level: 'MEDIA_RESOLUTION_LOW')
    end

    it 'sends ultra high resolution on images' do
      image = RubyLLM::Attachment.new(File.expand_path('../../../fixtures/ruby.png', __dir__), resolution: :ultra_high)

      parts = described_class.render_content('Read this', [image])

      expect(parts.second[:media_resolution]).to eq(level: 'MEDIA_RESOLUTION_ULTRA_HIGH')
    end

    it 'sends high resolution when ultra high is requested for a video' do
      file = RubyLLM::UploadedFile.new(id: 'files/abc', filename: 'video.mp4', mime_type: 'video/mp4')
      attachment = RubyLLM::Attachment.new(file, resolution: :ultra_high)

      parts = described_class.render_content('Watch this', [attachment])

      expect(parts.second[:media_resolution]).to eq(level: 'MEDIA_RESOLUTION_HIGH')
    end

    { 'page.png' => 'ULTRA_HIGH', 'document.pdf' => 'HIGH', 'video.mp4' => 'HIGH' }.each do |filename, level|
      it "maps original resolution to #{level} for #{filename}" do
        attachment = RubyLLM::Attachment.new(StringIO.new('bytes'), filename:, resolution: :original)

        parts = described_class.render_content('Read this', [attachment])

        expect(parts.second[:media_resolution]).to eq(level: "MEDIA_RESOLUTION_#{level}")
      end
    end

    it 'omits media_resolution on audio' do
      attachment = RubyLLM::Attachment.new(File.expand_path('../../../fixtures/ruby.wav', __dir__), resolution: :low)

      parts = described_class.render_content('Listen', [attachment])

      expect(parts.second).not_to have_key(:media_resolution)
    end

    it 'omits media_resolution from standalone parts such as tool results' do
      attachment = RubyLLM::Attachment.new(StringIO.new('pdf bytes'), filename: 'page.pdf', resolution: :high)

      expect(described_class.render_content_attachment(attachment)).not_to have_key(:media_resolution)
    end

    it 'omits media_resolution when no resolution is set' do
      attachment = RubyLLM::Attachment.new(StringIO.new('pdf bytes'), filename: 'page.pdf')

      parts = described_class.render_content('Read this page', [attachment])

      expect(parts.second).not_to have_key(:media_resolution)
    end

    it 'sets media_processing on each video in its own mode' do
      uri = 'https://generativelanguage.googleapis.com/v1beta/files/abc'
      file = RubyLLM::UploadedFile.new(id: 'files/abc', filename: 'lecture.mp4', mime_type: 'video/mp4', uri:)
      lecture = RubyLLM::Attachment.new(file, processing: :agentic)
      clip = RubyLLM::Attachment.new(StringIO.new('mp4 bytes'), filename: 'clip.mp4', processing: :static)

      parts = described_class.render_content('Compare them', [lecture, clip])

      expect(parts.drop(1)).to eq(
        [
          { file_data: { mime_type: 'video/mp4', file_uri: uri }, media_processing: 'AGENTIC' },
          { inline_data: { mime_type: 'video/mp4', data: Base64.strict_encode64('mp4 bytes') },
            media_processing: 'STATIC' }
        ]
      )
    end

    it 'sets media_processing beside media_resolution' do
      video = RubyLLM::Attachment.new(StringIO.new('mp4 bytes'), filename: 'clip.mp4', resolution: :low,
                                                                 processing: :agentic)

      parts = described_class.render_content('Watch this', [video])

      expect(parts.second).to include(media_resolution: { level: 'MEDIA_RESOLUTION_LOW' }, media_processing: 'AGENTIC')
    end

    it 'omits media_processing on attachments that are not videos' do
      image = RubyLLM::Attachment.new(File.expand_path('../../../fixtures/ruby.png', __dir__), processing: :agentic)

      parts = described_class.render_content('Read this', [image])

      expect(parts.second).not_to have_key(:media_processing)
    end

    it 'omits media_processing when no processing mode is set' do
      video = RubyLLM::Attachment.new(StringIO.new('mp4 bytes'), filename: 'clip.mp4')

      parts = described_class.render_content('Watch this', [video])

      expect(parts.second).to eq(inline_data: { mime_type: 'video/mp4', data: Base64.strict_encode64('mp4 bytes') })
    end
  end

  describe '#build_response_content' do
    it 'parses inline image responses as a text and attachments pair' do
      provider = RubyLLM::Protocols::Gemini.allocate
      image_bytes = "\x89PNG\r\n\x1A\n".b

      text, attachments = provider.build_response_content(
        [
          {
            'inlineData' => {
              'mimeType' => 'image/png',
              'data' => Base64.strict_encode64(image_bytes)
            }
          }
        ]
      )

      expect(text).to be_nil
      expect(attachments.size).to eq(1)

      attachment = attachments.first
      expect(attachment.filename).to eq('gemini_attachment_1.png')
      expect(attachment.mime_type).to eq('image/png')
      expect(attachment.content).to eq(image_bytes)

      message = RubyLLM::Message.new(role: :assistant, content: text, attachments: attachments)
      expect(message.content).to be_nil
      expect(message.attachments).to eq(attachments)
    end
  end

  describe '#build_response_content part shapes' do
    let(:provider) { RubyLLM::Protocols::Gemini.allocate }

    it 'joins text parts and reports no attachments' do
      text, attachments = provider.build_response_content([{ 'text' => 'one ' }, { 'text' => 'two' }])

      expect(text).to eq('one two')
      expect(attachments).to be_empty
    end

    it 'ignores parts it does not recognize' do
      expect(provider.build_response_content([{ 'functionCall' => {} }])).to eq([nil, []])
    end

    it 'builds an attachment from a fileData part' do
      text, attachments = provider.build_response_content(
        [{ 'fileData' => { 'fileUri' => 'https://files.example/report', 'mimeType' => 'application/pdf' } }]
      )

      expect(text).to be_nil
      expect(attachments.first.filename).to eq('gemini_attachment_1.pdf')
    end

    it 'prefers the filename the response carries' do
      _text, attachments = provider.build_response_content(
        [{ 'fileData' => { 'fileUri' => 'https://files.example/x', 'filename' => 'report.pdf' } }]
      )

      expect(attachments.first.filename).to eq('report.pdf')
      expect(attachments.first.mime_type).to eq('application/pdf')
    end

    it 'preserves mimeType without downloading and forwards protocol config on fileData parts' do
      custom_config = RubyLLM::Configuration.new.tap do |config|
        config.gemini_api_key = 'test'
        config.http_proxy = 'http://proxy.example:8080'
      end
      protocol = RubyLLM::Protocols::Gemini.new(RubyLLM::Providers::Gemini.new(custom_config))

      _text, attachments = protocol.build_response_content(
        [{ 'fileData' => { 'fileUri' => 'https://example.com/files/123', 'filename' => 'output',
                           'mimeType' => 'image/png' } }]
      )

      attachment = attachments.first
      expect(attachment).to have_attributes(filename: 'output', mime_type: 'image/png')
      expect(attachment.config).to equal(custom_config)

      stub_request(:get, 'https://example.com/files/123').to_return(body: 'png bytes')
      seen_configs = []
      allow(RubyLLM::Transport::Connection).to receive(:download).and_wrap_original do |original, url, config|
        seen_configs << config
        original.call(url, config)
      end

      expect(attachment.content).to eq('png bytes')
      expect(seen_configs).to eq([custom_config])
    end

    it 'skips a fileData part with no URI' do
      expect(provider.build_response_content([{ 'fileData' => {} }])).to eq([nil, []])
    end

    it 'skips an inlineData part with no data' do
      expect(provider.build_response_content([{ 'inlineData' => { 'mimeType' => 'image/png' } }])).to eq([nil, []])
    end
  end

  describe '#attachment_filename' do
    let(:provider) { RubyLLM::Protocols::Gemini.allocate }

    it 'falls back to an extensionless name without a mime type' do
      expect(described_class.attachment_filename(nil, 0)).to eq('gemini_attachment_1')
    end

    it 'names MPEG audio so it reads as audio' do
      expect(described_class.attachment_filename('audio/mpeg', 0)).to eq('gemini_attachment_1.mp3')
    end

    it 'normalizes the extensions Gemini reports' do
      expect(described_class.attachment_filename('image/jpeg', 0)).to eq('gemini_attachment_1.jpg')
      expect(described_class.attachment_filename('text/plain', 1)).to eq('gemini_attachment_2.txt')
      expect(described_class.attachment_filename('image/svg+xml', 2)).to eq('gemini_attachment_3.svg.xml')
    end
  end

  describe '.render_content without text' do
    it 'sends attachments without any text' do
      attachment = RubyLLM::Attachment.new(StringIO.new('pdf bytes'), filename: 'proposal.pdf')

      parts = described_class.render_content(nil, [attachment])

      expect(parts.length).to eq(1)
      expect(parts.first).to have_key(:inline_data)
    end
  end

  describe '.render_file_data' do
    it 'falls back to the provider file id when there is no URI' do
      file = RubyLLM::UploadedFile.new(
        id: 'file_1', provider: 'gemini', filename: 'clip.mp4', mime_type: 'video/mp4'
      )

      expect(described_class.render_file_data(RubyLLM::Attachment.new(file))).to eq(
        file_data: { mime_type: 'video/mp4', file_uri: 'file_1' }
      )
    end
  end
end
