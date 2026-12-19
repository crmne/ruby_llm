# frozen_string_literal: true

module RubyLLM
  module Providers
    # Runs the local ClaudeCode agent in the configured user's profile.
    class ClaudeCode < Provider::LocalAgent
      protocol :acp, Protocols::ACP

      def acp_command # :nodoc:
        %w[claude-agent-acp]
      end
    end
  end
end
