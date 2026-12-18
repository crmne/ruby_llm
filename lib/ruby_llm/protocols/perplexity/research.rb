# frozen_string_literal: true

module RubyLLM
  module Protocols
    module Perplexity
      # Single-turn hosted research through the Agent API's background mode.
      # The agent is an effort level, which bundles a model, search settings,
      # tools, and instructions. The run is stored so it can be polled, and no
      # later request continues it.
      class Research < Agent
        include Protocol::ResearchJobs

        STATUSES = {
          'queued' => :pending, 'in_progress' => :pending, 'cancelling' => :pending,
          'completed' => :completed, 'incomplete' => :incomplete,
          'failed' => :failed, 'cancelled' => :cancelled
        }.freeze
        OPTIONS = %i[instructions max_output_tokens max_steps language_preference reasoning].freeze
        private_constant :STATUSES, :OPTIONS

        private

        def research_jobs_url
          @provider.agent_url
        end

        def research_statuses = STATUSES

        def research_options = OPTIONS

        def research_job_id(data)
          data['id'] || data['response_id']
        end

        def research_agent(data)
          data['effort']
        end

        def research_job?(data)
          !data.is_a?(Hash) || data['background'] == true
        end

        def render_research_payload(prompt, agent:, attachments:, provider_options:)
          input = attachments.empty? ? prompt : [{ role: 'user', content: render_content(prompt, attachments) }]
          { effort: agent, input:, background: true, stream: false }.merge(render_research_options(provider_options))
        end

        def parse_research_usage(usage)
          parse_usage(usage).merge(server_tool_use: parse_server_tool_use('usage' => usage))
        end

        def parse_research_message(data, response, _tokens)
          parse_completion_body(data, raw: response)
        end
      end
    end
  end
end
