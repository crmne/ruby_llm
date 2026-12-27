# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Interactions
      module ComputerUse # :nodoc:
        CLICKS = {
          'click' => [:left, 1], 'double_click' => [:left, 2], 'triple_click' => [:left, 3],
          'middle_click' => [:middle, 1], 'right_click' => [:right, 1]
        }.freeze
        ACTIONS = (CLICKS.keys + %w[mouse_down mouse_up move type drag_and_drop wait press_key key_down key_up
                                    hotkey take_screenshot scroll go_back go_forward navigate]).freeze

        module_function

        def call?(call)
          call.namespace.nil? && ACTIONS.include?(call.name) && !call.remote?
        end

        def confirmation_required?(call)
          safety_decision(call) == 'require_confirmation'
        end

        def perform(computer, call)
          decision = safety_decision(call)
          unless %w[regular allowed require_confirmation].include?(decision)
            raise Error, "Computer action blocked: #{decision}"
          end

          actions = [parse_action(computer, call)].compact
          if call.name == 'type' && call.arguments['press_enter']
            actions << Protocol::ComputerActions.keypress(['Enter'])
          end

          actions.each do |name, options|
            result = computer.perform(name, **options)
            return result if Protocol::ComputerActions.error?(result)
          end

          metadata = { url: computer.url }.compact
          metadata[:safety_acknowledgement] = true if decision == 'require_confirmation'
          [JSON.generate(metadata), computer.screenshot]
        end

        def parse_action(computer, call)
          input = call.arguments
          case call.name
          when 'take_screenshot' then nil
          when 'wait' then Protocol::ComputerActions.wait(input.fetch('seconds', 1))
          when 'navigate' then Protocol::ComputerActions.navigate(input.fetch('url'))
          when 'go_back' then Protocol::ComputerActions.go_back
          when 'go_forward' then Protocol::ComputerActions.go_forward
          when 'type' then Protocol::ComputerActions.type(input.fetch('text'))
          when 'press_key' then Protocol::ComputerActions.keypress([input.fetch('key')])
          when 'hotkey' then Protocol::ComputerActions.keypress(input.fetch('keys'))
          when 'key_down' then Protocol::ComputerActions.key_down(input.fetch('key'))
          when 'key_up' then Protocol::ComputerActions.key_up(input.fetch('key'))
          else parse_mouse(computer, call.name, input)
          end
        end

        def parse_mouse(computer, name, input)
          if name == 'drag_and_drop'
            path = [
              denormalize_coordinates(computer, input, 'start_'),
              denormalize_coordinates(computer, input, 'end_')
            ]
            return Protocol::ComputerActions.drag(path)
          end

          position = parse_position(computer, input)
          case name
          when 'move' then Protocol::ComputerActions.move(position)
          when 'mouse_down' then Protocol::ComputerActions.mouse_down(position)
          when 'mouse_up' then Protocol::ComputerActions.mouse_up(position)
          when 'scroll' then parse_scroll(position, input)
          else parse_click(name, position)
          end
        end

        def parse_click(name, position)
          button, count = CLICKS.fetch(name)
          Protocol::ComputerActions.click(position, button:, count:)
        end

        def parse_scroll(position, input)
          pixels = input.fetch('magnitude_in_pixels', 300)
          direction = input.fetch('direction')
          case direction
          when 'up' then Protocol::ComputerActions.scroll(position, delta_y: -pixels)
          when 'down' then Protocol::ComputerActions.scroll(position, delta_y: pixels)
          when 'left' then Protocol::ComputerActions.scroll(position, delta_x: -pixels)
          when 'right' then Protocol::ComputerActions.scroll(position, delta_x: pixels)
          else raise Error, "Unknown scroll direction: #{direction}"
          end
        end

        def parse_position(computer, input)
          x, y = denormalize_coordinates(computer, input)
          { x:, y: }
        end

        # The Interactions API reports x and y in thousandths of the screen width
        # and height, but the driver expects pixel coordinates.
        def denormalize_coordinates(computer, input, prefix = '')
          [(input.fetch("#{prefix}x") * computer.width).div(1000),
           (input.fetch("#{prefix}y") * computer.height).div(1000)]
        end

        def safety_decision(call)
          return 'regular' unless call.arguments.key?('safety_decision')

          call.arguments['safety_decision']&.fetch('decision', nil)
        end
      end
    end
  end
end
