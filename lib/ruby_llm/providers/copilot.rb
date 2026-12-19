# frozen_string_literal: true

module RubyLLM
  module Providers
    # GitHub Copilot through the standalone CLI, authorized by the user.
    # Set +copilot_token+ on a separate RubyLLM.context for each user.
    class Copilot < Provider
      protocol :copilot, Protocols::Copilot

      protocol :acp, Protocols::ACP

      def initialize(config) # :nodoc:
        if config.copilot_token && config.copilot_home
          raise ConfigurationError, 'Choose a Copilot token or a local profile'
        end

        super
      end

      def protocol_for(model, **) # :nodoc:
        @config.copilot_home ? protocols.fetch(:acp) : super
      end

      def acp_command # :nodoc:
        %w[copilot --acp --stdio]
      end

      def acp_home # :nodoc:
        @config.copilot_home
      end

      def api_base # :nodoc:
        'https://api.githubcopilot.com'
      end

      def headers # :nodoc:
        {}
      end

      def run_step(payload, &) # :nodoc:
        raise ConfigurationError, 'Set copilot_token to use the headless Copilot CLI' unless @config.copilot_token

        Runtime.new(@config).call(payload, &)
      end

      class << self
        def configuration_options # :nodoc:
          %i[copilot_token copilot_home]
        end

        def configured?(config) # :nodoc:
          !!(config.copilot_token || config.copilot_home)
        end

        def configuration_requirements # :nodoc:
          %i[copilot_token]
        end

        # The CLI resolves model IDs against the user's plan and policy.
        def assume_models_exist? # :nodoc:
          true
        end
      end
    end
  end
end
