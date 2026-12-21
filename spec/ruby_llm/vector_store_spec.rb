# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::VectorStore do
  let(:fixture_path) { File.expand_path('../fixtures/ruby.txt', __dir__) }

  def document(status)
    RubyLLM::VectorStore::Document.new(id: "doc-#{status}", filename: "#{status}.txt", status:)
  end

  describe '#wait' do
    let(:provider) { instance_double(RubyLLM::Providers::OpenAI) }
    let(:store) { described_class.new(id: 'vs_1', provider: 'openai', provider_instance: provider) }

    before do
      current = described_class.new(id: 'vs_1', name: 'Docs', document_count: 1, byte_size: 10,
                                    metadata: { 'id' => 'vs_1' })
      allow(provider).to receive(:find_vector_store).with('vs_1').and_return(current)
    end

    it 'polls until no document is processing' do
      allow(provider).to receive(:list_vector_store_documents).with('vs_1')
                                                              .and_return([document(:processing)], [document(:ready)])

      expect(store.wait(interval: 0)).to be(store)
      expect(provider).to have_received(:list_vector_store_documents).twice
    end

    it 'keeps polling until the listing catches up with the store count' do
      allow(provider).to receive(:list_vector_store_documents).and_return([], [document(:ready)])

      expect(store.wait(interval: 0)).to have_attributes(name: 'Docs', document_count: 1, byte_size: 10,
                                                         metadata: { 'id' => 'vs_1' })
      expect(provider).to have_received(:list_vector_store_documents).twice
    end

    it 'raises when a document fails to index' do
      failed = RubyLLM::VectorStore::Document.new(id: 'doc', filename: 'bad.bin', status: :failed,
                                                  error: 'unsupported file')
      allow(provider).to receive(:list_vector_store_documents).and_return([failed])

      expect { store.wait }.to raise_error(RubyLLM::Error, 'bad.bin: unsupported file failed to index in vs_1')
    end

    it 'raises once the timeout passes' do
      allow(provider).to receive(:list_vector_store_documents).and_return([document(:processing)])

      expect { store.wait(timeout: 0) }.to raise_error(RubyLLM::Error, 'vs_1 is still indexing after 0 seconds')
    end

    it 'removes a document given as an object or an id' do
      allow(provider).to receive(:remove_vector_store_document)

      store.remove(document(:ready)).remove('doc-2')

      expect(provider).to have_received(:remove_vector_store_document).with('vs_1', 'doc-ready')
      expect(provider).to have_received(:remove_vector_store_document).with('vs_1', 'doc-2')
    end
  end

  describe RubyLLM::VectorStore::Document do
    it 'answers one predicate per status' do
      expect(document(:ready)).to have_attributes(ready?: true, processing?: false, failed?: false)
    end

    it 'rejects an unknown status' do
      expect { document(:done) }.to raise_error(ArgumentError, /Unknown document status/)
    end
  end

  it 'keeps an empty Hash when the provider sent no data' do
    expect(described_class.new(id: 'vs_1').metadata).to eq({})
    expect(document(:ready).metadata).to eq({})
  end

  it 'inspects as one line' do
    store = described_class.new(id: 'vs_1', provider: 'openai', name: 'Docs', document_count: 2)

    expect(store.inspect)
      .to eq('#<RubyLLM::VectorStore id: "vs_1", provider: "openai", name: "Docs", document_count: 2>')
    expect(document(:ready).inspect)
      .to eq('#<RubyLLM::VectorStore::Document id: "doc-ready", filename: "ready.txt", status: :ready>')
  end

  it 'uses the provider of the default model when none is given' do
    context = RubyLLM.context do |config|
      config.openai_api_key = 'test'
      config.default_model = 'gpt-5.4'
    end
    request = stub_request(:get, 'https://api.openai.com/v1/vector_stores/vs_1')
              .to_return_json(body: { id: 'vs_1', name: 'Docs' })

    expect(described_class.find('vs_1', context:).provider).to eq('openai')
    expect(request).to have_been_requested
  end

  it 'sends every create and add once, never retried' do
    config = RubyLLM::Configuration.new.tap do |c|
      c.openai_api_key = c.gemini_api_key = c.mistral_api_key = c.xai_api_key = 'test'
      c.xai_management_api_key = 'test'
    end
    providers = { openai: RubyLLM::Providers::OpenAI.new(config), gemini: RubyLLM::Providers::Gemini.new(config),
                  mistral: RubyLLM::Providers::Mistral.new(config), xai: RubyLLM::Providers::XAI.new(config) }
    connections = providers.values_at(:openai, :gemini, :mistral).map(&:connection) <<
                  providers[:xai].management_connection
    connections.each do |connection|
      allow(connection).to receive(:post).and_raise(RubyLLM::ServerError, 'down')
    end
    uploaded = RubyLLM::UploadedFile.new(id: 'file_1')
    deleted = instance_double(Faraday::Response, success?: true)
    providers.each_value do |provider|
      allow(provider).to receive_messages(upload_file: uploaded, delete_file: deleted)
      expect { provider.create_vector_store('Docs') }.to raise_error(RubyLLM::ServerError)
      expect { provider.add_vector_store_document('store_1', fixture_path) }.to raise_error(RubyLLM::ServerError)
    end

    connections.each do |connection|
      expect(connection).to have_received(:post).at_least(:once)
      expect(connection).not_to have_received(:post).with(anything, anything, hash_including(idempotent: true))
      expect(connection).not_to have_received(:post).with(anything, anything, hash_excluding(:idempotent))
    end
  end

  it 'raises for a provider without vector stores' do
    context = RubyLLM.context { |config| config.anthropic_api_key = 'test' }

    expect { described_class.all(provider: :anthropic, context:) }
      .to raise_error(RubyLLM::Error, "anthropic doesn't support vector stores")
  end

  describe 'on OpenAI' do
    let(:context) { RubyLLM.context { |config| config.openai_api_key = 'test' } }
    let(:base) { 'https://api.openai.com/v1' }
    let(:store_body) do
      { id: 'vs_abc123', object: 'vector_store', created_at: 1_699_061_776, name: 'Handbook',
        usage_bytes: 139_920, status: 'completed',
        file_counts: { in_progress: 0, completed: 3, failed: 0, cancelled: 0, total: 3 } }
    end

    it 'creates a store with provider options' do
      expires_after = { anchor: 'last_active_at', days: 7 }
      request = stub_request(:post, "#{base}/vector_stores")
                .with(body: { name: 'Handbook', expires_after: })
                .to_return_json(body: store_body)

      store = described_class.create('Handbook', provider: :openai, context:, provider_options: { expires_after: })

      expect(request).to have_been_requested
      expect(store).to have_attributes(id: 'vs_abc123', provider: 'openai', name: 'Handbook',
                                       created_at: Time.at(1_699_061_776), document_count: 3, byte_size: 139_920)
    end

    it 'lists every page of stores' do
      stub_request(:get, "#{base}/vector_stores?limit=100")
        .to_return_json(body: { object: 'list', data: [store_body], last_id: 'vs_abc123', has_more: true })
      stub_request(:get, "#{base}/vector_stores?limit=100&after=vs_abc123")
        .to_return_json(body: { object: 'list', data: [store_body.merge(id: 'vs_def456')], last_id: 'vs_def456',
                                has_more: false })

      expect(described_class.all(provider: :openai, context:).map(&:id)).to eq(%w[vs_abc123 vs_def456])
    end

    it 'uploads a file and attaches it with attributes' do
      stub_request(:post, "#{base}/files")
        .with { |req| req.body.include?('name="purpose"') && req.body.include?('assistants') }
        .to_return_json(body: { id: 'file-abc123', object: 'file', bytes: 120, filename: 'ruby.txt' })
      attach = stub_request(:post, "#{base}/vector_stores/vs_abc123/files")
               .with(body: { file_id: 'file-abc123', attributes: { team: 'support', year: 2026 } })
               .to_return_json(body: { id: 'file-abc123', object: 'vector_store.file', usage_bytes: 1234,
                                       created_at: 1_698_107_661, vector_store_id: 'vs_abc123',
                                       status: 'in_progress', last_error: nil,
                                       attributes: { team: 'support', year: 2026 } })
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      document = store.add(fixture_path, attributes: { team: 'support', year: 2026 })

      expect(attach).to have_been_requested
      expect(document).to have_attributes(id: 'file-abc123', filename: 'ruby.txt', status: :processing,
                                          created_at: Time.at(1_698_107_661),
                                          attributes: { 'team' => 'support', 'year' => 2026 })
    end

    it 'deletes the uploaded file when attaching it fails' do
      stub_request(:post, "#{base}/files").to_return_json(body: { id: 'file-abc123', filename: 'ruby.txt' })
      stub_request(:post, "#{base}/vector_stores/vs_abc123/files")
        .to_return_json(status: 404, body: { error: { message: 'No vector store found' } })
      cleanup = stub_request(:delete, "#{base}/files/file-abc123").to_return_json(body: { deleted: true })
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.add(fixture_path) }.to raise_error(RubyLLM::Error)
      expect(cleanup).to have_been_requested
    end

    it 'keeps the attach error when deleting the uploaded file fails too' do
      stub_request(:post, "#{base}/files").to_return_json(body: { id: 'file-abc123', filename: 'ruby.txt' })
      stub_request(:post, "#{base}/vector_stores/vs_abc123/files")
        .to_return_json(status: 404, body: { error: { message: 'No vector store found' } })
      stub_request(:delete, "#{base}/files/file-abc123").to_return_json(status: 503, body: { error: { message: 'x' } })
      allow(RubyLLM.logger).to receive(:warn)
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.add(fixture_path) }.to raise_error(RubyLLM::Error, 'No vector store found')
      expect(RubyLLM.logger).to have_received(:warn).with(/Could not clean up file-abc123/)
    end

    it 'deletes nothing when the upload fails' do
      stub_request(:post, "#{base}/files").to_return_json(status: 500, body: { error: { message: 'down' } })
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.add(fixture_path) }.to raise_error(RubyLLM::ServerError)
      expect(a_request(:delete, /files/)).not_to have_been_made
    end

    it 'treats a file that is already gone as removed' do
      stub_request(:delete, "#{base}/vector_stores/vs_abc123/files/file-1").to_return_json(body: { deleted: true })
      stub_request(:delete, "#{base}/files/file-1")
        .to_return_json(status: 404, body: { error: { message: 'No such File' } })
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect(store.remove('file-1')).to be(store)
    end

    it 'keeps the file of a document the store does not hold' do
      stub_request(:delete, "#{base}/vector_stores/vs_abc123/files/file-1")
        .to_return_json(status: 404, body: { error: { message: 'No file found' } })
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.remove('file-1') }.to raise_error(RubyLLM::Error, 'No file found')
      expect(a_request(:delete, "#{base}/files/file-1")).not_to have_been_made
    end

    it 'rejects document ids that are not one path segment' do
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      ['..', '.', '', 'file-1/x', '..#x', '..?x=1'].each do |id|
        expect { store.remove(id) }.to raise_error(ArgumentError, /is not a document id/)
      end
      expect(a_request(:delete, /.*/)).not_to have_been_made
    end

    it 'deletes no file unless the provider confirms the detach' do
      stub_request(:delete, "#{base}/vector_stores/vs_abc123/files/file-1").to_return(status: 302)
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.remove('file-1') }.to raise_error(RubyLLM::Error, /was not deleted \(HTTP 302\)/)
      expect(a_request(:delete, "#{base}/files/file-1")).not_to have_been_made
    end

    it 'keeps an upload whose attach outcome is unknown' do
      stub_request(:post, "#{base}/files").to_return_json(body: { id: 'file-abc123', filename: 'ruby.txt' })
      stub_request(:post, "#{base}/vector_stores/vs_abc123/files").to_timeout
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.add(fixture_path) }.to raise_error(RubyLLM::ConnectionError)
      expect(a_request(:delete, /files/)).not_to have_been_made
    end

    it 'raises other errors while detaching a document' do
      stub_request(:delete, "#{base}/vector_stores/vs_abc123/files/file-1")
        .to_return_json(status: 403, body: { error: { message: 'Forbidden' } })
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.remove('file-1') }.to raise_error(RubyLLM::ForbiddenError)
      expect(a_request(:delete, "#{base}/files/file-1")).not_to have_been_made
    end

    it 'raises other errors while deleting a file' do
      stub_request(:delete, "#{base}/vector_stores/vs_abc123/files/file-1").to_return_json(body: { deleted: true })
      stub_request(:delete, "#{base}/files/file-1")
        .to_return_json(status: 403, body: { error: { message: 'Forbidden' } })
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.remove('file-1') }.to raise_error(RubyLLM::ForbiddenError)
    end

    it 'raises when the provider does not confirm the file delete' do
      stub_request(:delete, "#{base}/vector_stores/vs_abc123/files/file-1").to_return_json(body: { deleted: true })
      stub_request(:delete, "#{base}/files/file-1").to_return(status: 302)
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.remove('file-1') }.to raise_error(RubyLLM::Error, 'file-1 was not deleted (HTTP 302)')
    end

    it 'raises an error without a response while deleting a file' do
      provider = RubyLLM::Providers::OpenAI.new(context.config)
      stub_request(:delete, "#{base}/vector_stores/vs_abc123/files/file-1").to_return_json(body: { deleted: true })
      allow(provider).to receive(:delete_file).and_raise(RubyLLM::Error, 'connection reset')

      expect { described_class.new(id: 'vs_abc123', provider_instance: provider).remove('file-1') }
        .to raise_error(RubyLLM::Error, 'connection reset')
    end

    it 'reads failed documents with their error' do
      stub_request(:get, "#{base}/vector_stores/vs_abc123/files?limit=100")
        .to_return_json(body: { object: 'list', has_more: false, data: [
                          { id: 'file-1', object: 'vector_store.file', status: 'failed', usage_bytes: 0,
                            last_error: { code: 'unsupported_file', message: 'Unsupported file type' } }
                        ] })
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect(store.documents.first).to have_attributes(status: :failed, error: 'Unsupported file type')
    end

    it 'removes a document and the file behind it' do
      detach = stub_request(:delete, "#{base}/vector_stores/vs_abc123/files/file-1")
               .to_return_json(body: { id: 'file-1', object: 'vector_store.file.deleted', deleted: true })
      file = stub_request(:delete, "#{base}/files/file-1").to_return_json(body: { id: 'file-1', deleted: true })
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      store.remove('file-1')

      expect([detach, file]).to all(have_been_requested)
    end

    it 'stops chats reusing the file removed with a document' do
      stub_request(:delete, "#{base}/vector_stores/vs_abc123/files/file-gone").to_return_json(body: { deleted: true })
      stub_request(:delete, "#{base}/files/file-gone").to_return_json(body: { id: 'file-gone', deleted: true })
      provider = RubyLLM::Providers::OpenAI.new(context.config)

      expect { described_class.new(id: 'vs_abc123', provider_instance: provider).remove('file-gone') }
        .to change { RubyLLM::Protocol::StoredUploads.deleted?(provider, 'file-gone') }.from(false).to(true)
    end

    it 'deletes the store with its files' do
      stub_request(:get, "#{base}/vector_stores/vs_abc123/files?limit=100")
        .to_return_json(body: { object: 'list', has_more: false,
                                data: [{ id: 'file-1', object: 'vector_store.file', status: 'completed' }] })
      file = stub_request(:delete, "#{base}/files/file-1").to_return_json(body: { id: 'file-1', deleted: true })
      store_request = stub_request(:delete, "#{base}/vector_stores/vs_abc123")
                      .to_return_json(body: { id: 'vs_abc123', object: 'vector_store.deleted', deleted: true })
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      store.delete

      expect([file, store_request]).to all(have_been_requested)
    end

    it 'tries every file after the store is gone and names the ones left' do
      stub_request(:get, "#{base}/vector_stores/vs_abc123/files?limit=100")
        .to_return_json(body: { object: 'list', has_more: false,
                                data: [{ id: 'file-1', object: 'vector_store.file', status: 'completed' },
                                       { id: 'file-2', object: 'vector_store.file', status: 'completed' }] })
      stub_request(:delete, "#{base}/vector_stores/vs_abc123").to_return_json(body: { deleted: true })
      stub_request(:delete, "#{base}/files/file-1").to_return_json(status: 503, body: { error: { message: 'x' } })
      second = stub_request(:delete, "#{base}/files/file-2").to_return_json(body: { deleted: true })
      allow(RubyLLM.logger).to receive(:warn)
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.delete }.to raise_error(RubyLLM::Error, 'Deleted vs_abc123, but not its files file-1')
      expect(second).to have_been_requested
      expect(RubyLLM.logger).to have_received(:warn).with(/Could not delete file-1/)
    end

    it 'names a file whose delete the provider does not confirm' do
      stub_request(:get, "#{base}/vector_stores/vs_abc123/files?limit=100")
        .to_return_json(body: { object: 'list', has_more: false,
                                data: [{ id: 'file-1', object: 'vector_store.file', status: 'completed' }] })
      stub_request(:delete, "#{base}/vector_stores/vs_abc123").to_return_json(body: { deleted: true })
      stub_request(:delete, "#{base}/files/file-1").to_return(status: 302)
      allow(RubyLLM.logger).to receive(:warn)
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.delete }.to raise_error(RubyLLM::Error, 'Deleted vs_abc123, but not its files file-1')
    end

    it 'keeps the files when the provider refuses to delete the store' do
      stub_request(:get, "#{base}/vector_stores/vs_abc123/files?limit=100")
        .to_return_json(body: { object: 'list', has_more: false,
                                data: [{ id: 'file-1', object: 'vector_store.file', status: 'completed' }] })
      stub_request(:delete, "#{base}/vector_stores/vs_abc123")
        .to_return_json(status: 403, body: { error: { message: 'Forbidden' } })
      store = described_class.new(id: 'vs_abc123', provider_instance: RubyLLM::Providers::OpenAI.new(context.config))

      expect { store.delete }.to raise_error(RubyLLM::ForbiddenError)
      expect(a_request(:delete, "#{base}/files/file-1")).not_to have_been_made
    end
  end

  describe 'on Azure' do
    it 'uses the Azure OpenAI v1 vector store endpoints' do
      context = RubyLLM.context do |config|
        config.azure_api_base = 'https://example.openai.azure.com'
        config.azure_api_key = 'test'
      end
      request = stub_request(:get, 'https://example.openai.azure.com/openai/v1/vector_stores/vs_1')
                .to_return_json(body: { id: 'vs_1', object: 'vector_store', name: 'Docs' })

      expect(described_class.find('vs_1', provider: :azure, context:).name).to eq('Docs')
      expect(request).to have_been_requested
    end
  end

  describe 'on Gemini' do
    let(:base) { 'https://generativelanguage.googleapis.com/v1beta' }
    let(:provider) do
      RubyLLM::Providers::Gemini.new(RubyLLM::Configuration.new.tap { |config| config.gemini_api_key = 'test' })
    end
    let(:store) { described_class.new(id: 'fileSearchStores/handbook-123', provider_instance: provider) }
    let(:document_body) do
      { name: 'fileSearchStores/handbook-123/documents/ruby-abc', displayName: 'ruby.txt',
        customMetadata: [{ key: 'team', stringValue: 'support' }, { key: 'year', numericValue: 2026 },
                         { key: 'tags', stringListValue: { values: %w[a b] } }],
        state: 'STATE_ACTIVE', sizeBytes: '120', mimeType: 'text/plain', createTime: '2026-12-18T10:00:00Z' }
    end

    it 'creates a store from its display name' do
      request = stub_request(:post, "#{base}/fileSearchStores")
                .with(body: { displayName: 'Handbook' })
                .to_return_json(body: { name: 'fileSearchStores/handbook-123', displayName: 'Handbook',
                                        createTime: '2026-12-18T10:00:00Z', activeDocumentsCount: '2',
                                        pendingDocumentsCount: '1', sizeBytes: '2048' })

      created = described_class.create('Handbook', provider: :gemini,
                                                   context: RubyLLM.context { |config| config.gemini_api_key = 'test' })

      expect(request).to have_been_requested
      expect(created).to have_attributes(id: 'fileSearchStores/handbook-123', name: 'Handbook',
                                         document_count: 3, byte_size: 2048)
    end

    it 'imports an uploaded file and waits for the operation' do
      allow(provider).to receive(:upload_file)
        .and_return(RubyLLM::UploadedFile.new(id: 'files/abc', filename: 'ruby.txt'))
      import = stub_request(:post, "#{base}/fileSearchStores/handbook-123:importFile")
               .with(body: { fileName: 'files/abc',
                             customMetadata: [{ key: 'team', stringValue: 'support' },
                                              { key: 'year', numericValue: 2026 },
                                              { key: 'tags', stringListValue: { values: %w[a b] } }] })
               .to_return_json(body: { name: 'fileSearchStores/handbook-123/operations/op-1', done: true,
                                       response: { parent: 'fileSearchStores/handbook-123',
                                                   documentName: 'fileSearchStores/handbook-123/documents/ruby-abc' } })
      stub_request(:get, "#{base}/fileSearchStores/handbook-123/documents/ruby-abc").to_return_json(body: document_body)
      staged = stub_request(:delete, "#{base}/files/abc").to_return_json(body: {})

      document = store.add(fixture_path, attributes: { team: 'support', year: 2026, tags: %w[a b] })

      expect([import, staged]).to all(have_been_requested)
      expect(document).to have_attributes(id: 'fileSearchStores/handbook-123/documents/ruby-abc', status: :ready,
                                          filename: 'ruby.txt', byte_size: 120,
                                          attributes: { 'team' => 'support', 'year' => 2026, 'tags' => %w[a b] })
    end

    it 'lists stores and accepts bare store and document ids' do
      stub_request(:get, "#{base}/fileSearchStores?pageSize=20")
        .to_return_json(body: { fileSearchStores: [{ name: 'fileSearchStores/handbook-123',
                                                     displayName: 'Handbook' }] })
      allow(provider).to receive(:upload_file).and_return(RubyLLM::UploadedFile.new(id: 'files/abc'))
      import = stub_request(:post, "#{base}/fileSearchStores/handbook-123:importFile")
               .with(body: { fileName: 'files/abc' })
               .to_return_json(body: { name: 'fileSearchStores/handbook-123/operations/op-1', done: true,
                                       response: { documentName: 'ruby-abc' } })
      stub_request(:get, "#{base}/fileSearchStores/handbook-123/documents/ruby-abc").to_return_json(body: document_body)
      stub_request(:delete, "#{base}/files/abc").to_return_json(body: {})

      expect(provider.list_vector_stores.map(&:name)).to eq(['Handbook'])
      expect(described_class.new(id: 'handbook-123', provider_instance: provider).add(fixture_path).ready?).to be(true)
      expect(import).to have_been_requested
    end

    it 'gives up on an import that outlasts the timeout' do
      protocol = RubyLLM::Protocols::Gemini::FileSearchStores.new(provider)
      stub_const('RubyLLM::Protocols::Gemini::FileSearchStores::OPERATION_TIMEOUT', 0)

      expect { protocol.send(:await_operation, { 'name' => 'fileSearchStores/handbook-123/operations/op-1' }) }
        .to raise_error(RubyLLM::Error, /still importing/)
    end

    it 'polls a failed import until it is done and deletes the staged upload' do
      protocol = RubyLLM::Protocols::Gemini::FileSearchStores.new(provider)
      allow(protocol).to receive(:sleep)
      allow(provider).to receive(:upload_file).and_return(RubyLLM::UploadedFile.new(id: 'files/abc'))
      stub_request(:post, "#{base}/fileSearchStores/handbook-123:importFile")
        .to_return_json(body: { name: 'fileSearchStores/handbook-123/operations/op-1' })
      stub_request(:get, "#{base}/fileSearchStores/handbook-123/operations/op-1")
        .to_return_json(body: { name: 'fileSearchStores/handbook-123/operations/op-1', done: true,
                                error: { code: 3, message: 'Unsupported MIME type' } })
      staged = stub_request(:delete, "#{base}/files/abc").to_return_json(body: {})

      expect { protocol.add('fileSearchStores/handbook-123', fixture_path) }
        .to raise_error(RubyLLM::Error, 'Unsupported MIME type')
      expect(protocol).to have_received(:sleep).with(2).once
      expect(staged).to have_been_requested
    end

    it 'keeps the staged upload while an import may still finish' do
      stub_const('RubyLLM::Protocols::Gemini::FileSearchStores::OPERATION_TIMEOUT', 0)
      allow(provider).to receive(:upload_file).and_return(RubyLLM::UploadedFile.new(id: 'files/abc'))
      stub_request(:post, "#{base}/fileSearchStores/handbook-123:importFile")
        .to_return_json(body: { name: 'fileSearchStores/handbook-123/operations/op-1' })

      expect { store.add(fixture_path) }.to raise_error(RubyLLM::Error, /still importing/)
      expect(a_request(:delete, "#{base}/files/abc")).not_to have_been_made
    end

    it 'checks attributes before uploading anything' do
      allow(provider).to receive(:upload_file)

      expect { store.add(fixture_path, attributes: { draft: true }) }.to raise_error(ArgumentError)
      expect(provider).not_to have_received(:upload_file)
    end

    it 'rejects a document from another store' do
      expect { store.remove('fileSearchStores/other-456/documents/ruby-abc') }
        .to raise_error(ArgumentError, %r{not a document in fileSearchStores/handbook-123})
      expect { store.remove('https://example.com/fileSearchStores/handbook-123/documents/ruby-abc') }
        .to raise_error(ArgumentError)
      expect { store.remove('fileSearchStores/handbook-123/documents/ruby-abc/x') }.to raise_error(ArgumentError)
      expect { store.remove('fileSearchStores/handbook-123/documents/..') }.to raise_error(ArgumentError)
      expect { store.remove('..') }.to raise_error(ArgumentError)
      expect(a_request(:delete, /.*/)).not_to have_been_made
    end

    it 'rejects attributes the metadata cannot carry' do
      protocol = RubyLLM::Protocols::Gemini::FileSearchStores.new(provider)

      expect { protocol.send(:render_custom_metadata, { draft: true }) }
        .to raise_error(ArgumentError, /draft must be a string, a number, or a list of strings/)
      expect { protocol.send(:render_custom_metadata, { years: [2025, 2026] }) }
        .to raise_error(ArgumentError, /years must be a list of strings/)
    end

    it 'pages through documents' do
      stub_request(:get, "#{base}/fileSearchStores/handbook-123/documents?pageSize=20")
        .to_return_json(body: { documents: [document_body.merge(state: 'STATE_PENDING')], nextPageToken: 'next' })
      stub_request(:get, "#{base}/fileSearchStores/handbook-123/documents?pageSize=20&pageToken=next")
        .to_return_json(body: { documents: [document_body] })

      expect(store.documents.map(&:status)).to eq(%i[processing ready])
    end

    it 'force-deletes stores and documents' do
      document = stub_request(:delete, "#{base}/fileSearchStores/handbook-123/documents/ruby-abc?force=true")
                 .to_return_json(body: {})
      store_request = stub_request(:delete, "#{base}/fileSearchStores/handbook-123?force=true").to_return_json(body: {})

      store.remove('fileSearchStores/handbook-123/documents/ruby-abc').delete

      expect([document, store_request]).to all(have_been_requested)
    end

    it 'raises when the provider does not confirm a delete' do
      document_name = 'fileSearchStores/handbook-123/documents/ruby-abc'
      stub_request(:delete, "#{base}/#{document_name}?force=true").to_return(status: 302)
      stub_request(:delete, "#{base}/fileSearchStores/handbook-123?force=true").to_return(status: 302)

      expect { store.remove(document_name) }
        .to raise_error(RubyLLM::Error, "#{document_name} was not deleted (HTTP 302)")
      expect { store.delete }
        .to raise_error(RubyLLM::Error, 'fileSearchStores/handbook-123 was not deleted (HTTP 302)')
    end
  end

  describe 'on Mistral' do
    let(:context) { RubyLLM.context { |config| config.mistral_api_key = 'test' } }
    let(:base) { 'https://api.mistral.ai/v1' }
    let(:store) do
      described_class.new(id: 'lib-1', provider_instance: RubyLLM::Providers::Mistral.new(context.config))
    end
    let(:document_body) do
      { id: 'doc-1', library_id: 'lib-1', name: 'ruby.txt', size: 120, created_at: '2026-12-18T10:00:00Z',
        process_status: 'todo', processing_status: 'Running', mime_type: 'text/plain', extension: 'txt' }
    end

    it 'creates a library' do
      request = stub_request(:post, "#{base}/libraries").with(body: { name: 'Handbook' })
                                                        .to_return_json(body: { id: 'lib-1', name: 'Handbook',
                                                                                nb_documents: 0, total_size: 0 })

      expect(described_class.create('Handbook', provider: :mistral, context:).id).to eq('lib-1')
      expect(request).to have_been_requested
    end

    it 'uploads a document and sets its attributes' do
      upload = stub_request(:post, "#{base}/libraries/lib-1/documents")
               .with { |req| req.body.include?('name="file"; filename="ruby.txt"') }
               .to_return_json(body: document_body)
      patch = stub_request(:patch, "#{base}/libraries/lib-1/documents/doc-1")
              .with(body: { attributes: { team: 'support' } })
              .to_return_json(body: document_body.merge(attributes: { team: 'support' }))

      document = store.add(fixture_path, attributes: { team: 'support' })

      expect([upload, patch]).to all(have_been_requested)
      expect(document).to have_attributes(id: 'doc-1', filename: 'ruby.txt', status: :processing,
                                          attributes: { 'team' => 'support' })
    end

    it 'removes the new document when setting its attributes fails' do
      stub_request(:post, "#{base}/libraries/lib-1/documents").to_return_json(body: document_body)
      stub_request(:patch, "#{base}/libraries/lib-1/documents/doc-1")
        .to_return_json(status: 422, body: { message: 'Invalid attributes' })
      cleanup = stub_request(:delete, "#{base}/libraries/lib-1/documents/doc-1").to_return(status: 204)

      expect { store.add(fixture_path, attributes: { team: 'support' }) }.to raise_error(RubyLLM::Error)
      expect(cleanup).to have_been_requested
    end

    it 'sends an IO without reading it into a String' do
      io = StringIO.new('Ruby is a programmer-friendly language.')
      upload = stub_request(:post, "#{base}/libraries/lib-1/documents")
               .with { |req| req.body.include?('programmer-friendly') }
               .to_return_json(body: document_body)

      allow(Faraday::Multipart::FilePart).to receive(:new).and_call_original

      store.add(RubyLLM::Attachment.new(io, filename: 'ruby.txt'))

      expect(upload).to have_been_requested
      expect(Faraday::Multipart::FilePart).to have_received(:new).with(io, 'text/plain', 'ruby.txt')
    end

    it 'sends a path without reading it into a String' do
      stub_request(:post, "#{base}/libraries/lib-1/documents").to_return_json(body: document_body)
      allow(Faraday::Multipart::FilePart).to receive(:new).and_call_original

      store.add(fixture_path)

      expect(Faraday::Multipart::FilePart).to have_received(:new).with(fixture_path, 'text/plain', 'ruby.txt')
    end

    it 'sends an IO that cannot rewind as it is' do
      io = Class.new(SimpleDelegator) do
        def respond_to_missing?(name, include_private)
          name != :rewind && super
        end
      end.new(StringIO.new('Ruby is a programmer-friendly language.'))
      upload = stub_request(:post, "#{base}/libraries/lib-1/documents")
               .with { |req| req.body.include?('programmer-friendly') }
               .to_return_json(body: document_body)

      store.add(RubyLLM::Attachment.new(io, filename: 'ruby.txt'))

      expect(upload).to have_been_requested
    end

    it 'downloads a URL attachment with the store configuration' do
      download = stub_request(:get, 'https://example.com/ruby.txt')
                 .to_return(body: 'Ruby is a programmer-friendly language.',
                            headers: { 'Content-Type' => 'text/plain' })
      upload = stub_request(:post, "#{base}/libraries/lib-1/documents")
               .with { |req| req.body.include?('programmer-friendly') }
               .to_return_json(body: document_body)
      attachment = RubyLLM::Attachment.new('https://example.com/ruby.txt')
      copy = RubyLLM::Attachment.new('https://example.com/ruby.txt')
      allow(attachment).to receive(:dup).and_return(copy)

      store.add(attachment)

      expect([download, upload]).to all(have_been_requested)
      expect(attachment.instance_variable_get(:@config)).to be_nil
      expect(copy.config).to be(context.config)
    end

    it 'deletes a library' do
      library = stub_request(:delete, "#{base}/libraries/lib-1").to_return_json(body: {})

      store.delete

      expect(library).to have_been_requested
    end

    it 'raises when the provider does not confirm a delete' do
      stub_request(:delete, "#{base}/libraries/lib-1/documents/doc-1").to_return(status: 302)
      stub_request(:delete, "#{base}/libraries/lib-1").to_return(status: 302)

      expect { store.remove('doc-1') }
        .to raise_error(RubyLLM::Error, 'libraries/lib-1/documents/doc-1 was not deleted (HTTP 302)')
      expect { store.delete }.to raise_error(RubyLLM::Error, 'libraries/lib-1 was not deleted (HTTP 302)')
    end

    it 'uploads a document without attributes in one request' do
      stub_request(:post, "#{base}/libraries/lib-1/documents").to_return_json(body: document_body)

      expect(store.add(fixture_path).id).to eq('doc-1')
      expect(a_request(:patch, /documents/)).not_to have_been_made
    end

    it 'pages through documents by number' do
      stub_request(:get, "#{base}/libraries/lib-1/documents?page=0&page_size=100")
        .to_return_json(body: { data: [document_body], pagination: { has_more: true } })
      stub_request(:get, "#{base}/libraries/lib-1/documents?page=1&page_size=100")
        .to_return_json(body: { data: [document_body.merge(process_status: 'done')], pagination: { has_more: false } })

      expect(store.documents.map(&:status)).to eq(%i[processing ready])
    end

    it 'lists libraries by page token' do
      stub_request(:get, "#{base}/libraries?page_size=100")
        .to_return_json(body: { data: [{ id: 'lib-1', name: 'A' }], next_page_token: 'next' })
      stub_request(:get, "#{base}/libraries?page_size=100&page_token=next")
        .to_return_json(body: { data: [{ id: 'lib-2', name: 'B' }] })

      expect(described_class.all(provider: :mistral, context:).map(&:name)).to eq(%w[A B])
    end
  end

  describe 'on xAI' do
    let(:management) { 'https://management-api.x.ai/v1' }
    let(:context) do
      RubyLLM.context do |config|
        config.xai_api_key = 'api-key'
        config.xai_management_api_key = 'management-key'
      end
    end
    let(:store) do
      described_class.new(id: 'collection_1', provider_instance: RubyLLM::Providers::XAI.new(context.config))
    end
    let(:document_body) do
      { file_metadata: { file_id: 'file_1', name: 'ruby.txt', size_bytes: '120', content_type: 'text/plain',
                         created_at: '2026-12-18T10:00:00Z' },
        fields: { team: 'support' }, status: 'DOCUMENT_STATUS_PROCESSING' }
    end

    it 'creates a collection with the management key' do
      request = stub_request(:post, "#{management}/collections")
                .with(body: { collection_name: 'Handbook' }, headers: { 'Authorization' => 'Bearer management-key' })
                .to_return_json(body: { collection_id: 'collection_1', collection_name: 'Handbook',
                                        documents_count: 0 })

      expect(described_class.create('Handbook', provider: :xai, context:))
        .to have_attributes(id: 'collection_1', name: 'Handbook', document_count: 0)
      expect(request).to have_been_requested
    end

    it 'requires a management key' do
      context = RubyLLM.context { |config| config.xai_api_key = 'api-key' }

      expect { described_class.all(provider: :xai, context:) }
        .to raise_error(RubyLLM::ConfigurationError, /xai_management_api_key/)
    end

    it 'uploads a file and adds it to the collection with fields' do
      stub_request(:post, 'https://api.x.ai/v1/files')
        .with(headers: { 'Authorization' => 'Bearer api-key' })
        .to_return_json(body: { id: 'file_1', filename: 'ruby.txt', bytes: 120 })
      add = stub_request(:post, "#{management}/collections/collection_1/documents/file_1")
            .with(body: { fields: { team: 'support' } }).to_return_json(body: {})
      stub_request(:get, "#{management}/collections/collection_1/documents/file_1").to_return_json(body: document_body)

      document = store.add(fixture_path, attributes: { team: 'support' })

      expect(add).to have_been_requested
      expect(document).to have_attributes(id: 'file_1', filename: 'ruby.txt', byte_size: 120, status: :processing,
                                          attributes: { 'team' => 'support' })
    end

    it 'adds a file without fields and deletes it when adding fails' do
      stub_request(:post, 'https://api.x.ai/v1/files').to_return_json(body: { id: 'file_1', filename: 'ruby.txt' })
      stub_request(:post, "#{management}/collections/collection_1/documents/file_1")
        .with(body: {}).to_return_json(status: 404, body: { error: 'collection not found' })
      cleanup = stub_request(:delete, 'https://api.x.ai/v1/files/file_1').to_return_json(body: { deleted: true })

      expect { store.add(fixture_path) }.to raise_error(RubyLLM::Error)
      expect(cleanup).to have_been_requested
    end

    it 'keeps the file once the collection accepted it' do
      stub_request(:post, 'https://api.x.ai/v1/files').to_return_json(body: { id: 'file_1', filename: 'ruby.txt' })
      stub_request(:post, "#{management}/collections/collection_1/documents/file_1").to_return_json(body: {})
      stub_request(:get, "#{management}/collections/collection_1/documents/file_1")
        .to_return_json(status: 503, body: { error: 'unavailable' })

      expect { store.add(fixture_path) }.to raise_error(RubyLLM::Error)
      expect(a_request(:delete, /files/)).not_to have_been_made
    end

    it 'asks for the management key before uploading' do
      context = RubyLLM.context { |config| config.xai_api_key = 'api-key' }
      store = described_class.new(id: 'collection_1', provider_instance: RubyLLM::Providers::XAI.new(context.config))

      expect { store.add(fixture_path) }.to raise_error(RubyLLM::ConfigurationError)
      expect(a_request(:post, /files/)).not_to have_been_made
    end

    it 'signs with the management key the configuration holds now' do
      config = context.config
      provider = RubyLLM::Providers::XAI.new(config)
      first = stub_request(:get, "#{management}/collections/collection_1")
              .with(headers: { 'Authorization' => 'Bearer management-key' })
              .to_return_json(body: { collection_id: 'collection_1' })
      provider.find_vector_store('collection_1')
      config.xai_management_api_key = 'rotated-key'
      second = stub_request(:get, "#{management}/collections/collection_1")
               .with(headers: { 'Authorization' => 'Bearer rotated-key' })
               .to_return_json(body: { collection_id: 'collection_1' })

      provider.find_vector_store('collection_1')

      expect([first, second]).to all(have_been_requested.once)
    end

    it 'deletes nothing when the upload fails' do
      stub_request(:post, 'https://api.x.ai/v1/files').to_return_json(status: 500, body: { error: 'down' })

      expect { store.add(fixture_path) }.to raise_error(RubyLLM::ServerError)
      expect(a_request(:delete, /files/)).not_to have_been_made
    end

    it 'deletes the collection with its files' do
      stub_request(:get, "#{management}/collections/collection_1/documents?limit=100")
        .to_return_json(body: { documents: [document_body] })
      file = stub_request(:delete, 'https://api.x.ai/v1/files/file_1').to_return_json(body: { deleted: true })
      collection = stub_request(:delete, "#{management}/collections/collection_1").to_return_json(body: {})

      store.delete

      expect([file, collection]).to all(have_been_requested)
    end

    it 'pages through documents by token' do
      stub_request(:get, "#{management}/collections/collection_1/documents?limit=100")
        .to_return_json(body: { documents: [document_body], pagination_token: 'next' })
      stub_request(:get, "#{management}/collections/collection_1/documents?limit=100&pagination_token=next")
        .to_return_json(body: { documents: [document_body.merge(status: 'DOCUMENT_STATUS_FAILED',
                                                                error_message: 'Could not parse')] })

      expect(store.documents.map { |document| [document.status, document.error] })
        .to eq([[:processing, nil], [:failed, 'Could not parse']])
    end

    it 'removes a document and the file behind it' do
      detach = stub_request(:delete, "#{management}/collections/collection_1/documents/file_1").to_return_json(body: {})
      file = stub_request(:delete, 'https://api.x.ai/v1/files/file_1').to_return_json(body: { deleted: true })

      store.remove('file_1')

      expect([detach, file]).to all(have_been_requested)
    end
  end
end
