# frozen_string_literal: true

module RubyLLM
  module Accounting
    # Usage and cost for an operation a provider bills per request through a
    # resource rather than a model, such as a search endpoint. Each billed
    # request counts as one search unit, priced under the resource's id
    # through Configuration#price.
    module BilledRequests # :nodoc: all
      include Usage::Result

      private

      def billed_tokens
        return ruby_llm_usage_tokens unless ruby_llm_usage_entries.empty?

        Tokens.new(search_units: @billed_requests)
      end

      def billed_cost
        return ruby_llm_usage_cost unless ruby_llm_usage_entries.empty?

        Cost.new(tokens: billed_tokens, model: model_info, category: :search_units)
      end

      def model_info
        RubyLLM.models.find(model, provider: @provider)
      rescue ModelNotFoundError
        Model.default(model, @provider)
      end
    end
  end
end
