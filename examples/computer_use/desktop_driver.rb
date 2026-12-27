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
    png = @desktop.exec('ffmpeg', '-loglevel', 'error', '-f', 'x11grab', '-video_size', "#{width}x#{height}",
                        '-i', ':99', '-frames:v', '1', '-f', 'image2pipe', '-vcodec', 'png', 'pipe:1')
    RubyLLM::Attachment.new(StringIO.new(png), filename: 'screen.png')
  end

  def perform(action, **options)
    case [action, options]
    in [:click, { x:, y:, button: :left, count: 1 | 2, keys: [] }] if on_screen?(x, y)
      @desktop.exec('xdotool', 'mousemove', x.to_s, y.to_s, 'click', '--repeat', options[:count].to_s, '1')
    in [:move, { x:, y:, keys: [] }] if on_screen?(x, y)
      @desktop.exec('xdotool', 'mousemove', x.to_s, y.to_s)
    in [:scroll, { x:, y:, delta_x: Integer => dx, delta_y: Integer => dy, keys: [] }] if on_screen?(x, y)
      @desktop.exec('xdotool', 'mousemove', x.to_s, y.to_s)
      wheel(dx, 6, 7)
      wheel(dy, 4, 5)
    in [:type, { text: String => text }] if text.size <= 32
      insert_text(text)
    in [:keypress, { keys: }]
      BrowserKeys.press(keys, repeat: options.fetch(:repeat, 1), address_bar: true) do |names|
        chord = names.map { |key| X11_KEYS.fetch(key, key) }.join('+')
        @desktop.exec('xdotool', 'key', chord)
      end
    in [:wait, { seconds: 0..5 }]
      sleep(options[:seconds])
    else
      super
    end
  end

  private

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
