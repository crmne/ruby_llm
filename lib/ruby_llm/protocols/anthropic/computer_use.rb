# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Anthropic
      module ComputerUse # :nodoc:
        CLICKS = {
          'left_click' => [:left, 1], 'right_click' => [:right, 1], 'middle_click' => [:middle, 1],
          'double_click' => [:left, 2], 'triple_click' => [:left, 3]
        }.freeze

        module_function

        def call?(call)
          call.namespace == 'computer' && !call.remote?
        end

        def confirmation_required?(_call)
          false
        end

        def perform(computer, call)
          return computer.screenshot if call.name == 'screenshot'

          name, options = parse_action(call)
          return { error: "Unsupported computer action: #{call.name}" } unless name

          result = computer.perform(name, **options)
          return result if result.is_a?(Hash) || %i[zoom cursor_position].include?(name)

          'OK'
        end

        def parse_action(call)
          input = call.arguments
          case call.name
          when 'zoom' then Protocol::ComputerActions.zoom(input.fetch('region'))
          when 'cursor_position' then Protocol::ComputerActions.cursor_position
          when 'type' then Protocol::ComputerActions.type(input.fetch('text'))
          when 'key' then Protocol::ComputerActions.keypress(parse_keys(input), repeat: input.fetch('repeat', 1))
          when 'hold_key' then Protocol::ComputerActions.hold_key(parse_keys(input), seconds: input.fetch('duration'))
          when 'wait' then Protocol::ComputerActions.wait(input.fetch('duration'))
          else parse_mouse(call.name, input)
          end
        end

        def parse_mouse(name, input)
          case name
          when *CLICKS.keys then parse_click(name, input)
          when 'mouse_move' then Protocol::ComputerActions.move(parse_position(input))
          when 'left_mouse_down' then Protocol::ComputerActions.mouse_down
          when 'left_mouse_up' then Protocol::ComputerActions.mouse_up
          when 'left_click_drag'
            path = [input.fetch('start_coordinate'), input.fetch('coordinate')]
            Protocol::ComputerActions.drag(path, keys: parse_keys(input))
          when 'scroll' then parse_scroll(input)
          end
        end

        def parse_click(name, input)
          button, count = CLICKS.fetch(name)
          Protocol::ComputerActions.click(parse_position(input), button:, count:, keys: parse_keys(input))
        end

        def parse_scroll(input)
          direction = input.fetch('scroll_direction')
          pixels = input.fetch('scroll_amount') * 100
          delta_x, delta_y = case direction
                             when 'up' then [0, -pixels]
                             when 'down' then [0, pixels]
                             when 'left' then [-pixels, 0]
                             when 'right' then [pixels, 0]
                             else raise Error, "Unknown scroll direction: #{direction}"
                             end
          Protocol::ComputerActions.scroll(parse_position(input), delta_x:, delta_y:, keys: parse_keys(input))
        end

        def parse_position(input)
          x, y = input['coordinate']
          { x:, y: }.compact
        end

        def parse_keys(input)
          input['text'].to_s.split('+')
        end
      end
    end
  end
end
