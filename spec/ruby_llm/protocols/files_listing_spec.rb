# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Files do
  def list(provider, context)
    RubyLLM::UploadedFile.all(provider:, context:)
  end

  def stub_page(url, body, query: {})
    stub_request(:get, url).with(query:).to_return_json(body:)
  end

  def stub_delete(url, body = {})
    stub_request(:delete, url).to_return_json(body:)
  end

  describe RubyLLM::Protocols::OpenAI::Files do
    let(:context) { RubyLLM.context { |config| config.openai_api_key = 'test' } }
    let(:url) { 'https://api.openai.com/v1/files' }
    let(:sales) do
      { id: 'file-abc123', object: 'file', bytes: 175, created_at: 1_613_677_385, expires_at: 1_677_614_202,
        filename: 'salesOverview.pdf', purpose: 'assistants', status: 'processed' }
    end
    let(:puppy) do
      { id: 'file-abc456', object: 'file', bytes: 140, created_at: 1_613_779_121, expires_at: 1_677_614_202,
        filename: 'puppy.jsonl', purpose: 'fine-tune', status: 'processed' }
    end

    def page(file, has_more:)
      { object: 'list', data: [file], first_id: file[:id], last_id: file[:id], has_more: }
    end

    it 'pages after the last file while OpenAI has more' do
      first = stub_page(url, page(sales, has_more: true))
      second = stub_page(url, page(puppy, has_more: false), query: { after: 'file-abc123' })

      files = list(:openai, context).to_a

      expect(files.map(&:id)).to eq(%w[file-abc123 file-abc456])
      expect(files.first).to have_attributes(provider: 'openai', filename: 'salesOverview.pdf', byte_size: 175,
                                             purpose: 'assistants', created_at: Time.at(1_613_677_385))
      expect(first).to have_been_requested.once
      expect(second).to have_been_requested.once
    end

    it 'fetches only the pages the caller reads' do
      stub_page(url, page(sales, has_more: true))
      next_page = stub_page(url, page(puppy, has_more: false), query: { after: 'file-abc123' })

      expect(list(:openai, context).first.id).to eq('file-abc123')
      expect(next_page).not_to have_been_requested
    end

    it 'deletes a file' do
      request = stub_delete("#{url}/file-abc123", id: 'file-abc123', object: 'file', deleted: true)

      expect(RubyLLM::UploadedFile.delete('file-abc123', provider: :openai, context:)).to be_nil
      expect(request).to have_been_requested.once
    end

    it 'deletes a file it was given' do
      request = stub_delete("#{url}/file-abc123", id: 'file-abc123', object: 'file', deleted: true)
      file = RubyLLM::UploadedFile.new(id: 'file-abc123', provider: 'openai')

      expect(file.delete(context:)).to be(file)
      expect(request).to have_been_requested.once
    end

    it 'forgets a deleted file it confirmed earlier in the process' do
      provider = RubyLLM::Providers::OpenAI.new(context.config)
      key = ['openai', provider.account_identity, 'file-abc123']
      RubyLLM::Protocol::StoredUploads.files.fetch(key) { RubyLLM::UploadedFile.new(id: 'file-abc123') }
      stub_delete("#{url}/file-abc123", id: 'file-abc123', object: 'file', deleted: true)

      RubyLLM::UploadedFile.delete('file-abc123', provider: :openai, context:)

      rebuilt = RubyLLM::UploadedFile.new(id: 'file-abc123')
      expect(RubyLLM::Protocol::StoredUploads.files.fetch(key) { rebuilt }).to be(rebuilt)
    end

    it 'tells the application records of uploads about a deleted file' do
      records = instance_double(Class.new { def forget(_id, provider:, account:); end }, forget: 1)
      allow(RubyLLM::Protocol::StoredUploads).to receive(:records).and_return(records)
      account = RubyLLM::Providers::OpenAI.new(context.config).account_identity
      stub_delete("#{url}/file-abc123", id: 'file-abc123', object: 'file', deleted: true)

      RubyLLM::UploadedFile.delete('file-abc123', provider: :openai, context:)

      expect(records).to have_received(:forget).with('file-abc123', provider: 'openai', account:)
    end

    it 'deletes a file without records of uploads to update' do
      allow(RubyLLM::Protocol::StoredUploads).to receive(:records).and_return(nil)
      request = stub_delete("#{url}/file-abc123", id: 'file-abc123', object: 'file', deleted: true)

      RubyLLM::UploadedFile.delete('file-abc123', provider: :openai, context:)

      expect(request).to have_been_requested.once
    end

    it 'stops at an empty page even when more are promised' do
      stub_page(url, { object: 'list', data: [], has_more: true })

      expect(list(:openai, context).to_a).to eq([])
    end

    it 'raises the provider error when a delete fails' do
      stub_request(:delete, "#{url}/file_123").to_return(
        status: 404,
        body: '{"error":{"message":"No such File object: file_123"}}',
        headers: { 'Content-Type' => 'application/json' }
      )

      expect { RubyLLM::UploadedFile.delete('file_123', provider: :openai, context:) }
        .to raise_error(RubyLLM::Error, 'No such File object: file_123')
    end

    it 'forgets a file the provider no longer has and still raises its error' do
      records = instance_double(Class.new { def forget(_id, provider:, account:); end }, forget: 1)
      allow(RubyLLM::Protocol::StoredUploads).to receive(:records).and_return(records)
      account = RubyLLM::Providers::OpenAI.new(context.config).account_identity
      stub_request(:delete, "#{url}/file_123").to_return(
        status: 404,
        body: '{"error":{"message":"No such File object: file_123"}}',
        headers: { 'Content-Type' => 'application/json' }
      )

      expect { RubyLLM::UploadedFile.delete('file_123', provider: :openai, context:) }
        .to raise_error(RubyLLM::Error, 'No such File object: file_123')
      expect(records).to have_received(:forget).with('file_123', provider: 'openai', account:)
    end

    it 'keeps the records of a file it could not delete for another reason' do
      records = instance_double(Class.new { def forget(_id, provider:, account:); end }, forget: 1)
      allow(RubyLLM::Protocol::StoredUploads).to receive(:records).and_return(records)
      stub_request(:delete, "#{url}/file_123").to_return(
        status: 401,
        body: '{"error":{"message":"Incorrect API key provided"}}',
        headers: { 'Content-Type' => 'application/json' }
      )

      expect { RubyLLM::UploadedFile.delete('file_123', provider: :openai, context:) }
        .to raise_error(RubyLLM::UnauthorizedError)
      expect(records).not_to have_received(:forget)
    end

    it 'rejects a storage prefix' do
      expect { RubyLLM::UploadedFile.all(provider: :openai, context:, uri: 'gs://bucket/') }
        .to raise_error(ArgumentError, 'OpenAI list does not accept uri')
    end
  end

  describe RubyLLM::Protocols::Anthropic::Files do
    let(:context) { RubyLLM.context { |config| config.anthropic_api_key = 'test' } }
    let(:url) { 'https://api.anthropic.com/v1/files' }
    let(:beta) { { 'anthropic-beta' => 'files-api-2025-04-14' } }
    let(:document) do
      { id: 'file_011CNha8iCJcU1wXNR6q4V8w', created_at: '2025-04-15T18:37:24.100435Z',
        filename: 'document.pdf', mime_type: 'application/pdf', size_bytes: 102_400, type: 'file',
        downloadable: false }
    end

    def page(file, has_more:)
      { data: [file], has_more:, first_id: file[:id], last_id: file[:id] }
    end

    it 'pages with after_id and sends the files beta header' do
      first = stub_page(url, page(document, has_more: true), query: { limit: '1000' })
      second = stub_page(url, page(document.merge(id: 'file_2'), has_more: false),
                         query: { limit: '1000', after_id: document[:id] })

      files = list(:anthropic, context).to_a

      expect(files.map(&:id)).to eq([document[:id], 'file_2'])
      expect(files.first).to have_attributes(filename: 'document.pdf', byte_size: 102_400,
                                             mime_type: 'application/pdf', downloadable: false)
      expect(first.with(headers: beta)).to have_been_requested.once
      expect(second.with(headers: beta)).to have_been_requested.once
    end

    it 'deletes a file with the files beta header' do
      request = stub_delete("#{url}/#{document[:id]}", id: document[:id], type: 'file_deleted')

      RubyLLM::UploadedFile.delete(document[:id], provider: :anthropic, context:)

      expect(request.with(headers: beta)).to have_been_requested.once
    end
  end

  describe RubyLLM::Protocols::Gemini::Files do
    let(:context) { RubyLLM.context { |config| config.gemini_api_key = 'test' } }
    let(:url) { 'https://generativelanguage.googleapis.com/v1beta/files' }
    let(:notes) do
      { name: 'files/abc-123', displayName: 'notes.pdf', mimeType: 'application/pdf', sizeBytes: '2048',
        createTime: '2026-12-01T10:00:00Z', expirationTime: '2026-12-03T10:00:00Z', state: 'ACTIVE',
        uri: "#{url}/abc-123" }
    end

    it 'pages with pageToken until Gemini returns no token' do
      stub_page(url, { files: [notes], nextPageToken: 'next' }, query: { pageSize: '100' })
      stub_page(url, { files: [notes.merge(name: 'files/def-456')] }, query: { pageSize: '100', pageToken: 'next' })

      files = list(:gemini, context).to_a

      expect(files.map(&:id)).to eq(%w[files/abc-123 files/def-456])
      expect(files.first).to have_attributes(filename: 'notes.pdf', byte_size: 2048, status: 'ACTIVE',
                                             uri: notes[:uri])
    end

    it 'deletes a file by its id or resource name' do
      request = stub_delete("#{url}/abc-123")

      RubyLLM::UploadedFile.delete('abc-123', provider: :gemini, context:)
      RubyLLM::UploadedFile.delete('files/abc-123', provider: :gemini, context:)

      expect(request).to have_been_requested.twice
    end

    it 'forgets the resource name of a file deleted by its id' do
      records = instance_double(Class.new { def forget(_id, provider:, account:); end }, forget: 1)
      allow(RubyLLM::Protocol::StoredUploads).to receive(:records).and_return(records)
      account = RubyLLM::Providers::Gemini.new(context.config).account_identity
      stub_delete("#{url}/abc-123")

      RubyLLM::UploadedFile.delete('abc-123', provider: :gemini, context:)

      expect(records).to have_received(:forget).with('files/abc-123', provider: 'gemini', account:)
    end

    it 'follows a page token past an empty page' do
      stub_page(url, { files: [], nextPageToken: 'next' }, query: { pageSize: '100' })
      stub_page(url, { files: [notes] }, query: { pageSize: '100', pageToken: 'next' })

      expect(list(:gemini, context).map(&:id)).to eq(%w[files/abc-123])
    end

    it 'stops when Gemini repeats its page token' do
      stub_page(url, { files: [notes], nextPageToken: 'next' }, query: { pageSize: '100' })
      repeated = stub_page(url, { files: [notes], nextPageToken: 'next' },
                           query: { pageSize: '100', pageToken: 'next' })

      expect(list(:gemini, context).first(3).size).to eq(2)
      expect(repeated).to have_been_requested.once
    end

    it 'stops when Gemini returns a page token it already followed' do
      stub_page(url, { files: [], nextPageToken: 'first' }, query: { pageSize: '100' })
      first = stub_page(url, { files: [], nextPageToken: 'second' }, query: { pageSize: '100', pageToken: 'first' })
      stub_page(url, { files: [], nextPageToken: 'first' }, query: { pageSize: '100', pageToken: 'second' })

      expect(list(:gemini, context).to_a).to eq([])
      expect(first).to have_been_requested.once
    end
  end

  describe RubyLLM::Protocols::XAI::Files do
    let(:context) { RubyLLM.context { |config| config.xai_api_key = 'test' } }
    let(:url) { 'https://api.x.ai/v1/files' }

    def xai_file(id)
      { id:, object: 'file', bytes: 12_345, created_at: 1_762_345_678, expires_at: nil, filename: 'document.pdf',
        purpose: '' }
    end

    it 'pages with pagination_token and stops at a short page' do
      full = Array.new(100) { |index| xai_file("file_#{index}") }
      stub_page(url, { data: full, pagination_token: 'tok' }, query: { limit: '100' })
      stub_page(url, { data: [xai_file('file_last')], pagination_token: 'file_last' },
                query: { limit: '100', pagination_token: 'tok' })

      files = list(:xai, context).to_a

      expect(files.size).to eq(101)
      expect(files.last).to have_attributes(id: 'file_last', byte_size: 12_345, filename: 'document.pdf')
    end

    it 'deletes a file' do
      request = stub_delete("#{url}/file_a128090d", id: 'file_a128090d', deleted: true)

      RubyLLM::UploadedFile.delete('file_a128090d', provider: :xai, context:)

      expect(request).to have_been_requested.once
    end
  end

  describe RubyLLM::Protocols::Mistral::Files do
    let(:context) { RubyLLM.context { |config| config.mistral_api_key = 'test' } }
    let(:url) { 'https://api.mistral.ai/v1/files' }

    def mistral_file(id)
      { id:, object: 'file', bytes: nil, created_at: 1_759_491_994, filename: 'batch.jsonl', purpose: 'batch',
        sample_type: 'batch_result', source: 'mistral', num_lines: 2, mimetype: 'application/jsonl' }
    end

    it 'pages by page number while pages come back full' do
      full = Array.new(100) { |index| mistral_file("file-#{index}") }
      stub_page(url, { data: full, object: 'list' }, query: { page: '0', page_size: '100' })
      stub_page(url, { data: [mistral_file('last')], object: 'list', total: 101 },
                query: { page: '1', page_size: '100' })

      files = list(:mistral, context).to_a

      expect(files.size).to eq(101)
      expect(files.last).to have_attributes(id: 'last', mime_type: 'application/jsonl', purpose: 'batch')
    end
  end

  describe RubyLLM::Protocols::OpenRouter::Files do
    let(:context) { RubyLLM.context { |config| config.openrouter_api_key = 'test' } }
    let(:url) { 'https://openrouter.ai/api/v1/files' }
    let(:notes) do
      { _shape: 'openrouter', id: 'or_file_example', type: 'file', filename: 'meeting-notes.txt',
        mime_type: 'text/plain', size_bytes: 65, created_at: '2026-08-04T17:06:42.000Z', downloadable: false }
    end

    it 'pages with the cursor OpenRouter returns' do
      stub_page(url, { _shape: 'openrouter', data: [notes], has_more: true, cursor: 'example-next-page-cursor' },
                query: { limit: '1000' })
      stub_page(url, { _shape: 'openrouter', data: [notes.merge(id: 'or_file_2')], has_more: false, cursor: nil },
                query: { limit: '1000', cursor: 'example-next-page-cursor' })

      files = list(:openrouter, context).to_a

      expect(files.map(&:id)).to eq(%w[or_file_example or_file_2])
      expect(files.first).to have_attributes(filename: 'meeting-notes.txt', byte_size: 65, mime_type: 'text/plain')
    end

    it 'deletes a file' do
      request = stub_delete("#{url}/or_file_example", id: 'or_file_example', type: 'file_deleted')

      RubyLLM::UploadedFile.delete('or_file_example', provider: :openrouter, context:)

      expect(request).to have_been_requested.once
    end
  end

  describe RubyLLM::Protocols::Perplexity::Files do
    let(:context) { RubyLLM.context { |config| config.perplexity_api_key = 'test' } }
    let(:url) { 'https://api.perplexity.ai/v1/files' }

    it 'pages batch files with after_id' do
      batch = { id: 'file_01M5FP1KVAMZBDAPV8KXYR8478', object: 'file', filename: 'anthropic.jsonl', purpose: 'batch' }
      stub_page(url, { object: 'list', has_more: true, last_id: batch[:id], data: [batch] }, query: { limit: '100' })
      stub_page(url, { object: 'list', has_more: false, data: [] }, query: { limit: '100', after_id: batch[:id] })

      expect(list(:perplexity, context).map(&:filename)).to eq(['anthropic.jsonl'])
    end

    it 'deletes a batch file' do
      request = stub_delete("#{url}/file_1", id: 'file_1', object: 'file', deleted: true)

      RubyLLM::UploadedFile.delete('file_1', provider: :perplexity, context:)

      expect(request).to have_been_requested.once
    end

    it 'refuses to delete a file an Agent response generated' do
      expect { RubyLLM::UploadedFile.delete('resp_1/files/file_1', provider: :perplexity, context:) }
        .to raise_error(RubyLLM::Error, 'Perplexity does not support deleting response files')
    end
  end

  describe RubyLLM::Protocols::Cohere::Datasets do
    let(:context) { RubyLLM.context { |config| config.cohere_api_key = 'test' } }
    let(:url) { 'https://api.cohere.com/v1/datasets' }

    def dataset(id)
      { id:, name: 'ruby', created_at: '2024-01-15T09:30:00Z', updated_at: '2024-01-15T09:30:00Z',
        dataset_type: 'embed-input', validation_status: 'validated' }
    end

    it 'pages by offset while pages come back full' do
      full = Array.new(100) { |index| dataset("dataset_#{index}") }
      stub_page(url, { datasets: full }, query: { limit: '100', offset: '0' })
      stub_page(url, { datasets: [] }, query: { limit: '100', offset: '100' })

      files = list(:cohere, context).to_a

      expect(files.size).to eq(100)
      expect(files.first).to have_attributes(id: 'dataset_0', purpose: 'embed-input', status: 'validated',
                                             filename: 'ruby.jsonl')
    end

    it 'stops after a short page' do
      stub_page(url, { datasets: [dataset('dataset_0')] }, query: { limit: '100', offset: '0' })

      expect(list(:cohere, context).map(&:id)).to eq(['dataset_0'])
    end

    it 'deletes a dataset' do
      request = stub_delete("#{url}/dataset_ruby")

      RubyLLM::UploadedFile.delete('dataset_ruby', provider: :cohere, context:)

      expect(request).to have_been_requested.once
    end
  end

  describe RubyLLM::Protocols::ElevenLabs::Assets do
    let(:context) { RubyLLM.context { |config| config.elevenlabs_api_key = 'test' } }
    let(:url) { 'https://api.elevenlabs.io/v1/assets' }
    let(:intro) do
      { asset_id: '5xM2KqOnZyce22SPZ9d4', name: 'podcast-intro.mp3', mime_type: 'audio/mpeg',
        created_at_unix: 1_721_520_000, content_url: 'https://assets.example.test/content' }
    end

    it 'pages with next_cursor while ElevenLabs has more' do
      processing = intro.merge(asset_id: 'asset_2', content_url: nil)
      stub_page(url, { assets: [intro], next_cursor: 'eyJvZmZzZXQiOjEwfQ', has_more: true },
                query: { page_size: '100' })
      stub_page(url, { assets: [processing], next_cursor: nil, has_more: false },
                query: { page_size: '100', cursor: 'eyJvZmZzZXQiOjEwfQ' })

      files = list(:elevenlabs, context).to_a

      expect(files.map(&:id)).to eq(%w[5xM2KqOnZyce22SPZ9d4 asset_2])
      expect(files.map(&:status)).to eq(%w[ready processing])
    end

    it 'deletes an asset' do
      request = stub_request(:delete, "#{url}/asset_2").to_return(status: 204)

      RubyLLM::UploadedFile.delete('asset_2', provider: :elevenlabs, context:)

      expect(request).to have_been_requested.once
    end

    it 'leaves the records of uploads alone, since it keeps none for an account' do
      records = instance_double(Class.new { def forget(_id, provider:, account:); end }, forget: 1)
      allow(RubyLLM::Protocol::StoredUploads).to receive(:records).and_return(records)
      stub_request(:delete, "#{url}/asset_2").to_return(status: 204)

      RubyLLM::UploadedFile.delete('asset_2', provider: :elevenlabs, context:)

      expect(records).not_to have_received(:forget)
    end
  end

  describe RubyLLM::Protocols::MiniMax::Files do
    let(:context) { RubyLLM.context { |config| config.minimax_api_key = 'test' } }
    let(:success) { { status_code: 0, status_msg: 'success' } }

    def minimax_file(id, created_at)
      { file_id: id, bytes: 5_896_337, created_at:, filename: "#{id}.tar", purpose: 't2a_async_input' }
    end

    it 'lists the files of every purpose' do
      files = [minimax_file(297_990_555_456_011, 1_699_964_873), minimax_file(297_990_555_456_911, 1_700_469_398)]
      stub_page('https://api.minimax.io/v1/files/list', { files:, base_resp: success })

      listed = list(:minimax, context).to_a

      expect(listed.map(&:id)).to eq(%w[297990555456011 297990555456911])
      expect(listed.first).to have_attributes(byte_size: 5_896_337, purpose: 't2a_async_input', downloadable: false)
    end

    it 'fetches nothing until the list is read' do
      request = stub_page('https://api.minimax.io/v1/files/list', { files: [], base_resp: success })

      list(:minimax, context).first(0)

      expect(request).not_to have_been_requested
    end

    it 'deletes a file with the purpose MiniMax reports for it' do
      file = minimax_file(297_990_555_456_011, 1_699_964_873)
      stub_page('https://api.minimax.io/v1/files/retrieve', { file:, base_resp: success },
                query: { file_id: '297990555456011' })
      request = stub_request(:post, 'https://api.minimax.io/v1/files/delete')
                .with(body: '{"file_id":297990555456011,"purpose":"t2a_async_input"}')
                .to_return_json(body: { file_id: 297_990_555_456_011, base_resp: success })

      RubyLLM::UploadedFile.delete('297990555456011', provider: :minimax, context:)

      expect(request).to have_been_requested.once
    end

    it 'raises the error MiniMax reports in base_resp' do
      failure = { base_resp: { status_code: 2049, status_msg: 'invalid api key' } }
      stub_page('https://api.minimax.io/v1/files/list', failure)

      expect { list(:minimax, context).to_a }.to raise_error(RubyLLM::Error, /invalid api key/)
    end
  end

  describe RubyLLM::Protocols::ZAI::Files do
    let(:context) { RubyLLM.context { |config| config.zai_api_key = 'test' } }

    it 'refuses to list or delete files' do
      expect { RubyLLM::UploadedFile.all(provider: :zai, context:).to_a }
        .to raise_error(RubyLLM::Error, 'Z.ai does not support listing uploaded files')
      expect { RubyLLM::UploadedFile.delete('file_1', provider: :zai, context:) }
        .to raise_error(RubyLLM::Error, 'Z.ai does not support deleting uploaded files')
    end
  end

  it 'refuses providers without a Files API' do
    context = RubyLLM.context { |config| config.ollama_api_base = 'http://localhost:11434/v1' }

    expect { RubyLLM::UploadedFile.all(provider: :ollama, context:) }
      .to raise_error(RubyLLM::Error, "ollama doesn't support file listing")
    expect { RubyLLM::UploadedFile.delete('file_1', provider: :ollama, context:) }
      .to raise_error(RubyLLM::Error, "ollama doesn't support file deletion")
  end
end
