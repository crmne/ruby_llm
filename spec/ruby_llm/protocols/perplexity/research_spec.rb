# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Perplexity::Research do
  include_context 'with configured RubyLLM'

  let(:agent) { 'low' }
  let(:endpoint) { 'https://api.perplexity.ai/v1/agent' }
  let(:job_id) { 'resp_research' }
  let(:queued) do
    { id: job_id, object: 'response', created_at: 1_797_600_000, status: 'queued', effort: 'low@2026-10-16.0',
      background: true, output: [] }
  end
  let(:completed) do
    queued.merge(
      status: 'completed', model: 'openai/gpt-6.2-sol',
      output: [{ type: 'message', id: 'msg_1', status: 'completed', role: 'assistant', content: [
        { type: 'output_text', text: 'Ruby documentation lives at ruby-doc.org.', annotations: [
          { type: 'url_citation', start_index: 0, end_index: 4, title: 'Ruby-Doc.org', url: 'https://ruby-doc.org' }
        ] }
      ] }],
      usage: { input_tokens: 900, output_tokens: 120, total_tokens: 1020,
               tool_calls_details: { search_web: { invocation: 2 } },
               cost: { currency: 'USD', input_cost: 0.0009, output_cost: 0.0012, total_cost: 0.0131 } }
    )
  end

  it 'runs an effort level as one background Agent API response' do
    submission = stub_request(:post, endpoint)
                 .with(headers: { 'Authorization' => "Bearer #{RubyLLM.config.perplexity_api_key}" }, body: {
                         effort: agent, input: 'Find the Ruby documentation.', background: true, stream: false,
                         max_steps: 10
                       })
                 .to_return_json(body: queued)
    poll = stub_request(:get, "#{endpoint}/#{job_id}").to_return_json(body: completed)

    job = RubyLLM.research_later('Find the Ruby documentation.', provider: :perplexity, agent:,
                                                                 provider_options: { max_steps: 10 })
    expect(job).to be_pending
    job.wait(interval: 0.01)

    expect(job).to have_attributes(provider: :perplexity, agent: 'low@2026-10-16.0', status: :completed)
    expect(job.message.content).to eq('Ruby documentation lives at ruby-doc.org.')
    expect(job.message.finish_reason).to eq(:stop)
    expect(job.message.citations.first).to have_attributes(url: 'https://ruby-doc.org', title: 'Ruby-Doc.org')
    expect(job.tokens).to have_attributes(input: 900, output: 120, reported_cost: 0.0131,
                                          server_tool_use: { 'web_search_requests' => 2 })
    expect(job.cost.total).to eq(0.0131)
    expect(submission).to have_been_requested.once
    expect(poll).to have_been_requested.once
  end

  it 'keeps a cancellation pending until the run reports it cancelled' do
    stub_request(:get, "#{endpoint}/#{job_id}")
      .to_return_json(body: queued.merge(status: 'in_progress'))
      .then.to_return_json(body: queued.merge(status: 'cancelled', incomplete_details: { reason: 'cancelled' }))
    cancellation = stub_request(:post, "#{endpoint}/#{job_id}/cancel")
                   .to_return_json(body: { response_id: job_id, status: 'cancelling' })

    job = RubyLLM::ResearchJob.find(job_id, provider: :perplexity)
    job.cancel
    expect(job).to be_pending
    job.refresh

    expect(job).to be_cancelled
    expect(cancellation).to have_been_requested.once
  end

  it 'refuses to find a response that did not run in the background' do
    stub_request(:get, "#{endpoint}/#{job_id}")
      .to_return_json(body: completed.merge(background: false))
      .then.to_return_json(body: [])

    2.times do
      expect { RubyLLM::ResearchJob.find(job_id, provider: :perplexity) }
        .to raise_error(RubyLLM::Error, /is not a research job/) do |error|
          expect(error).not_to be_a(RubyLLM::ResearchJob::Error)
        end
    end
  end

  it 'reads an incomplete run and a failed run' do
    stub_request(:get, "#{endpoint}/#{job_id}").to_return_json(
      body: completed.merge(status: 'incomplete', incomplete_details: { reason: 'max_output_tokens' })
    )
    incomplete = RubyLLM::ResearchJob.find(job_id, provider: :perplexity)
    expect(incomplete).to have_attributes(agent: 'low@2026-10-16.0', status: :incomplete)
    expect(incomplete.message.finish_reason).to eq(:max_tokens)

    stub_request(:get, "#{endpoint}/#{job_id}").to_return_json(
      body: queued.merge(status: 'failed', error: { message: 'Run failed', type: 'server_error' })
    )
    job = RubyLLM::ResearchJob.find(job_id, provider: :perplexity)
    expect(job.error).to eq('Run failed')
    expect { job.message }.to raise_error(RubyLLM::ResearchJob::Error, /Run failed/)
  end

  it 'sends attachments in one user message and refuses options that would continue a conversation' do
    image = RubyLLM::Attachment.new(File.expand_path('../../../fixtures/ruby.png', __dir__))
    request = stub_request(:post, endpoint).with do |req|
      input = JSON.parse(req.body).fetch('input')
      expect(input.sole).to include('role' => 'user')
      expect(input.sole['content'].first).to eq('type' => 'input_text', 'text' => 'Describe the logo.')
    end.to_return_json(body: queued)

    RubyLLM.research_later('Describe the logo.', provider: :perplexity, agent:, with: image)

    expect(request).to have_been_requested.once
    %i[previous_response_id store model effort].each do |key|
      expect do
        RubyLLM.research_later('Question', provider: :perplexity, agent:, provider_options: { key => 'value' })
      end.to raise_error(ArgumentError, /only support instructions/)
    end
  end

  context 'with the Agent API', :live do
    before { skip_without_cassette_or_key('PERPLEXITY_API_KEY') }

    it 'completes a short hosted research task' do
      job = RubyLLM.research_later('In one sentence, what is the official website of the Ruby programming language?',
                                   provider: :perplexity, agent: 'fast')
      interval = VCR.current_cassette&.recording? ? 5 : 0.01
      sleep interval
      job.wait(timeout: 300, interval:)

      expect(job).to be_succeeded
      expect(job.agent).to start_with('fast@')
      expect(job.message.content).not_to be_empty
      expect(job.message.citations).not_to be_empty
      expect(job.tokens.input).to be_positive
      expect(job.cost.total).to be_positive
    ensure
      job&.cancel if job&.pending?
    end
  end
end
