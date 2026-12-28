# frozen_string_literal: true

require 'stringio'
require 'ruby_llm'
require_relative 'base_driver'
require_relative 'browser_keys'

# Captures and controls the browser page through Playwright.
class PlaywrightDriver < BaseDriver
  def initialize(page)
    super()
    @page = page
  end

  def width = viewport.fetch(:width)
  def height = viewport.fetch(:height)
  def url = @page.url

  def screenshot = capture

  def perform(action, **options)
    case [action, options]
    in [:zoom, { region: }]
      capture(clip: zoom_clip(region))
    in [:click | :move | :scroll | :mouse_down | :mouse_up, _]
      pointer_action(action, options) { super }
    in [:type, { text: String => text }] if text.size <= 32
      @page.keyboard.insert_text(text)
    in [:keypress, { keys: }]
      BrowserKeys.press(keys, repeat: options.fetch(:repeat, 1)) { |names| press(names) }
    in [:go_back, {}]
      @page.go_back
    in [:go_forward, {}]
      @page.go_forward
    in [:wait, { seconds: 0..60 }]
      sleep(options[:seconds])
    else
      super
    end
  end

  private

  def zoom_clip(region)
    case region
    in [Integer => left, Integer => top, Integer => right, Integer => bottom] if
      left.between?(0, right - 1) && right <= width && top.between?(0, bottom - 1) && bottom <= height
      { x: left, y: top, width: right - left, height: bottom - top }
    else
      raise ArgumentError, 'Zoom region must be a nonempty rectangle inside the display'
    end
  end

  def capture(**)
    png = @page.screenshot(scale: 'css', **)
    RubyLLM::Attachment.new(StringIO.new(png), filename: 'screen.png')
  end

  def mouse_button(action, options)
    unless options.empty?
      return yield unless (options in { x:, y:, **nil }) && on_screen?(x, y)

      @page.mouse.move(x, y)
    end
    action == :mouse_down ? @page.mouse.down : @page.mouse.up
  end

  def pointer_action(action, options, &)
    return mouse_button(action, options, &) if %i[mouse_down mouse_up].include?(action)
    return yield unless (options in { x:, y:, keys: [] }) && on_screen?(x, y)

    case [action, options]
    in [:click, { button: :left, count: 1 | 2 }]
      @page.mouse.click(x, y, clickCount: options[:count])
    in [:move, _]
      @page.mouse.move(x, y)
    in [:scroll, { delta_x: Integer => dx, delta_y: Integer => dy }]
      @page.mouse.move(x, y)
      @page.mouse.wheel(dx, dy)
    else
      yield
    end
  end

  def press(keys)
    case keys
    in ['Control', 'r'] | ['F5'] then @page.reload
    in ['Control', 'Shift', 'r'] | ['Shift', 'Control', 'r'] | ['Control', 'F5'] then hard_reload
    in ['Alt', 'ArrowLeft'] then @page.go_back
    in ['Alt', 'ArrowRight'] then @page.go_forward
    in ['Control', 'Home'] if RUBY_PLATFORM.include?('darwin') then @page.keyboard.press('Meta+ArrowUp')
    in ['Control', 'End'] if RUBY_PLATFORM.include?('darwin') then @page.keyboard.press('Meta+ArrowDown')
    else @page.keyboard.press(keys.join('+'))
    end
  end

  def hard_reload
    session = @page.context.new_cdp_session(@page)
    @page.expect_navigation(waitUntil: 'load') do
      session.send_message('Page.reload', params: { ignoreCache: true })
    end
  ensure
    session&.detach
  end

  def viewport = @page.viewport_size.transform_keys(&:to_sym)

  def on_screen?(horizontal, vertical)
    horizontal.is_a?(Integer) && horizontal.between?(0, width - 1) &&
      vertical.is_a?(Integer) && vertical.between?(0, height - 1)
  end
end
