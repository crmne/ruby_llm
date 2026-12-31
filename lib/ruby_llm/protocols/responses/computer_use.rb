# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Responses
      module ComputerUse # :nodoc:
        BUTTONS = { 'left' => :left, 'right' => :right, 'wheel' => :middle }.freeze

        module_function

        def call?(call)
          call.namespace == 'computer' && call.name == 'actions' && !call.remote?
        end

        def batches(messages)
          messages.each_with_object({}) do |message, calls|
            message.tool_calls.each_value { |call| calls[call.id] = call if call?(call) }
          end
        end

        def confirmation_required?(call)
          !call.arguments.fetch('pending_safety_checks').empty?
        end

        def perform(computer, call)
          actions = call.arguments.fetch('actions')
          raise Error, 'Expected a nonempty batch of computer actions' unless actions.is_a?(Array) && actions.any?

          batch = actions.filter_map { |action| parse_action(action) }
          batch.each do |name, options|
            result = computer.perform(name, **options)
            return result if Protocol::ComputerActions.error?(result)
          end
          computer.screenshot
        end

        def parse_action(action)
          raise Error, 'Invalid computer action' unless action.is_a?(Hash)

          keys = parse_keys(action)
          case action['type']
          when 'click', 'double_click' then parse_click(action, keys)
          when 'move' then Protocol::ComputerActions.move(parse_position(action), keys:)
          when 'drag' then Protocol::ComputerActions.drag(parse_path(action['path']), keys:)
          when 'scroll' then parse_scroll(action, keys)
          when 'keypress' then parse_keypress(keys)
          when 'type' then parse_type(action)
          when 'wait' then Protocol::ComputerActions.wait(0.5)
          when 'screenshot' then nil
          else raise Error, "Unsupported computer action: #{action['type'].inspect}"
          end
        end

        def parse_click(action, keys)
          double = action['type'] == 'double_click'
          button = double ? :left : BUTTONS.fetch(action['button']) { raise Error, 'Unsupported computer button' }
          Protocol::ComputerActions.click(parse_position(action), button:, count: double ? 2 : 1, keys:)
        end

        def parse_scroll(action, keys)
          delta_x = integer(action, 'scroll_x')
          delta_y = integer(action, 'scroll_y')
          Protocol::ComputerActions.scroll(parse_position(action), delta_x:, delta_y:, keys:)
        end

        def parse_keys(action)
          keys = action['keys'] || []
          raise Error, 'Invalid computer keys' unless keys.is_a?(Array) && keys.all?(String)

          keys
        end

        def parse_keypress(keys)
          raise Error, 'Missing computer keypress keys' if keys.empty?

          Protocol::ComputerActions.keypress(keys)
        end

        def parse_type(action)
          raise Error, 'Missing computer text' unless action['text'].is_a?(String)

          Protocol::ComputerActions.type(action['text'])
        end

        def parse_path(path)
          raise Error, 'Invalid computer drag path' unless path.is_a?(Array) && path.any?

          path.map { |position| parse_position(position).values_at(:x, :y) }
        end

        def parse_position(position)
          { x: integer(position, 'x'), y: integer(position, 'y') }
        end

        def integer(action, field)
          value = action[field] if action.is_a?(Hash)
          raise Error, "Invalid computer action #{field}" unless value.is_a?(Integer)

          value
        end

        def render_call(call)
          { type: 'computer_call', call_id: call.provider_call_id, status: 'completed',
            actions: call.arguments.fetch('actions'),
            pending_safety_checks: call.arguments.fetch('pending_safety_checks') }
        end

        def render_result(call, message)
          screenshot = message.attachments.first
          unless message.attachments.one? && screenshot.image? && message.content.to_s.empty?
            raise Error, 'The Responses API requires a screenshot for a computer call and cannot send a denial or error'
          end

          output = { type: 'computer_screenshot', image_url: screenshot.url_or_data_uri, detail: 'original' }
          result = { type: 'computer_call_output', call_id: call.provider_call_id, output: }
          checks = call.arguments.fetch('pending_safety_checks')
          result[:acknowledged_safety_checks] = checks unless checks.empty?
          result
        end
      end
    end
  end
end
