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
