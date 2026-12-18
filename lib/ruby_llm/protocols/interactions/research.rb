# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Interactions
      # Single-turn hosted Deep Research through Interactions. The agent runs
      # in the background as one stored interaction, and no later request
      # continues it.
      class Research < Interactions
        include Protocol::ResearchJobs

        STATUSES = {
          'queued' => :pending, 'in_progress' => :pending, 'completed' => :completed,
          'incomplete' => :incomplete, 'budget_exceeded' => :incomplete,
          'failed' => :failed, 'cancelled' => :cancelled
        }.freeze
        SERVER_TOOL_ALIASES = {
          mcp: { tool: { type: 'mcp_server' } },
          web_search: { tool: { type: 'google_search' } }
        }.freeze
        OPTIONS = %i[agent_config service_tier].freeze
        MCP_OPTIONS = %i[type name url headers allowed_tools].freeze
        private_constant :STATUSES, :OPTIONS, :MCP_OPTIONS

        def server_tool_aliases = SERVER_TOOL_ALIASES

        private

        def research_jobs_url
          'interactions'
        end

        def research_statuses = STATUSES

        def research_options = OPTIONS

        def research_agent(data)
          data['agent']
        end

        def research_job?(data)
          super && !data['agent'].to_s.empty?
        end

        def render_research_payload(prompt, agent:, attachments:, provider_options:)
          { agent:, input: render_interaction_content(prompt, attachments), background: true, stream: false }
            .merge(render_research_options(provider_options))
        end

        def merge_server_tool_entries(payload, entries)
          normalized = entries.map { |entry| Support::Utils.deep_symbolize_keys(entry) }
          normalized.each do |entry|
            next unless entry[:type].to_s == 'mcp_server'

            unsupported = entry.keys - MCP_OPTIONS
            next if unsupported.empty?

            raise ArgumentError, "Research MCP does not support: #{unsupported.join(', ')}"
          end
          super(payload, normalized)
        end

        def parse_research_usage(usage)
          parse_interaction_usage(usage).merge(server_tool_use: parse_interaction_server_tool_use(usage))
        end

        def parse_research_message(data, response, tokens)
          state = data.merge('status' => data['status'] == 'completed' ? 'completed' : 'incomplete')
          cost = Cost.from_h({ total: tokens.reported_cost }.compact, tokens:)
          parse_completion_body(state, raw: response, model: nil, cost:)
        end
      end
    end
  end
end
