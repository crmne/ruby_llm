# frozen_string_literal: true

module RubyLLM
  module Support # :nodoc:
    class Deprecator # :nodoc:
      def initialize
        @warned_models = Set.new
        @lock = Mutex.new
      end

      def warn(message)
        case RubyLLM.config.deprecation_behavior
        when :silence
          nil
        when :raise
          raise DeprecationError, message
        else
          RubyLLM.logger.warn(message)
        end
      end

      def deprecate(name, replacement:, removal:)
        warn("#{name} is deprecated and will be removed in RubyLLM #{removal}. Use #{replacement} instead.")
      end

      def deprecated_model(model, config: RubyLLM.config)
        return unless model&.deprecated?

        case config.model_deprecation_behavior
        when :silence
          nil
        when :raise
          raise DeprecationError, model_message(model)
        else
          (config.logger || RubyLLM.logger).warn(model_message(model)) if first_warning?(model)
        end
      end

      private

      def first_warning?(model)
        @lock.synchronize { !@warned_models.add?([model.provider, model.id]).nil? }
      end

      def model_message(model)
        name = "#{model.provider_class&.display_name || model.provider} model #{model.id}"
        date = model.shutdown_date
        return "#{name} is deprecated. Move to a current model before the provider shuts it down." unless date
        return "#{name} was shut down on #{date.iso8601}. Requests to it are expected to fail." if date < Date.today

        "#{name} is deprecated and shuts down on #{date.iso8601}. Move to a current model before then."
      end
    end
  end
end
