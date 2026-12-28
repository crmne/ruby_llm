# frozen_string_literal: true

require 'stringio'
require 'ruby_llm'
require_relative 'base_driver'
require_relative 'browser_keys'

# Captures and controls the entire X11 display in Docker.
class DesktopDriver < BaseDriver
  X11_KEYS = {
    'Enter' => 'Return', 'Space' => 'space', 'Backspace' => 'BackSpace', 'CapsLock' => 'Caps_Lock',
    'ArrowLeft' => 'Left', 'ArrowRight' => 'Right', 'ArrowUp' => 'Up', 'ArrowDown' => 'Down',
    'PageUp' => 'Page_Up', 'PageDown' => 'Page_Down',
    'Control' => 'Control_L', 'Shift' => 'Shift_L', 'Alt' => 'Alt_L', 'Meta' => 'Super_L'
  }.freeze

  def initialize(page, desktop:)
    super()
    @page = page
    @desktop = desktop
  end

  def width = @desktop.viewport.fetch(:width)
  def height = @desktop.viewport.fetch(:height)
  def url = @page.url

  def screenshot
    capture(x: 0, y: 0, width:, height:)
  end

  def perform(action, **options)
    case [action, options]
    in [:zoom, { region: }]
      capture(**zoom_clip(region))
    in [:click | :move | :scroll | :mouse_down | :mouse_up, _]
      pointer_action(action, options) { super }
    in [:type, { text: String => text }] if text.size <= 32
      insert_text(text)
    in [:keypress, { keys: }]
      BrowserKeys.press(keys, repeat: options.fetch(:repeat, 1), address_bar: true) { |names| press(names) }
    in [:go_back, {}]
      press(BrowserKeys::GO_BACK)
    in [:go_forward, {}]
      press(BrowserKeys::GO_FORWARD)
    in [:wait, { seconds: 0..60 }]
      sleep(options[:seconds])
    else
      super
    end
  end

  private

  def press(names)
    chord = names.map { |key| X11_KEYS.fetch(key, key) }.join('+')
    @desktop.exec('xdotool', 'key', chord)
  end

  def zoom_clip(region)
    case region
    in [Integer => left, Integer => top, Integer => right, Integer => bottom] if
      left.between?(0, right - 1) && right <= width && top.between?(0, bottom - 1) && bottom <= height
      { x: left, y: top, width: right - left, height: bottom - top }
    else
      raise ArgumentError, 'Zoom region must be a nonempty rectangle inside the display'
    end
  end

  def capture(**clip)
    size = "#{clip.fetch(:width)}x#{clip.fetch(:height)}"
    display = ":99+#{clip.fetch(:x)},#{clip.fetch(:y)}"
    png = @desktop.exec('ffmpeg', '-loglevel', 'error', '-f', 'x11grab', '-video_size', size,
                        '-i', display, '-frames:v', '1', '-f', 'image2pipe', '-vcodec', 'png', 'pipe:1')
    RubyLLM::Attachment.new(StringIO.new(png), filename: 'screen.png')
  end

  def mouse_button(action, options)
    command = action == :mouse_down ? 'mousedown' : 'mouseup'
    case options
    in {}
      @desktop.exec('xdotool', command, '1')
    in { x:, y:, **nil } if on_screen?(x, y)
      @desktop.exec('xdotool', 'mousemove', x.to_s, y.to_s, command, '1')
    else
      yield
    end
  end

  def pointer_action(action, options, &)
    return mouse_button(action, options, &) if %i[mouse_down mouse_up].include?(action)
    return yield unless (options in { x:, y:, keys: [] }) && on_screen?(x, y)

    move = ['xdotool', 'mousemove', x.to_s, y.to_s]
    case [action, options]
    in [:click, { button: :left, count: 1 | 2 }]
      @desktop.exec(*move, 'click', '--repeat', options[:count].to_s, '1')
    in [:move, _]
      @desktop.exec(*move)
    in [:scroll, { delta_x: Integer => dx, delta_y: Integer => dy }]
      @desktop.exec(*move)
      wheel(dx, 6, 7)
      wheel(dy, 4, 5)
    else
      yield
    end
  end

  def on_screen?(horizontal, vertical)
    horizontal.is_a?(Integer) && horizontal.between?(0, width - 1) &&
      vertical.is_a?(Integer) && vertical.between?(0, height - 1)
  end

  def wheel(pixels, negative, positive)
    return if pixels.zero?

    steps = (pixels.abs / 100.0).ceil.clamp(1, 20)
    @desktop.exec('xdotool', 'click', '--repeat', steps.to_s, (pixels.negative? ? negative : positive).to_s)
  end

  def insert_text(text)
    raise ArgumentError, 'Use a separate keypress for control characters' if text.match?(/[[:cntrl:]]/)

    @desktop.exec('xdotool', 'type', '--file', '-', input: text)
  end
end
