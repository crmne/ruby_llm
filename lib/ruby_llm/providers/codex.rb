# frozen_string_literal: true

module RubyLLM
  module Providers
    # Runs the local Codex agent in the configured user's profile.
    class Codex < Provider::LocalAgent
      protocol :acp, Protocols::ACP

      def acp_command # :nodoc:
        %w[codex-acp]
      end
    end
  end
end
