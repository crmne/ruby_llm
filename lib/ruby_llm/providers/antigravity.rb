# frozen_string_literal: true

module RubyLLM
  module Providers
    # Runs the local Antigravity agent in the configured user's profile.
    class Antigravity < Provider::LocalAgent
      protocol :acp, Protocols::ACP

      def acp_command # :nodoc:
        %w[agy acp]
      end
    end
  end
end
