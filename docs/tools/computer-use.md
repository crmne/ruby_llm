# Computer Use

Let a chat or agent operate an isolated display through a driver you control.

After reading this guide, you will know:

- How to give a model a screenshot and let it request actions.
- How to implement a driver for your own display.
- How to pause for confirmation and verify the outcome.

## Giving a Chat a Display

```ruby
computer = RubyLLM::Computer.new(driver)
chat = RubyLLM.chat(model: "<%= site.models.computer_openai %>", provider: :openai)
              .with_instructions("Stay within the user's task. Verify the result before reporting success.")
              .with_tools(computer)
              .with_tool_options(rounds: 20)

chat.ask("Enter Luna as the pet name and click Save.", with: driver.screenshot)
```

Your application owns the display. RubyLLM translates the model's requests into actions for your driver, runs them in order, and returns the observations to the model. The initial screenshot lets the model see where it starts. RubyLLM reads the display size from `driver.width` and `driver.height`.

## Choosing a Model

To switch models, start a new chat with the same computer:

```ruby
RubyLLM.chat(model: "<%= site.models.computer_anthropic %>", provider: :anthropic).with_tools(computer)
RubyLLM.chat(model: "<%= site.models.computer_gemini %>", provider: :gemini).with_tools(computer)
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
- `MyDriver#url` (optional) returns the current page URL. RubyLLM sends it to Gemini, so omit sensitive query parameters.

### Handling Actions

RubyLLM passes an action symbol and keyword arguments to `perform`. For example, a double click becomes `perform(:click, x: 120, y: 80, button: :left, count: 2, keys: [])` regardless of how the model requested it.

Your driver can handle any of the following actions that the model requests:

- `:click` takes `button:` (`:left`, `:middle`, or `:right`), `count:`, and modifier `keys:`. `:move` takes `keys:`. Both use `x:` and `y:` in pixels. A click without coordinates uses the current pointer.
- `:drag` takes `path:` as an array of `[x, y]` points and `keys:`. `:mouse_down` and `:mouse_up` may include coordinates.
- `:scroll` takes `delta_x:`, `delta_y:`, `keys:` and optional coordinates. Positive values scroll right and down. RubyLLM converts each Anthropic wheel step to 100 pixels.
- `:type` takes `text:`. `:keypress` takes `keys:` and an optional `repeat:`. `:hold_key` takes `keys:` and `seconds:`. `:key_down` and `:key_up` take `key:`. Map key names such as `Return` and `Enter` to your environment.
- `:wait` takes `seconds:`. `:navigate` takes `url:`. `:go_back` and `:go_forward` take no arguments.
- `:zoom` takes `region: [x0, y0, x1, y1]` and returns an image attachment. `:cursor_position` returns `[x, y]`.

## Using an Agent

Pass the display to each instance. Don't share one browser between users.

```ruby
class FormTester < RubyLLM::Agent
  inputs :computer
  model "<%= site.models.computer_openai %>", provider: :openai
  tools { [computer] }
  tool_options rounds: 20
end

FormTester.new(computer: computer).ask("Check the form", with: driver.screenshot)
```

If you resume a Rails chat in another job, reconnect the driver to the same isolated display. The chat records the conversation, not the running browser.

## Approvals and Limits

Run the driver in an isolated environment without personal sessions or credentials. Restrict navigation, downloads and input at the driver boundary.

Treat page content as untrusted. Require approval for consequential actions even if the model doesn't ask for it. To review every call, subclass `RubyLLM::Computer` and declare `requires_approval`.

When a provider requests confirmation, `chat.ask` pauses before the action. Show the person the proposed actions and the provider's explanation from `question.tool_call.arguments`. Only continue after their decision:

```ruby
question = chat.pending_questions.find(&:approval?)
if question && user_confirmed?(question.tool_call)
  chat.approve(question).complete
end
```

Each confirmation applies to one call, including all actions in a batch. A blocked action stops execution. If the person declines, call `chat.decline(question)` and stop the task. OpenAI requires a screenshot as the result and cannot accept a refusal in its place.

`rounds:` limits tool rounds per `complete`, not individual actions. Set your own time and action budgets in the driver. Check the resulting application state before reporting success.