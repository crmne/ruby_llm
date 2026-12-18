# frozen_string_literal: true

module RubyLLM
  module Providers
    # GitHub Copilot through the standalone CLI, authorized by the user.
    # Set +copilot_token+ on a separate RubyLLM.context for each user.
    class Copilot < Provider
      protocol :copilot, Protocols::Copilot

      def api_base # :nodoc:
        'https://api.githubcopilot.com'
      end

      def headers # :nodoc:
        {}
      end

      def run_step(payload, &) # :nodoc:
        Runtime.new(@config).call(payload, &)
      end

      class << self
        def configuration_options # :nodoc:
          %i[copilot_token]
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
