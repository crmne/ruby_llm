# frozen_string_literal: true

module RubyLLM
  class Protocol
    # The lifecycle of a hosted, single-turn research job: one submission,
    # then polling and cancellation by the job's ID. A protocol including it
    # supplies the job URL, the request payload, its statuses, and how a
    # finished job becomes a Message.
    module ResearchJobs # :nodoc:
      def create_research_job(prompt, agent:, with: nil, provider_tools: nil, provider_options: {})
        raise ArgumentError, 'Research requires a nonempty prompt' unless prompt.is_a?(String) && !prompt.empty?

        attachments = Attachment.wrap(with, config: @config)
        payload = render_research_payload(prompt, agent:, attachments:, provider_options:)
        payload = render_research_tools(payload, provider_tools)
        response = @connection.post(research_url, payload, idempotent: false)
        parse_research_job(response, agent:)
      end

      def find_research_job(id)
        response = @connection.get(research_url(id))
        raise RubyLLM::Error.new("#{id} is not a research job", response:) unless research_job?(response.body)

        parse_research_job(response, id:)
      end

      def refresh_research_job(job, timeout: nil)
        response = @connection.get(research_url(job.id)) do |request|
          request.options.timeout = request_timeout(timeout)
        end
        parse_research_state(response)
      end

      def cancel_research_job(job, timeout: nil)
        response = @connection.post("#{research_url(job.id)}/cancel", {}, idempotent: false) do |request|
          request.options.timeout = request_timeout(timeout)
        end
        parse_research_state(response)
      end

      private

      def research_url(id = nil)
        return research_jobs_url if id.nil?
        raise ArgumentError, 'Research job ID must not be empty' if id.to_s.empty?

        "#{research_jobs_url}/#{URI.encode_www_form_component(id)}"
      end

      def request_timeout(timeout)
        [timeout, @config.request_timeout].compact.min
      end

      def render_research_tools(payload, provider_tools)
        payload[:tools] = [] unless provider_tools.nil?
        entries = if provider_tools.is_a?(Hash)
                    RubyLLM::Tools::ProviderTools.normalize([], provider_tools)
                  else
                    RubyLLM::Tools::ProviderTools.normalize(Array(provider_tools), {})
                  end
        apply_provider_tools(payload, entries)
      end

      def render_research_options(provider_options)
        options = Support::Utils.deep_symbolize_keys(provider_options)
        unsupported = options.keys - research_options
        unless unsupported.empty?
          raise ArgumentError, "Research options only support #{research_options.join(', ')}: " \
                               "#{unsupported.join(', ')}"
        end

        options
      end

      def parse_research_job(response, agent: nil, id: nil)
        data = response.body
        state = parse_research_state(response)
        ResearchJob.new(id: research_job_id(data), provider: @provider.slug,
                        agent: research_agent(data) || agent, protocol: self, **state)
      rescue RubyLLM::Error, ArgumentError, KeyError, NoMethodError, TypeError => e
        identifier = id || (research_job_id(data) if data.is_a?(Hash))
        raise if identifier.to_s.empty?

        returned_agent = research_agent(data) if data.is_a?(Hash)
        job = ResearchJob.new(id: identifier, provider: @provider.slug, agent: agent || returned_agent,
                              protocol: self, status: :pending, raw: data)
        raise ResearchJob::Error.new("Research returned an invalid job response (job #{identifier}): #{e.message}",
                                     job:, response:), cause: e
      end

      def parse_research_state(response)
        data = response.body
        unless data.is_a?(Hash) && !research_job_id(data).to_s.empty? && research_statuses.key?(data['status'])
          raise RubyLLM::Error.new('Research returned no recognized job state', response:)
        end

        status = research_statuses.fetch(data['status'])
        tokens = parse_research_tokens(data)
        message = parse_research_message(data, response, tokens) if %i[completed incomplete].include?(status)
        { status:, raw: data, message:, error: parse_research_error(data), tokens: }
      end

      def research_job_id(data)
        data['id']
      end

      def research_job?(_data)
        true
      end

      def parse_research_tokens(data)
        fields = parse_research_usage(data['usage'] || {}).compact.transform_keys do |key|
          key.to_s.delete_suffix('_tokens').to_sym
        end
        Tokens.new(**fields)
      end

      def parse_research_error(data)
        errors = Array(data['errors']).filter_map { |error| error['message'] }
        errors << (data['error'].is_a?(Hash) ? data['error']['message'] : data['error']) if data['error']
        errors.join('; ') unless errors.empty?
      end
    end
  end
end
