# frozen_string_literal: true

require 'spec_helper'
require 'action_dispatch/http/upload'
RSpec.describe RubyLLM::Chat, :live do # rubocop:disable RSpec/MultipleMemoizedHelpers
  let(:image_path) { File.expand_path('../fixtures/ruby.png', __dir__) }
  let(:video_path) { File.expand_path('../fixtures/ruby.mp4', __dir__) }
  let(:audio_path) { File.expand_path('../fixtures/ruby.wav', __dir__) }
  let(:mp3_path) { File.expand_path('../fixtures/ruby.mp3', __dir__) }
  let(:pdf_path) { File.expand_path('../fixtures/sample.pdf', __dir__) }
  let(:docx_path) { File.expand_path('../fixtures/sample.docx', __dir__) }
  let(:xlsx_path) { File.expand_path('../fixtures/sample.xlsx', __dir__) }
  let(:text_path) { File.expand_path('../fixtures/ruby.txt', __dir__) }
  let(:xml_path) { File.expand_path('../fixtures/ruby.xml', __dir__) }
  let(:image_url) { 'https://upload.wikimedia.org/wikipedia/commons/f/f1/Ruby_logo.png' }
  let(:video_url) { 'https://filesamples.com/samples/video/mp4/sample_640x360.mp4' }
  let(:audio_url) { 'https://commons.wikimedia.org/wiki/File:LL-Q1860_(eng)-AcpoKrane-ruby.wav' }
  let(:pdf_url) { 'https://pdfobject.com/pdf/sample.pdf' }
  let(:text_url) { 'https://www.ruby-lang.org/en/about/license.txt' }
  let(:bad_image_url) { 'https://example.com/eiffel_tower' }
  let(:bad_image_path) { File.expand_path('../fixtures/bad_image.png', __dir__) }
  let(:image_url_no_ext) { 'https://httpbin.org/image/jpeg' }

  describe 'text models' do # rubocop:disable RSpec/MultipleMemoizedHelpers
    each_model(CHAT_MODELS) do |provider, model|
      it "#{provider}/#{model} can understand text" do
        chat = RubyLLM.chat(model: model, provider: provider)
        response = chat.ask("What's in this file?", with: text_path)

        expect(response.content).to match(/ruby/i)
        expect(response.content).not_to include('RubyLLM::Content')
        expect(chat.messages.first.content).to eq("What's in this file?")
        expect(chat.messages.first.attachments.first.filename).to eq('ruby.txt')
        expect(chat.messages.first.attachments.first.mime_type).to eq('text/plain')

        response = chat.ask('and in this one?', with: xml_path)

        expect(response.content).to match(/ruby/i)
        expect(response.content).not_to include('RubyLLM::Content')
        expect(chat.messages[2].content).to eq('and in this one?')
        expect(chat.messages[2].attachments.first.filename).to eq('ruby.xml')
        expect(chat.messages[2].attachments.first.mime_type).to eq('application/xml')
      end

      it "#{provider}/#{model} can understand remote text" do
        chat = RubyLLM.chat(model: model, provider: provider)
        response = chat.ask("What's in this file?", with: text_url)

        expect(response.content).to match(/ruby|license|copyright|bsd/i)
        expect(response.content).not_to include('RubyLLM::Content')
        expect(chat.messages.first.content).to eq("What's in this file?")
        expect(chat.messages.first.attachments.first.filename).to eq('license.txt')
        expect(chat.messages.first.attachments.first.mime_type).to eq('text/plain')
      end
    end
  end

  describe 'vision models' do # rubocop:disable RSpec/MultipleMemoizedHelpers
    each_model(VISION_MODELS) do |provider, model|
      it "#{provider}/#{model} can understand local images" do
        chat = RubyLLM.chat(model: model, provider: provider)
        response = chat.ask('What do you see in this image?', with: { image: image_path })

        expect(response.content).to match(/ruby|gem|red|crystal|stone|logo/i)
        expect(response.content).not_to include('RubyLLM::Content')
        expect(chat.messages.first.content).to eq('What do you see in this image?')
        expect(chat.messages.first.attachments.first.filename).to eq('ruby.png')
        expect(chat.messages.first.attachments.first.mime_type).to eq('image/png')
      end

      it "#{provider}/#{model} can understand remote images without extension" do
        chat = RubyLLM.chat(model: model, provider: provider)
        response = chat.ask('What do you see in this image?', with: image_url_no_ext)

        if LOCAL_PROVIDER_SLUGS.include?(provider)
          # Small local vision models cannot reliably describe the fetched image.
          expect(response.content).to be_present
        else
          expect(response.content).to match(/coyote|jackal|canid|canine/i)
        end
        expect(response.content).not_to include('RubyLLM::Content')
        expect(chat.messages.first.content).to eq('What do you see in this image?')
        expect(chat.messages.first.attachments.first.filename).to eq('jpeg')
        expect(chat.messages.first.attachments.first.mime_type).to eq('image/jpeg')
      end
    end
    model = VISION_MODELS.first[:model]
    provider = VISION_MODELS.first[:provider]
    it "return errors when content doesn't exist" do
      stub_request(:get, bad_image_url).to_return(status: 404, body: 'Not Found')

      chat = RubyLLM.chat(model: model, provider: provider)
      expect do
        chat.ask('What do you see in this image?', with: bad_image_url)
      end.to raise_error(RubyLLM::Error, /failed with status 404/)

      chat = RubyLLM.chat(model: model, provider: provider)
      expect do
        chat.ask('What do you see in this image?', with: bad_image_path)
      end.to raise_error(Errno::ENOENT)
    end
  end

  describe 'video models' do # rubocop:disable RSpec/MultipleMemoizedHelpers
    each_model(VIDEO_MODELS) do |provider, model|
      it "#{provider}/#{model} can understand local videos" do
        chat = RubyLLM.chat(model: model, provider: provider)
        response = chat.ask('What do you see in this video?', with: { video: video_path })

        expect(response.content).to match(/beach|ocean|sand|沙滩|大海/i)
        expect(response.content).not_to include('RubyLLM::Content')
        expect(chat.messages.first.content).to eq('What do you see in this video?')
        expect(chat.messages.first.attachments.first.filename).to eq('ruby.mp4')
        expect(chat.messages.first.attachments.first.mime_type).to eq('video/mp4')
      end

      it "#{provider}/#{model} can understand remote videos without extension" do
        chat = RubyLLM.chat(model: model, provider: provider)
        response = chat.ask('What do you see in this video?', with: video_url)

        expect(response.content).to match(/beach|ocean|sand|沙滩|大海/i)
        expect(response.content).not_to include('RubyLLM::Content')
        expect(chat.messages.first.content).to eq('What do you see in this video?')
        expect(chat.messages.first.attachments.first.filename).to eq('sample_640x360.mp4')
        expect(chat.messages.first.attachments.first.mime_type).to eq('video/mp4')
      end
    end
  end

  describe 'agentic video' do # rubocop:disable RSpec/MultipleMemoizedHelpers
    let(:model) { model_for(:gemini, :agentic_video) }
    let(:video) { RubyLLM::Attachment.new(File.expand_path('../fixtures/ruby_clip.mp4', __dir__), processing: :agentic) }
    let(:follow_up) { 'Which colors stand out in that video? Answer in one sentence.' }

    before { skip_without_cassette_or_key('GEMINI_API_KEY') }

    it "gemini/#{model_for(:gemini, :agentic_video)} navigates a video and answers a follow-up" do
      chat = RubyLLM.chat(model:, provider: :gemini)

      response = chat.ask('What do you see in this video?', with: video)

      expect(response.content).to match(/beach|ocean|sand|wave/i)
      expect(response.tokens.input).to be_positive
      expect(chat.ask(follow_up).content).to be_present
    end

    it "gemini/#{model_for(:gemini, :agentic_video)} streams a video answer and answers a follow-up" do
      chat = RubyLLM.chat(model:, provider: :gemini)
      chunks = []

      response = chat.ask('What do you see in this video?', with: video) { |chunk| chunks << chunk }

      expect(chunks.filter_map(&:content).join).to eq(response.content)
      expect(response.content).to match(/beach|ocean|sand|wave/i)
      expect(chat.ask(follow_up).content).to be_present
    end

    it "gemini/#{model_for(:gemini, :agentic_video)} lists the navigation through Interactions and replays it" do
      chat = RubyLLM.chat(model:, provider: :gemini, protocol: :interactions)

      response = chat.ask('What do you see in this video?', with: video)

      expect(response.content).to match(/beach|ocean|sand|wave/i)
      expect(response.server_tool_calls.map(&:type)).to include('processing_call', 'processing_result')
      expect(chat.ask(follow_up).tokens).to have_attributes(input: be_positive)
    end

    it "gemini/#{model_for(:gemini, :agentic_video)} streams the navigation through Interactions" do
      chat = RubyLLM.chat(model:, provider: :gemini, protocol: :interactions)
      chunks = []

      response = chat.ask('What do you see in this video?', with: video) { |chunk| chunks << chunk }

      expect(chunks.filter_map(&:content).join).to eq(response.content)
      expect(response.server_tool_calls.map(&:type)).to include('processing_call', 'processing_result')
      expect(chat.ask(follow_up).content).to be_present
    end
  end

  describe 'audio models' do # rubocop:disable RSpec/MultipleMemoizedHelpers
    each_model(AUDIO_MODELS) do |provider, model|
      it "#{provider}/#{model} can understand audio" do
        chat = RubyLLM.chat(model: model, provider: provider)
        response = chat.ask('What is being said?', with: { audio: audio_path })

        expect(response.content).to match(/ruby/i)
        expect(response.content).not_to include('RubyLLM::Content')
        expect(chat.messages.first.content).to eq('What is being said?')
        expect(chat.messages.first.attachments.first.filename).to eq('ruby.wav')
        expect(chat.messages.first.attachments.first.mime_type).to eq('audio/wav')
      end

      it "#{provider}/#{model} can understand MP3 audio" do
        chat = RubyLLM.chat(model: model, provider: provider)
        response = chat.ask('What is being said?', with: { audio: mp3_path })

        expect(response.content).to match(/ruby/i)
        expect(response.content).not_to include('RubyLLM::Content')
        expect(chat.messages.first.content).to eq('What is being said?')
        expect(chat.messages.first.attachments.first.filename).to eq('ruby.mp3')
        expect(chat.messages.first.attachments.first.mime_type).to eq('audio/mpeg')
        expect(chat.messages.first.attachments.first.format).to eq('mp3')
      end
    end
  end

  describe 'pdf models' do # rubocop:disable RSpec/MultipleMemoizedHelpers
    each_model(PDF_MODELS) do |provider, model|
      it "#{provider}/#{model} understands PDFs" do
        chat = RubyLLM.chat(model: model, provider: provider)
        response = chat.ask('Summarize this document', with: { pdf: pdf_path })
        expect(response.content).to match(/pdf|document|lorem|sample/i)
        expect(response.content).not_to include('RubyLLM::Content')
        expect(chat.messages.first.attachments.first.filename).to eq('sample.pdf')
        expect(chat.messages.first.attachments.first.mime_type).to eq('application/pdf')

        response = chat.ask 'go on'
        expect(response.content).to match(/pdf|document|lorem|sample/i)
      end

      it "#{provider}/#{model} handles multiple PDFs" do
        chat = RubyLLM.chat(model: model, provider: provider)
        # Using same file twice for testing
        response = chat.ask('Compare these documents', with: [pdf_path, pdf_url])
        expect(response.content).to match(/pdf|document|lorem|sample|identical/i)
        expect(response.content).not_to include('RubyLLM::Content')
        expect(chat.messages.first.attachments.first.filename).to eq('sample.pdf')
        expect(chat.messages.first.attachments.first.mime_type).to eq('application/pdf')
        expect(chat.messages.first.attachments.second.filename).to eq('sample.pdf')
        expect(chat.messages.first.attachments.second.mime_type).to eq('application/pdf')

        response = chat.ask 'go on'
        expect(response.content).to match(/pdf|document|lorem|sample|identical/i)
      end

      it "#{provider}/#{model} can handle array of mixed files with auto-detection" do
        chat = RubyLLM.chat(model: model, provider: provider)
        prompt = 'Describe the image, then summarize the PDF. Cover both files separately.'
        response = chat.ask(prompt, with: [image_path, pdf_path])

        expect(response.content).to match(/ruby|gem|logo/i)
        expect(response.content).to match(/pdf|document|lorem|sample/i)
        expect(chat.messages.first.content).to eq(prompt)
        expect(chat.messages.first.attachments.first.filename).to eq('ruby.png')
        expect(chat.messages.first.attachments.first.mime_type).to eq('image/png')
        expect(chat.messages.first.attachments.second.filename).to eq('sample.pdf')
        expect(chat.messages.first.attachments.second.mime_type).to eq('application/pdf')
      end
    end
  end

  describe 'document URL models' do # rubocop:disable RSpec/MultipleMemoizedHelpers
    each_model(DOCUMENT_URL_MODELS) do |provider, model, info|
      it "#{provider}/#{model} reads PDFs the provider fetches from their URL" do
        chat = RubyLLM.chat(model: model, provider: provider, protocol: info[:protocol])
        response = chat.ask('Summarize this document in one sentence.', with: pdf_url)

        expect(response.content).to match(/pdf|document|lorem|sample/i)
        expect(a_request(:get, pdf_url)).not_to have_been_made
      end
    end
  end

  describe 'document models' do # rubocop:disable RSpec/MultipleMemoizedHelpers
    each_model(DOCUMENT_MODELS) do |provider, model, info|
      it "#{provider}/#{model} understands DOCX documents" do
        chat = RubyLLM.chat(model: model, provider: provider, protocol: info[:protocol])
        response = chat.ask('What is the project codename in this document? Answer with only the code.',
                            with: docx_path)

        expect(response.content).to match(/BLUE[-\s]?LANTERN[-\s]?42/i)
        attachment = chat.messages.first.attachments.first
        expect(attachment.filename).to eq('sample.docx')
        expect(attachment).to be_document
      end
    end
  end

  describe 'spreadsheet models' do # rubocop:disable RSpec/MultipleMemoizedHelpers
    each_model(SPREADSHEET_MODELS) do |provider, model, info|
      it "#{provider}/#{model} understands XLSX spreadsheets" do
        chat = RubyLLM.chat(model: model, provider: provider, protocol: info[:protocol])
        response = chat.ask('What is the spreadsheet_code value in this spreadsheet? Answer with only the code.',
                            with: xlsx_path)

        expect(response.content).to match(/ORCHID[-\s]?97/i)
        attachment = chat.messages.first.attachments.first
        expect(attachment.filename).to eq('sample.xlsx')
        expect(attachment).to be_document
      end
    end
  end

  describe 'URL attachment handling' do # rubocop:disable RSpec/MultipleMemoizedHelpers
    it 'handles URL MIME type detection without ArgumentError' do
      attachment = RubyLLM::Attachment.new(image_url)

      expect(attachment.mime_type).to be_present
    end

    it 'creates content with URL attachments' do
      message = RubyLLM::Message.new(role: :user, content: 'Describe this image', attachments: image_url)

      expect(message.attachments).not_to be_empty
      expect(message.attachments.first).to be_a(RubyLLM::Attachment)
    end

    it 'prevents ArgumentError: wrong number of arguments when processing URL attachments' do
      require 'open-uri' # required to trigger the marcel/open-uri compatibility issue

      attachment = RubyLLM::Attachment.new(image_url)

      expect { attachment.mime_type }.not_to raise_error

      expect(attachment.mime_type).to eq('image/png')
      expect(attachment.send(:url?)).to be true
    end
  end

  describe 'IO attachment handling' do # rubocop:disable RSpec/MultipleMemoizedHelpers
    it 'handles StringIO objects' do
      require 'stringio'
      text_content = 'Hello, this is a test file'
      string_io = StringIO.new(text_content)

      attachment = RubyLLM::Attachment.new(string_io)

      expect(attachment.io_like?).to be true
      expect(attachment.content).to eq(text_content)
      expect(attachment.filename).to eq('attachment')
      expect(attachment.mime_type).to eq('application/octet-stream')
    end

    it 'handles StringIO objects with filename' do
      require 'stringio'
      text_content = 'Hello, this is a test file'
      string_io = StringIO.new(text_content)

      attachment = RubyLLM::Attachment.new(string_io, filename: 'test.txt')

      expect(attachment.io_like?).to be true
      expect(attachment.content).to eq(text_content)
      expect(attachment.filename).to eq('test.txt')
      expect(attachment.mime_type).to eq('text/plain')
    end

    it 'handles Tempfile objects' do
      tempfile = Tempfile.new(['test', '.txt'])
      tempfile.write('Tempfile content')
      tempfile.rewind

      attachment = RubyLLM::Attachment.new(tempfile)

      expect(attachment.io_like?).to be true
      expect(attachment.content).to eq('Tempfile content')
      expect(attachment.filename).to be_present
      expect(attachment.mime_type).to eq('text/plain')
    end

    it 'handles File objects' do
      File.open(text_path, 'r') do |file|
        attachment = RubyLLM::Attachment.new(file)

        expect(attachment.io_like?).to be true
        expect(attachment.content).to be_present
        expect(attachment.filename).to eq('ruby.txt')
        expect(attachment.mime_type).to eq('text/plain')
      end
    end

    it 'reads path attachments in binary mode' do
      attachment = RubyLLM::Attachment.new(image_path)

      allow(File).to receive(:binread).and_call_original

      attachment.content

      expect(File).to have_received(:binread).with(attachment.source)
    end

    it 'handles ActionDispatch::Http::UploadedFile' do
      tempfile = Tempfile.new(['ruby', '.png'])
      tempfile.binmode
      File.open(image_path, 'rb') { |f| tempfile.write(f.read) }
      tempfile.rewind

      uploaded_file = ActionDispatch::Http::UploadedFile.new(
        tempfile: tempfile,
        filename: 'ruby.png',
        type: 'image/png'
      )

      attachment = RubyLLM::Attachment.new(uploaded_file)

      expect(attachment.io_like?).to be true
      expect(attachment.content).to be_present
      expect(attachment.filename).to eq('ruby.png')
      expect(attachment.mime_type).to eq('image/png')
      expect(attachment.type).to eq(:image)
    end

    it 'rewinds IO objects before reading' do
      require 'stringio'
      string_io = StringIO.new('Initial content')
      string_io.read # Move position to end

      attachment = RubyLLM::Attachment.new(string_io, filename: 'test.txt')

      expect(attachment.content).to eq('Initial content')
    end

    it 'creates content with IO attachments' do
      require 'stringio'
      string_io = StringIO.new('Test content')
      attachment = RubyLLM::Attachment.new(string_io, filename: 'test.txt')
      message = RubyLLM::Message.new(role: :user, content: 'Check this', attachments: attachment)

      expect(message.attachments).not_to be_empty
      expect(message.attachments.first).to be_a(RubyLLM::Attachment)
      expect(message.attachments.first.io_like?).to be true
      expect(message.attachments.first.filename).to eq('test.txt')
      expect(message.attachments.first.mime_type).to eq('text/plain')
    end

    it 'preserves existing attachment instances' do
      require 'stringio'
      attachment = RubyLLM::Attachment.new(StringIO.new('Test content'), filename: 'test.txt')
      message = RubyLLM::Message.new(role: :user, content: 'Check this', attachments: [attachment])

      expect(message.attachments).to contain_exactly(attachment)
    end

    it 'ignores blank attachment placeholders in arrays' do
      tempfile = Tempfile.new(['ruby', '.png'])
      tempfile.binmode
      File.open(image_path, 'rb') { |f| tempfile.write(f.read) }
      tempfile.rewind

      uploaded_file = ActionDispatch::Http::UploadedFile.new(
        tempfile: tempfile,
        filename: 'ruby.png',
        type: 'image/png'
      )

      expect { RubyLLM::Message.new(role: :user, content: 'Check this', attachments: ['', uploaded_file]) }
        .not_to raise_error

      message = RubyLLM::Message.new(role: :user, content: 'Check this', attachments: ['', uploaded_file])
      expect(message.attachments.size).to eq(1)
      expect(message.attachments.first.filename).to eq('ruby.png')
    end

    it 'ignores nil-only attachment entries' do
      message = RubyLLM::Message.new(role: :user, content: 'Check this', attachments: [nil, nil])

      expect(message.attachments).to be_empty
    end
  end
end
