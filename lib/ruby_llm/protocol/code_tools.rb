# frozen_string_literal: true

module RubyLLM
  class Protocol
    # Lets the code the model writes call the request's function tools.
    # Chat names those tools in the request's tool preferences, and a
    # protocol whose API runs such code declares them in #render_code_tools.
    module CodeTools # :nodoc:
      # Returns whether the last turn left code waiting on the provider's
      # servers for the results that follow it.
      def program_waiting?(_messages)
        false
      end

      private

      def apply_code_tools(payload, names)
        names ? render_code_tools(payload, names) : payload
      end

      def render_code_tools(_payload, _names)
        raise UnsupportedServerToolError, "#{@provider.name} does not run code that calls the chat's tools"
      end
    end
  end
end
