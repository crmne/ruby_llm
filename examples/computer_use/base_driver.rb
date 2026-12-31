# frozen_string_literal: true

# The display interface RubyLLM::Computer expects.
class BaseDriver
  # Returns the screenshot width in pixels.
  def width
    raise NotImplementedError, 'Implement width in your driver'
  end

  # Returns the screenshot height in pixels.
  def height
    raise NotImplementedError, 'Implement height in your driver'
  end

  # Returns the current screen as a RubyLLM::Attachment.
  def screenshot
    raise NotImplementedError, 'Implement screenshot in your driver'
  end

  # RubyLLM::Computer passes an action symbol and keyword arguments.
  # Implement only the actions and options your application allows.
  # Call +super+ to reject everything else.
  #
  # Pointer actions use screenshot pixels. +keys+ lists held modifiers.
  #
  # == Zooming
  # Return a cropped image attachment for [left, top, right, bottom].
  #
  #   perform(:zoom, region: [499, 180, 819, 240])
  #
  # == Clicks
  # +button+ is :left, :middle or :right. +count+ is the number of clicks.
  # Without +x+ and +y+, click at the current pointer position.
  #
  #   perform(:click, x: 120, y: 80, button: :left, count: 1, keys: [])
  #
  # == Moving and dragging
  # A move gives the destination. A drag gives an ordered path of [x, y] points.
  #
  #   perform(:move, x: 120, y: 80, keys: [])
  #   perform(:drag, path: [[120, 80], [300, 200]], keys: ['Shift'])
  #
  # == Pressing and releasing the mouse button
  # Without +x+ and +y+, use the current pointer position.
  #
  #   perform(:mouse_down, x: 120, y: 80)
  #   perform(:mouse_up, x: 300, y: 200)
  #
  # == Scrolling
  # Positive +delta_x+ scrolls right. Positive +delta_y+ scrolls down.
  # Without +x+ and +y+, scroll at the current pointer position.
  #
  #   perform(:scroll, x: 120, y: 80, delta_x: 0, delta_y: 300, keys: [])
  #
  # == Typing text
  #
  #   perform(:type, text: 'Luna')
  #
  # == Keypresses and shortcuts
  # Press the keys together. +repeat+ is the total number of presses
  # and defaults to 1.
  #
  #   perform(:keypress, keys: ['Control', 'a'])
  #   perform(:keypress, keys: ['ArrowDown'], repeat: 3)
  #
  # == Holding and releasing keys
  # +hold_key+ holds a combination for a duration. +key_down+ and +key_up+
  # press and release a single key in separate actions.
  #
  #   perform(:hold_key, keys: ['Shift'], seconds: 1)
  #   perform(:key_down, key: 'Shift')
  #   perform(:key_up, key: 'Shift')
  #
  # == Waiting
  #
  #   perform(:wait, seconds: 0.5)
  #
  # == Browser navigation
  #
  #   perform(:navigate, url: 'https://example.org/')
  #   perform(:go_back)
  #   perform(:go_forward)
  def perform(action, **)
    raise ArgumentError, "Unsupported action or options: #{action}"
  end
end
