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

        def parse_computer_calls(output, finish_reason: nil)
          items = output.select { |item| item['type'] == 'computer_call' }
          return items.flat_map { |item| computer_tool_calls(item) } unless @computer_driver

          items.filter_map { |item| parse_computer_call(item, finish_reason:) }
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
        # toolset turn of another provider replays as function calls. A
        # provider can reuse a call ID in a later turn, so membership is by
        # each turn's own calls.
        def computer_members(messages)
          messages.each_with_object(Set.new) do |message, members|
            native = native_computer_call_ids(message)
            message.tool_calls.each_value do |call|
              members << call.id if computer_action?(call) && native.include?(computer_call_id(call))
            end
          end
        end

        def native_computer_call_ids(message)
          raw = message.raw_content
          raw.is_a?(Array) ? raw.filter_map { |item| item['call_id'] if item['type'] == 'computer_call' } : []
        end

        def computer_call_id(call)
          call.provider_call_id.to_s.split(ACTION_SEPARATOR).first
        end

        def render_computer_result(message, messages)
          return [] if message.provider_call_id.to_s.include?(ACTION_SEPARATOR)

          image = message.attachments.find { |attachment| attachment.type == :image }
          items = [{ type: 'computer_call_output', call_id: message.provider_call_id,
                     output: render_computer_screenshot(image) }]
          notes = [screenshot_note(message, image), *computer_failures(message, messages)].compact
          items << { role: 'user', content: [{ type: 'input_text', text: notes.join("\n") }] } if notes.any?
          items
        end

        # A file store keeps a screenshot as a file the model can open, and
        # the result then holds a note naming it instead of the image.
        def screenshot_note(message, image)
          error = message.tool_error_message
          kept = message.attachments.select(&:text?).map(&:content)
          text = note_text([error || message.content, *kept])
          return "screenshot: #{text} No screenshot was taken." unless image || (kept.any? && !error)

          "screenshot: #{text}" unless text.empty?
        end

        def note_text(parts)
          parts.map { |part| part.to_s.strip }.reject(&:empty?).join(' ')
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
