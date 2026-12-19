# frozen_string_literal: true

module RubyLLM
  module TestHelper
    # A request a test made to a provider, stubbed or not, as listed by
    # TestHelper#llm_requests:
    #
    #   request = llm_requests.last
    #   request.operation             # => :embed
    #   request.model                 # => "text-embedding-3-small"
    #   request.input                 # => "Ruby is a programmer's best friend"
    #   request.options[:dimensions]  # => 512
    class Request
      include Support::Inspectable

      READERS = %i[provider model input].freeze # :nodoc:

      # The operation, named after the RubyLLM method that made it: +:chat+,
      # +:embed+, +:paint+, +:animate+, +:speak+, +:transcribe+, +:ocr+,
      # +:moderate+, +:rerank+, +:judge+, or +:research+.
      attr_reader :operation

      # The provider's slug, such as <tt>"openai"</tt>.
      attr_reader :provider

      # The id of the model the provider was asked for, after RubyLLM
      # resolved any alias, or the agent of a research request.
      attr_reader :model

      # What the operation was given first: a chat's messages, the text to
      # embed, the prompt to paint, the file to transcribe, the query to
      # rerank.
      attr_reader :input

      # The request's other arguments, such as +:dimensions+, +:schema+,
      # +:tools+, or +:documents+, keyed by their RubyLLM names.
      attr_reader :options

      def initialize(operation:, provider:, model:, input:, options:) # :nodoc:
        @operation = operation
        @provider = provider.to_s
        @model = model
        @input = input
        @options = options.freeze
        freeze
      end

      def matches?(operation, expected) # :nodoc:
        self.operation == operation && expected.all? do |name, value|
          actual = READERS.include?(name) ? public_send(name) : options[name]
          value = value.to_s if name == :provider && value.is_a?(Symbol)
          case actual
          when value then true
          else false
          end
        end
      end

      def inspect_attributes # :nodoc:
        { operation:, provider:, model:, input: }
      end
    end
  end
end
