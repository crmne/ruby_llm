# frozen_string_literal: true

module RubyLLM
  module Protocols
    # One turn in a fresh Copilot CLI session. The RubyLLM chat owns
    # history, local tool execution, approvals and continuation.
    class Copilot < Protocol # :nodoc: all
      # Model IDs belong to the signed-in user and stay out of the shared registry.
      def list_models
        []
      end

      def render_payload(messages, tools:, model:, stream:, tool_prefs:, **options)
        validate_options(messages, tool_prefs, options)
        instructions, history = messages.partition { |message| message.role == :system }
        {
          model: model.id, stream: stream,
          instructions: instructions.map(&:content).join("\n\n"),
          transcript: JSON.generate(history.map { |message| render_message(message) }),
          tools: tools.map { |name, tool| render_tool(name, tool) }
        }
      end

      def sync_response(payload, headers = {}, &block)
        raise ArgumentError, 'Copilot does not accept HTTP headers' unless headers.empty?

        index = 0
        streamed = +''
        answer = @provider.run_step(payload) do |text|
          streamed << text
          block&.call(Chunk.new(role: :assistant, content: text, model: model.id, index: index))
          index += 1
        end
        parse_answer(answer, payload.fetch(:tools), streamed)
      end

      alias stream_response sync_response

      private

      def validate_options(messages, tool_prefs, options)
        unsupported = options.select { |_, value| value }.keys
        unsupported << :tool_choice if tool_prefs.to_h.values.any?
        raise ArgumentError, "Unsupported Copilot options: #{unsupported.join(', ')}" unless unsupported.empty?
        raise ArgumentError, 'Copilot only accepts text' if messages.any? { |message| message.attachments.any? }
      end

      def render_message(message)
        calls = message.tool_calls.values.map do |call|
          { id: call.id, name: call.name, arguments: call.arguments }
        end
        { role: message.role, content: message.content, tool_calls: calls.empty? ? nil : calls,
          tool_call_id: message.tool_call_id }.compact
      end

      def render_tool(name, tool)
        { name: name.to_s, description: tool.description.to_s,
          input_schema: ChatCompletions::Tools.parameters_schema_for(tool) }
      end

      def parse_answer(answer, tools, streamed)
        case answer.is_a?(Hash) && answer.transform_keys(&:to_sym)
        in { call: String => name, arguments: Hash => args } if tools.any? { |tool| tool[:name] == name }
          id = "call_#{SecureRandom.hex(12)}"
          call = ToolCall.new(id: id, name: name, arguments: args)
          Message.new(role: :assistant, model: model.id, content: streamed,
                      tool_calls: { id => call }, finish_reason: 'tool_calls')
        in { text: String => text } unless text.empty?
          Message.new(role: :assistant, model: model.id, content: text, finish_reason: 'stop')
        else
          raise Error, 'Invalid response from the Copilot CLI'
        end
      end
    end
  end
end
