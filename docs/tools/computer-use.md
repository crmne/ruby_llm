# Computer Use

Let a chat or agent operate an isolated display through a driver you control.

After reading this guide, you will know:

- How to implement a driver for your own display.

## Giving a Chat a Display

```ruby
computer = RubyLLM::Computer.new(driver)
```

## Writing a Driver

A driver can be any Ruby object that implements `width`, `height`, `screenshot` and `perform(action, **options)`.

Start with the actions your task needs.

```ruby
class MyDriver
  def width
    # For example: 1280
  end

  def height
    # For example: 800
  end

  def screenshot
    # For example: RubyLLM::Attachment.new("screen.png")
  end

  def perform(action, **options)
    case [action, options]
    in [:click, { x: 440...840, y: 360...416, button: :left, count: 1, keys: [] }]
      # Implement the click at options[:x], options[:y] here.
    else
      raise "Action outside the task"
    end
  end
end
```

### Driver Methods

- `MyDriver#width` returns the screenshot width in pixels as a positive integer.
- `MyDriver#height` returns the screenshot height in pixels as a positive integer.
- `MyDriver#screenshot` returns a fresh image of the display as a `RubyLLM::Attachment`.
- `MyDriver#perform(action, **options)` runs the requested action using the screenshot's pixel coordinates. Keep the display size fixed between the screenshot and the action.

### Handling Actions

RubyLLM passes an action symbol and keyword arguments to `perform`. For example, a double click becomes `perform(:click, x: 120, y: 80, button: :left, count: 2, keys: [])` regardless of how the model requested it.

Your driver can handle any of the following actions that the model requests:

- `:click` takes `button:` (`:left`, `:middle`, or `:right`), `count:`, and modifier `keys:`. `:move` takes `keys:`. Both use `x:` and `y:` in pixels. A click without coordinates uses the current pointer.
- `:drag` takes `path:` as an array of `[x, y]` points and `keys:`. `:mouse_down` and `:mouse_up` may include coordinates.
- `:scroll` takes `delta_x:`, `delta_y:`, `keys:` and optional coordinates. Positive values scroll right and down.
- `:type` takes `text:`. `:keypress` takes `keys:` and an optional `repeat:`. `:hold_key` takes `keys:` and `seconds:`. `:key_down` and `:key_up` take `key:`. Map key names such as `Return` and `Enter` to your environment.
- `:wait` takes `seconds:`. `:navigate` takes `url:`. `:go_back` and `:go_forward` take no arguments.
- `:zoom` takes `region: [x0, y0, x1, y1]` and returns an image attachment. `:cursor_position` returns `[x, y]`.
