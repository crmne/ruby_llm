# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Responses
      # The computer tool. A computer_call carries an ordered batch of
      # actions and takes one screenshot back, so each action becomes a call
      # to the application's tool of that name in the computer namespace,
      # and a screenshot call closes the batch. The closing call answers
      # with the computer_call's own call_id; the actions before it carry
      # that id with their position.
      module Computer
        module_function

        NAMESPACE = 'computer'
        ACTION_SEPARATOR = '/'
        SCREENSHOT = 'screenshot'
        SKIPPED_ACTION = 'Not executed: an earlier computer action in this turn failed.'

        def parse_computer_calls(output)
          output.select { |item| item['type'] == 'computer_call' }.flat_map { |item| computer_tool_calls(item) }
        end

        def computer_tool_calls(item)
          actions = item['actions'] || [item['action']].compact
          actions += [{ 'type' => SCREENSHOT }] unless actions.last&.fetch('type', nil) == SCREENSHOT
          last = actions.size - 1
          actions.each_with_index.map do |action, index|
            id = index == last ? item['call_id'] : [item['call_id'], index].join(ACTION_SEPARATOR)
            ToolCall.new(provider_call_id: id, name: action['type'], namespace: NAMESPACE,
                         arguments: action.except('type').compact)
          end
        end

        def computer_action?(tool_call)
          tool_call.namespace == NAMESPACE
        end

        def computer_screenshot_call?(tool_call)
          computer_action?(tool_call) && !tool_call.provider_call_id.to_s.include?(ACTION_SEPARATOR)
        end

        def computer_members(messages)
          messages.select(&:tool_call?).flat_map { |message| message.tool_calls.values }
                  .select { |call| computer_action?(call) }.to_h { |call| [call.provider_call_id, call] }
        end

        def render_computer_result(message, messages, members)
          return [] if message.provider_call_id.to_s.include?(ACTION_SEPARATOR)

          call_id = message.provider_call_id
          items = [{ type: 'computer_call_output', call_id:, output: render_computer_screenshot(message) }]
          failures = computer_failures(call_id, messages, members)
          items << { role: 'user', content: [{ type: 'input_text', text: failures.join("\n") }] } if failures.any?
          items
        end

        def render_computer_screenshot(message)
          image = message.attachments.find { |attachment| attachment.type == :image }
          unless image
            raise Error, "The computer call #{message.provider_call_id} needs a screenshot: return an image " \
                         'from the screenshot tool in the computer namespace'
          end

          screenshot = { type: 'computer_screenshot', image_url: image.url_or_data_uri }
          @provider&.original_image_detail? ? screenshot.merge(detail: 'original') : screenshot
        end

        def computer_failures(call_id, messages, members)
          prefix = "#{call_id}#{ACTION_SEPARATOR}"
          messages.filter_map do |result|
            next unless result.tool_result? && result.provider_call_id.to_s.start_with?(prefix)

            error = result.tool_error_message
            "#{members[result.provider_call_id]&.name}: #{error}" if error
          end
        end
      end
    end
  end
end
