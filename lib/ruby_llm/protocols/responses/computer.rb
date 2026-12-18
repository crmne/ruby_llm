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
        # A computer_call_output must carry an image, so a screenshot result
        # without one answers with a blank pixel and the reason.
        BLANK_SCREENSHOT = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk' \
                           'YAAAAAYAAjCB0C8AAAAASUVORK5CYII='

        def parse_computer_calls(output)
          output.select { |item| item['type'] == 'computer_call' }.flat_map { |item| computer_tool_calls(item) }
        end

        def computer_tool_calls(item)
          actions = item['actions'] || [item['action']].compact
          actions += [{ 'type' => SCREENSHOT }] unless actions.dig(-1, 'type') == SCREENSHOT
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
          computer_action?(tool_call) && tool_call.name == SCREENSHOT &&
            !tool_call.provider_call_id.to_s.include?(ACTION_SEPARATOR)
        end

        # Only calls parsed from a computer_call answer as one: a computer
        # toolset turn of another provider replays as function calls.
        def computer_members(messages)
          native = native_computer_call_ids(messages)
          messages.flat_map { |message| message.tool_calls.values }
                  .select { |call| computer_action?(call) && native.include?(computer_call_id(call)) }
                  .to_h { |call| [call.provider_call_id, call] }
        end

        def native_computer_call_ids(messages)
          messages.flat_map { |message| message.raw_content.is_a?(Array) ? message.raw_content : [] }
                  .filter_map { |item| item['call_id'] if item['type'] == 'computer_call' }
        end

        def computer_call_id(call)
          call.provider_call_id.to_s.split(ACTION_SEPARATOR).first
        end

        def render_computer_result(message, messages)
          return [] if message.provider_call_id.to_s.include?(ACTION_SEPARATOR)

          image = message.attachments.find { |attachment| attachment.type == :image }
          items = [{ type: 'computer_call_output', call_id: message.provider_call_id,
                     output: render_computer_screenshot(image) }]
          failures = computer_failures(message, messages)
          unless image
            failures << "screenshot: #{message.tool_error_message || message.content} No screenshot was taken."
          end
          items << { role: 'user', content: [{ type: 'input_text', text: failures.join("\n") }] } if failures.any?
          items
        end

        def render_computer_screenshot(image)
          return { type: 'computer_screenshot', image_url: BLANK_SCREENSHOT } unless image

          screenshot = { type: 'computer_screenshot', image_url: image.url_or_data_uri }
          @provider&.original_image_detail? ? screenshot.merge(detail: 'original') : screenshot
        end

        # A provider can reuse a call ID in a later turn, and a declined
        # screenshot is answered before the actions run, so the failures are
        # the results of this turn's own action calls, wherever they are.
        def computer_failures(screenshot, messages)
          batch = messages.find { |message| message.tool_calls.key?(screenshot.tool_call_id) }
          prefix = "#{screenshot.provider_call_id}#{ACTION_SEPARATOR}"
          actions = batch.tool_calls.each_value.select { |call| call.provider_call_id.to_s.start_with?(prefix) }
                         .to_h { |call| [call.id, call] }
          messages.filter_map do |result|
            action = actions[result.tool_call_id]
            error = action && result.tool_error_message
            "#{action.name}: #{error}" if error
          end
        end
      end
    end
  end
end
