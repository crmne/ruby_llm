# frozen_string_literal: true

module RubyLLM
  class Protocol
    module ComputerActions # :nodoc:
      module_function

      def click(position, button: :left, count: 1, keys: [])
        [:click, position.merge(button:, count:, keys:)]
      end

      def move(position, keys: [])
        [:move, position.merge(keys:)]
      end

      def drag(path, keys: [])
        [:drag, { path:, keys: }]
      end

      def mouse_down(position = {}) = [:mouse_down, position]
      def mouse_up(position = {}) = [:mouse_up, position]

      def scroll(position, delta_x: 0, delta_y: 0, keys: [])
        [:scroll, position.merge(delta_x:, delta_y:, keys:)]
      end

      def type(text) = [:type, { text: }]

      def keypress(keys, **options)
        [:keypress, { keys:, **options.slice(:repeat) }]
      end

      def hold_key(keys, seconds:) = [:hold_key, { keys:, seconds: }]
      def key_down(key) = [:key_down, { key: }]
      def key_up(key) = [:key_up, { key: }]

      def wait(seconds) = [:wait, { seconds: }]
      def navigate(url) = [:navigate, { url: }]
      def go_back = [:go_back, {}]
      def go_forward = [:go_forward, {}]

      def zoom(region) = [:zoom, { region: }]
      def cursor_position = [:cursor_position, {}]

      def error?(result)
        result.is_a?(Hash) && (result.key?(:error) || result.key?('error'))
      end
    end
  end
end
