# frozen_string_literal: true

module RubyLLM
  # A provider's refusal to answer one of a judgment's questions.
  class Refusal
    include Support::Inspectable

    def initialize # :nodoc:
      freeze
    end

    # Returns :refusal.
    def type
      :refusal
    end

    # Returns the answer as a Hash.
    def to_h
      { type: }
    end

    def inspect_attributes # :nodoc:
      {}
    end
  end
end
