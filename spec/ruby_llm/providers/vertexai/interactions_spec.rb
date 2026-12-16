# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::VertexAI::Interactions do
  include_context 'with configured RubyLLM'

  let(:chat) do
    RubyLLM.context do |config|
      config.vertexai_project_id = 'test-project'
      config.vertexai_location = 'us'
    end.chat(model: model_for(:vertexai, :interactions), provider: :vertexai, protocol: :interactions)
  end
  let(:interactions_url) do
    'https://aiplatform.us.rep.googleapis.com/v1beta1/projects/test-project/locations/us/interactions'
  end
  let(:body) do
    { 'object' => 'interaction', 'id' => 'interaction1', 'status' => 'completed', 'model' => chat.model.id,
      'steps' => [{ 'type' => 'model_output', 'content' => [{ 'type' => 'text', 'text' => 'Hello.' }] }],
      'usage' => { 'total_input_tokens' => 3, 'total_output_tokens' => 2 } }
  end

  before { allow(chat.provider).to receive(:headers).and_return('Authorization' => 'Bearer token') }

  it 'is the Interactions protocol Vertex AI registers' do
    expect(RubyLLM::Providers::VertexAI.protocols[:interactions]).to eq(described_class)
  end

  it 'uses the project and location for transcription, video creation and polling' do
    protocol = described_class.new(chat.provider, chat.model)
    path = 'projects/test-project/locations/us/interactions'
    job = instance_double(RubyLLM::VideoJob, id: 'interaction1')

    expect(protocol.send(:transcription_url, chat.model)).to eq(path)
    expect(protocol.send(:video_url)).to eq(path)
    expect(protocol.send(:video_job_url, job)).to eq("#{path}/interaction1")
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

  it 'answers a conversation through Vertex AI Interactions', :live do
    conversation = RubyLLM.chat(model: model_for(:vertexai, :interactions), provider: :vertexai,
                                protocol: :interactions)

    expect(conversation.ask('What is the capital of France? Answer in one word.').content).to match(/paris/i)
    expect(conversation.ask('And of Italy? Answer in one word.').content).to match(/rome/i)
  end
end
