# frozen_string_literal: true

module RubyLLM
  class Provider
    # The agent is an executable with its own local login and model catalog.
    class LocalAgent < Provider # :nodoc: all
      def api_base
        nil
      end

      def headers
        {}
      end

      def acp_home
        @config.public_send(self.class.configuration_options.first)
      end

      class << self
        def configuration_options
          [:"#{slug}_home"]
        end

        alias configuration_requirements configuration_options

        def assume_models_exist?
          true
        end
      end
    end
  end
end
