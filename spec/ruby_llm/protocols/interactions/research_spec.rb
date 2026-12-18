# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Interactions::Research do
  include_context 'with configured RubyLLM'

  let(:agent) { 'deep-research-preview-04-2026' }
  let(:endpoint) { 'https://generativelanguage.googleapis.com/v1beta/interactions' }
  let(:job_id) { 'v1_ChdPU0F4YWFtNkFwS2kxZThQZ05lbXdROBIXT1NBeGFhbTZBcEtpMWU4UGdOZW13UTg' }
  let(:pending) { { id: job_id, agent:, object: 'interaction', status: 'in_progress' } }
  let(:completed) do
    pending.merge(status: 'completed', usage: { total_input_tokens: 120, total_output_tokens: 30,
                                                grounding_tool_count: [{ type: 'google_search', count: 2 }] },
                  steps: [{ type: 'model_output', content: [
                    { type: 'text', text: 'Ruby documentation lives at ruby-doc.org.', annotations: [
                      { type: 'url_citation', start_index: 0, end_index: 4, url: 'https://ruby-doc.org' }
                    ] }
                  ] }])
  end

  it 'runs Deep Research on the Gemini API as one background interaction' do
    submission = stub_request(:post, endpoint)
                 .with(headers: { 'x-goog-api-key' => RubyLLM.config.gemini_api_key }, body: {
                         agent:, input: [{ type: 'text', text: 'Find the Ruby documentation.' }],
                         background: true, stream: false, tools: [{ type: 'google_search' }],
                         agent_config: { type: 'deep-research', thinking_summaries: 'auto' }
                       })
                 .to_return_json(body: pending)
    poll = stub_request(:get, "#{endpoint}/#{job_id}").to_return_json(body: completed)

    job = RubyLLM.research_later('Find the Ruby documentation.', provider: :gemini, agent:,
                                                                 provider_tools: [:web_search],
                                                                 provider_options: {
                                                                   agent_config: { type: 'deep-research',
                                                                                   thinking_summaries: 'auto' }
                                                                 })
    job.wait(interval: 0.01)

    expect(job).to have_attributes(provider: :gemini, agent:, status: :completed)
    expect(job.message).to have_attributes(content: 'Ruby documentation lives at ruby-doc.org.', model: nil)
    expect(job.message.citations.first).to have_attributes(url: 'https://ruby-doc.org', text: 'Ruby')
    expect(job.tokens).to have_attributes(input: 120, output: 30, server_tool_use: { 'web_search_requests' => 2 })
    expect(submission).to have_been_requested.once
    expect(poll).to have_been_requested.once
  end

  it 'finds and cancels a Gemini research job by its ID' do
    stub_request(:get, "#{endpoint}/#{job_id}").to_return_json(body: pending)
    cancellation = stub_request(:post, "#{endpoint}/#{job_id}/cancel")
                   .to_return_json(body: pending.merge(status: 'cancelled'))

    job = RubyLLM::ResearchJob.find(job_id, provider: :gemini)
    job.cancel

    expect(job).to be_cancelled
    expect(cancellation).to have_been_requested.once
  end

  it 'refuses options that would continue a conversation or change the lifecycle' do
    %i[previous_interaction_id store background model].each do |key|
      expect do
        RubyLLM.research_later('Question', provider: :gemini, agent:, provider_options: { key => 'value' })
      end.to raise_error(ArgumentError, /only support agent_config, service_tier/)
    end
    expect(a_request(:post, endpoint)).not_to have_been_made
  end

  it 'checks the prompt and job ID before sending anything' do
    expect { RubyLLM.research_later('', provider: :gemini, agent:) }
      .to raise_error(ArgumentError, /nonempty prompt/)
    expect { RubyLLM::ResearchJob.find('', provider: :gemini) }
      .to raise_error(ArgumentError, /must not be empty/)
    expect(a_request(:any, /interactions/)).not_to have_been_made
  end

  it 'reports a submission or lookup that returned no job, and keeps the ID of a research job it cannot read' do
    stub_request(:post, endpoint).to_return_json(body: [])
    stub_request(:get, "#{endpoint}/#{job_id}").to_return_json(body: [])

    expect { RubyLLM.research_later('Question', provider: :gemini, agent:) }
      .to raise_error(RubyLLM::Error, /no recognized job state/)
    expect { RubyLLM::ResearchJob.find(job_id, provider: :gemini) }
      .to raise_error(RubyLLM::Error, /is not a research job/) do |error|
        expect(error).not_to be_a(RubyLLM::ResearchJob::Error)
      end

    stub_request(:get, "#{endpoint}/#{job_id}").to_return_json(body: pending.merge(status: 'requires_action'))
    expect { RubyLLM::ResearchJob.find(job_id, provider: :gemini) }
      .to raise_error(RubyLLM::ResearchJob::Error) do |error|
        expect(error.job).to have_attributes(id: job_id, agent:, status: :pending)
      end
  end

  it 'keeps the ID of a submitted job whose usage it cannot read' do
    stub_request(:post, endpoint).to_return_json(body: pending.merge(usage: []))

    expect { RubyLLM.research_later('Question', provider: :gemini, agent:) }
      .to raise_error(RubyLLM::ResearchJob::Error) do |error|
        expect(error.job).to have_attributes(id: job_id, agent:, status: :pending)
        expect(error.cause).to be_a(TypeError)
      end
  end

  it 'refuses to find an interaction that no agent ran' do
    video = { id: job_id, model: 'gemini-omni-1.2-flash', object: 'interaction', status: 'in_progress' }
    stub_request(:get, "#{endpoint}/#{job_id}").to_return_json(body: video)

    expect { RubyLLM::ResearchJob.find(job_id, provider: :gemini) }
      .to raise_error(RubyLLM::Error, /is not a research job/) do |error|
        expect(error).not_to be_a(RubyLLM::ResearchJob::Error)
      end
  end

  it 'reads the failure messages of a failed job' do
    stub_request(:get, "#{endpoint}/#{job_id}")
      .to_return_json(body: pending.merge(status: 'failed', errors: [{ message: 'Search failed' }],
                                          error: 'Quota exceeded'))

    expect(RubyLLM::ResearchJob.find(job_id, provider: :gemini).error).to eq('Search failed; Quota exceeded')
  end

  context 'with the Gemini API', :live do
    before { skip_without_cassette_or_key('GEMINI_API_KEY') }

    it 'cancels an actual hosted research task' do
      job = RubyLLM.research_later('Find the official Ruby documentation homepage.', provider: :gemini, agent:)
      job.cancel
      job.refresh

      expect(job).to be_cancelled
      expect(job.id).not_to be_empty
    ensure
      job&.cancel if job&.pending?
    end
  end
end
