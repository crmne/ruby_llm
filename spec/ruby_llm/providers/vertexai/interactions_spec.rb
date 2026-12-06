# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::VertexAI::Interactions do
  include_context 'with configured RubyLLM'

  let(:context) do
    RubyLLM.context do |config|
      config.vertexai_project_id = 'test-project'
      config.vertexai_location = 'us'
      config.vertexai_protocol = :interactions
    end
  end
  let(:provider) { RubyLLM::Providers::VertexAI.new(context.config) }
  let(:chat) do
    context.chat(model: model_for(:vertexai, :interactions), provider: :vertexai, protocol: :interactions)
  end
  let(:interactions_url) do
    'https://aiplatform.us.rep.googleapis.com/v1beta1/projects/test-project/locations/us/interactions'
  end
  let(:body) do
    { 'object' => 'interaction', 'id' => 'interaction1', 'status' => 'completed', 'model' => chat.model.id,
      'steps' => [{ 'type' => 'model_output', 'content' => [{ 'type' => 'text', 'text' => 'Hello.' }] }],
      'usage' => { 'total_input_tokens' => 3, 'total_output_tokens' => 2 } }
  end

  before do |example|
    next if example.metadata[:live]

    allow(provider).to receive(:headers).and_return('Authorization' => 'Bearer token')
    allow(RubyLLM::Providers::VertexAI).to receive(:new).with(context.config).and_return(provider)
  end

  it 'is the Interactions protocol Vertex AI registers' do
    expect(RubyLLM::Providers::VertexAI.protocols[:interactions]).to eq(described_class)
  end

  it 'creates the interaction in the configured project and location with a signed request' do
    stub_request(:post, interactions_url).to_return(body: body.to_json,
                                                    headers: { 'Content-Type' => 'application/json' })

    message = chat.ask('Hello')

    expect(message.content).to eq('Hello.')
    expect(
      a_request(:post, interactions_url).with(headers: { 'Authorization' => 'Bearer token' }) do |request|
        JSON.parse(request.body)['model'] == chat.model.id
      end
    ).to have_been_made
  end

  it 'streams the interaction from the same endpoint' do
    events = [{ 'event_type' => 'step.start', 'index' => 0, 'step' => { 'type' => 'model_output' } },
              { 'event_type' => 'step.delta', 'index' => 0, 'delta' => { 'type' => 'text', 'text' => 'Hello.' } },
              { 'event_type' => 'interaction.completed', 'interaction' => body.except('steps') }]
    stub_request(:post, interactions_url).to_return(
      body: events.map { |event| "data: #{event.to_json}\n\n" }.join, headers: { 'Content-Type' => 'text/event-stream' }
    )

    message = chat.ask('Hello') { |_chunk| nil }

    expect(message.content).to eq('Hello.')
  end

  it 'submits video generation to the configured project and location' do
    video_body = { 'object' => 'interaction', 'id' => 'video-123', 'status' => 'in_progress' }
    stub_request(:post, interactions_url).to_return(body: video_body.to_json,
                                                    headers: { 'Content-Type' => 'application/json' })

    job = context.animate_later('A paper boat', model: 'gemini-omni-flash-preview', provider: :vertexai)

    expect(job.id).to eq('video-123')
    expect(a_request(:post, interactions_url)).to have_been_made
  end

  it 'polls video jobs in the configured project and location' do
    video_body = { 'object' => 'interaction', 'id' => 'video-123', 'status' => 'in_progress' }
    stub_request(:get, "#{interactions_url}/video-123").to_return(body: video_body.to_json,
                                                                  headers: { 'Content-Type' => 'application/json' })

    job = RubyLLM::VideoJob.find('video-123', model: 'gemini-omni-flash-preview', provider: :vertexai, context:)

    expect(job).to be_pending
    expect(a_request(:get, "#{interactions_url}/video-123")).to have_been_made
  end

  it 'transcribes through the configured project and location without real media' do
    stub_request(:post, interactions_url).to_return(body: body.to_json,
                                                    headers: { 'Content-Type' => 'application/json' })
    audio = RubyLLM::Attachment.new(StringIO.new('fake audio'), filename: 'fake.wav', mime_type: 'audio/wav')

    model = model_for(:vertexai, :dedicated_transcription)
    transcription = context.transcribe(audio, model:, provider: :vertexai)

    expect(transcription.text).to eq('Hello.')
    expect(a_request(:post, interactions_url)).to have_been_made
  end

  it 'answers a conversation through Vertex AI Interactions', :live do
    conversation = RubyLLM.chat(model: model_for(:vertexai, :interactions), provider: :vertexai,
                                protocol: :interactions)

    expect(conversation.ask('What is the capital of France? Answer in one word.').content).to match(/paris/i)
    expect(conversation.ask('And of Italy? Answer in one word.').content).to match(/rome/i)
  end
end
