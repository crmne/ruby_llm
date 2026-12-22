# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::VertexAI::Anthropic::Batches do
  let(:config) do
    instance_double(
      RubyLLM::Configuration,
      logger: nil,
      vertexai_batch_gcs_uri: 'gs://ruby-llm-batches/test',
      vertexai_location: 'us-central1',
      faraday_adapter: :net_http
    )
  end
  let(:provider) { instance_double(RubyLLM::Providers::VertexAI, slug: 'vertexai') }
  let(:connection) { instance_double(RubyLLM::Transport::Connection) }
  let(:protocol) do
    RubyLLM::Providers::VertexAI.protocols.fetch(:anthropic).allocate.tap do |instance|
      instance.instance_variable_set(:@config, config)
      instance.instance_variable_set(:@provider, provider)
      instance.instance_variable_set(:@connection, connection)
    end
  end

  before do
    allow(provider).to receive_messages(
      location_path: 'projects/test/locations/us-central1',
      headers: { 'Authorization' => 'Bearer token' }
    )
    allow(provider).to receive(:model_path)
      .with('claude-haiku-4-5', publisher: 'anthropic')
      .and_return('projects/test/locations/us-central1/publishers/anthropic/models/claude-haiku-4-5')
  end

  describe '#vertex_batch_request' do
    it 'wraps Anthropic payloads in request rows' do
      request = {
        custom_id: '1',
        payload: {
          messages: [{ role: 'user', content: 'Hi' }],
          anthropic_version: 'vertex-2023-10-16',
          stream: false
        }
      }

      expect(protocol.send(:vertex_batch_request, request)).to eq(
        custom_id: '1',
        request: {
          messages: [{ role: 'user', content: 'Hi' }],
          anthropic_version: 'vertex-2023-10-16'
        }
      )
    end

    it 'leaves the thinking block binding out, which a row cannot send the beta for' do
      binding = { prefix_mismatch_behavior: 'drop_block' }
      request = {
        custom_id: '1',
        payload: { messages: [{ role: 'user', content: 'Hi' }], thinking: { type: 'adaptive', block_binding: binding } }
      }

      expect(protocol.send(:vertex_batch_request, request)[:request])
        .to eq(messages: [{ role: 'user', content: 'Hi' }], thinking: { type: 'adaptive' })
    end

    it 'leaves the binding out of a payload with String keys' do
      binding = { 'prefix_mismatch_behavior' => 'drop_block' }
      payload = { 'messages' => [{ 'role' => 'user', 'content' => 'Hi' }],
                  'thinking' => { 'type' => 'adaptive', 'block_binding' => binding } }

      expect(protocol.send(:vertex_batch_request, { custom_id: '1', payload: })[:request]['thinking'])
        .to eq('type' => 'adaptive')
    end
  end

  describe '#create_batch' do
    it 'uses the Anthropic publisher model path' do
      allow(provider).to receive(:upload_file)
      allow(connection).to receive(:post).and_return(
        instance_double(Faraday::Response, body: {
                          'name' => 'projects/test/locations/us-central1/batchPredictionJobs/123',
                          'state' => 'JOB_STATE_PENDING'
                        })
      )

      protocol.create_batch([
                              {
                                custom_id: '0',
                                model: 'claude-haiku-4-5',
                                payload: { messages: [{ role: 'user', content: 'Hi' }] }
                              }
                            ])

      expect(connection).to have_received(:post).with(
        'projects/test/locations/us-central1/batchPredictionJobs',
        include(model: 'projects/test/locations/us-central1/publishers/anthropic/models/claude-haiku-4-5'),
        idempotent: false
      )
    end

    it 'requires a regional endpoint' do
      allow(config).to receive(:vertexai_location).and_return('global')

      expect do
        protocol.create_batch([{ custom_id: '0', model: 'claude-haiku-4-5', payload: { messages: [] } }])
      end.to raise_error(RubyLLM::ConfigurationError, /regional/)
    end
  end

  describe '#parse_vertex_batch_result' do
    it 'parses successful Anthropic responses by custom id' do
      line = {
        'custom_id' => '1',
        'response' => {
          'content' => [{ 'type' => 'text', 'text' => 'Hello' }],
          'usage' => { 'input_tokens' => 2, 'output_tokens' => 1 },
          'model' => 'claude-haiku-4-5'
        }
      }

      index, message = protocol.send(:parse_vertex_batch_result, line, 0)

      expect(index).to eq(1)
      expect(message.content).to eq('Hello')
      expect(message.model).to eq('claude-haiku-4-5')
    end

    it 'reports the error of a failed row whose response is empty' do
      allow(RubyLLM.logger).to receive(:warn)
      line = { 'custom_id' => '1', 'status' => 'Bad Request', 'response' => {} }

      expect(protocol.send(:parse_vertex_batch_result, line, 0)).to eq([1, nil, :failed])
      expect(RubyLLM.logger).to have_received(:warn).with('Batch request 1 failed: Bad Request')
    end

    it 'reports the row error of a failed row whose status has no message' do
      allow(RubyLLM.logger).to receive(:warn)
      line = { 'custom_id' => '2', 'status' => {}, 'error' => { 'message' => 'quota exceeded' }, 'response' => {} }

      expect(protocol.send(:parse_vertex_batch_result, line, 0)).to eq([2, nil, :failed])
      expect(RubyLLM.logger).to have_received(:warn).with('Batch request 2 failed: quota exceeded')
    end
  end
end
