# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::VertexAI::MusicPrediction do
  let(:provider) do
    config = RubyLLM::Configuration.new
    config.vertexai_project_id = 'music-project'
    config.vertexai_location = 'global'
    RubyLLM::Providers::VertexAI.new(config).tap do |instance|
      allow(instance).to receive(:connection).and_return(instance_double(RubyLLM::Transport::Connection))
    end
  end
  let(:protocol) { described_class.new(provider) }
  let(:model_path) { 'projects/music-project/locations/global/publishers/google/models/lyria-002' }

  before { allow(RubyLLM::Accounting::Usage).to receive(:ledger).and_return(nil) }

  def respond_with(body)
    allow(provider.connection).to receive(:post).and_return(instance_double(Faraday::Response, body:))
  end

  it 'predicts with the prompt and instance options, and reads the WAV clip' do
    respond_with('predictions' => [{ 'bytesBase64Encoded' => Base64.strict_encode64('RIFF audio') }])

    composition = protocol.compose('A short ukulele jingle', model: 'lyria-002',
                                                             provider_options: { negative_prompt: 'drums',
                                                                                 parameters: { sample_count: 1 } })

    expect(provider.connection).to have_received(:post).with(
      "#{model_path}:predict",
      { instances: [{ prompt: 'A short ukulele jingle', negative_prompt: 'drums' }], parameters: { sample_count: 1 } },
      usage: anything
    )
    expect(composition).to have_attributes(data: 'RIFF audio', model: 'lyria-002', format: 'wav',
                                           mime_type: 'audio/wav')
  end

  it 'raises when the prediction holds no audio' do
    respond_with('predictions' => [])

    expect { protocol.compose('A short ukulele jingle', model: 'lyria-002') }
      .to raise_error(RubyLLM::Error, /Vertex AI returned no audio/)
  end

  it 'refuses formats other than WAV, which Lyria 2 cannot change' do
    expect { protocol.render_composition_payload('A jingle', format: 'mp3') }
      .to raise_error(ArgumentError, /returns WAV audio/)
    expect(protocol.render_composition_payload('A jingle', format: 'wav'))
      .to eq(instances: [{ prompt: 'A jingle' }], parameters: {})
  end

  it 'refuses a duration and reference media, which predict cannot carry' do
    expect(protocol.rejected_options(:compose)).to eq(%i[duration with])
    expect(protocol.rejected_options(:paint)).to eq([])
  end

  it 'is the protocol Vertex AI picks for Lyria 2, and Interactions for Lyria 3' do
    lyria2 = RubyLLM::Model.default('lyria-002', 'vertexai')
    lyria3 = RubyLLM::Model.default('lyria-3-clip-preview', 'vertexai')

    expect(provider.protocol_for(lyria2, operation: :compose)).to eq(described_class)
    expect(provider.protocol_for(lyria3, operation: :compose)).to eq(RubyLLM::Providers::VertexAI::Interactions)
    expect(provider.protocol_for(RubyLLM::Model.default('gemini-2.5-flash', 'vertexai'), operation: :compose))
      .to be <= RubyLLM::Providers::VertexAI::Gemini
  end
end
