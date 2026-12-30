# Computer Use

Give a chat or agent access to an isolated display through a driver you control. Implement the driver once and reuse it across providers.

After reading this guide, you will know:

- How to give a model a screenshot and let it request actions.
- When to use a driver or register individual actions as tools.
- How to choose between a browser page and a full desktop.
- How to implement a driver for your own display.
- When to use your own tools alongside the built-in actions.
- How to pause for confirmation and verify the outcome.

## Giving a Chat a Display

```ruby
driver = PlaywrightDriver.new(page)
computer = RubyLLM::Computer.new(driver)
chat = RubyLLM.chat(model: "<%= site.models.computer_openai %>", provider: :openai)
              .with_instructions("Stay within the user's task. Verify the result before reporting success.")
              .with_tools(computer)
              .with_tool_options(rounds: 20)

chat.ask("Enter Luna as the pet name and click Save.", with: driver.screenshot)
```

Your application owns the display. RubyLLM translates the model's requests into actions for your driver, runs them in order, and returns the observations to the model. The initial screenshot lets the model see where it starts. RubyLLM reads the display size from `driver.width` and `driver.height`.

### Choosing Between a Driver and Individual Tools

Use `RubyLLM::Computer` when you want one driver to handle actions from different providers. For example, your driver receives `:click` whether the model requests `click` or `left_click`.

Each chat uses one driver. If you subclass `RubyLLM::Computer`, keep the default name `computer` and leave the namespace unset. Otherwise, `with_tools` raises `ArgumentError`.

If you need separate callbacks or approval rules for each action, register individual tools in the `computer` namespace instead. Each tool receives the arguments the provider sends for that action. See [Native Client Toolsets](provider-tools.md#native-client-toolsets).

### File Store Limitation

You can't use `with_file_store` and `RubyLLM::Computer` in the same chat. Combining them raises `ArgumentError` in either order.

The file store replaces attachments from every tool in the chat with file references. The model needs to see the screenshot itself to decide what to do next, so `RubyLLM::Computer` can't send a file reference in its place.

A future version could let you use the file store only with the tools that need it. For example, suppose you use `RubyLLM::Computer` to compare prices on a website and `GenerateReport` to create a PDF:

```ruby
chat.with_tools(
  RubyLLM::Computer.new(driver),
  GenerateReport.new
).with_file_store(:memory)
```

Instead of raising `ArgumentError`, RubyLLM could store the PDF from `GenerateReport` and send the screenshots from `RubyLLM::Computer` directly to the model.

## Choosing a Model

RubyLLM handles differences in action names, coordinate systems and when to take screenshots. To switch providers, start a new chat with the same computer:

```ruby
RubyLLM.chat(model: "<%= site.models.computer_anthropic %>", provider: :anthropic).with_tools(computer)
RubyLLM.chat(model: "<%= site.models.computer_gemini %>", provider: :gemini).with_tools(computer)
```

## Writing a Driver

A driver can be any Ruby object that implements `width`, `height`, `screenshot` and `perform(action, **options)`. You can also implement `url`. It's optional for RubyLLM, but Gemini may require it for computer use. See the example drivers for how these methods fit together:

- [BaseDriver](https://github.com/crmne/ruby_llm/blob/main/examples/computer_use/base_driver.rb) shows the arguments each action receives and rejects unsupported input.
- [PlaywrightDriver](https://github.com/crmne/ruby_llm/blob/main/examples/computer_use/playwright_driver.rb) captures and controls the page in Chromium, excluding the browser toolbar and permission prompts.
- [DesktopDriver](https://github.com/crmne/ruby_llm/blob/main/examples/computer_use/desktop_driver.rb) captures and controls the entire virtual display in Docker, including browser controls and permission prompts.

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
- `MyDriver#url` (optional) returns the current page URL. Gemini may require it with each action result. Omit sensitive query parameters.

### Handling Actions

RubyLLM passes an action symbol and keyword arguments to `perform`. For example, a double click becomes `perform(:click, x: 120, y: 80, button: :left, count: 2, keys: [])` regardless of how the model requested it.

Your driver can handle any of the following actions that the model requests:

- `:click` takes `button:` (`:left`, `:middle`, or `:right`), `count:`, and modifier `keys:`. `:move` takes `keys:`. Both use `x:` and `y:` in pixels. A click without coordinates uses the current pointer.
- `:drag` takes `path:` as an array of `[x, y]` points and `keys:`. `:mouse_down` and `:mouse_up` may include coordinates.
- `:scroll` takes `delta_x:`, `delta_y:`, `keys:` and optional coordinates. Positive values scroll right and down. RubyLLM converts each Anthropic wheel step to 100 pixels.
- `:type` takes `text:`. `:keypress` takes `keys:` and an optional `repeat:`. `:hold_key` takes `keys:` and `seconds:`. `:key_down` and `:key_up` take `key:`. Map key names such as `Return` and `Enter` to your environment.
- `:wait` takes `seconds:`. `:navigate` takes `url:`. `:go_back` and `:go_forward` take no arguments.
- `:zoom` takes `region: [x0, y0, x1, y1]` and returns an image attachment. `:cursor_position` returns `[x, y]`.

## Combining Computer Use with Custom Tools

Say you want to show users a step-by-step history of what the model did on their behalf. For the form in the first example, you'd want to show which button the model chose. The built-in click action tells your driver where to click, but not whether the model chose Save or Cancel.

When you need more information than a built-in action provides, define your own [tool](../getting-started/tools.md). `ClickElement` asks the model for the button's label alongside its coordinates. Your driver uses the coordinates to click, and your application uses the label to record a step like “Click Save”:

```ruby
class ClickElement < RubyLLM::Tool
  description "Click a visible element at the given screenshot coordinates"
  parameter :element_name, description: "The visible label, such as Save"
  parameter :x, type: :integer, description: "Horizontal position in pixels"
  parameter :y, type: :integer, description: "Vertical position in pixels"
  exclusive

  def initialize(driver, steps:)
    @driver = driver
    @steps = steps
  end

  def execute(element_name:, x:, y:)
    @driver.perform(:click, x:, y:, button: :left, count: 1, keys: [])
    @steps << "Click #{element_name}"
    @driver.screenshot
  end
end
```

Register both tools on the same chat and tell the model when to use each one:

```ruby
steps = []
chat.with_tools(RubyLLM::Computer.new(driver), ClickElement.new(driver, steps: steps))
    .with_instructions("Use click_element for every single left click. Use the computer tool for other actions.",
                       append: true)
```

RubyLLM runs both tools in the same chat loop. The name `click_element` avoids a conflict with Gemini's built-in `click`.

RubyLLM doesn't take a screenshot automatically after a custom tool runs. Here, `execute` returns `@driver.screenshot` so the model can see what changed before deciding what to do next. If the model doesn't need to see the screen, you can return a text result instead.

The instruction guides the model but leaves native clicks available. To require your own tools, omit `RubyLLM::Computer` and register only the tools you allow.

Some providers let you disable individual actions. [Claude](https://platform.claude.com/docs/en/agents-and-tools/tool-use/tool-reference) uses `configs: { left_click: { enabled: false } }` on its computer toolset. [Gemini](https://ai.google.dev/gemini-api/docs/computer-use) uses `excluded_predefined_functions: ["click"]`. These are provider settings, not options on `RubyLLM::Computer`.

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

When a provider requests confirmation, `chat.ask` pauses for an explicit decision even if your `requires_approval?` method would let the call run or your approval resolver would approve it automatically.

Show the person the proposed actions and the provider's explanation from `question.tool_call.arguments`. They can approve the actions as proposed or decline them without running them:

```ruby
question = chat.pending_questions.find(&:approval?)

if question
  if user_confirmed?(question.tool_call)
    chat.approve(question).complete
  else
    chat.decline(question)
  end
end
```

Providers that request confirmation don't document a way to submit changed actions with the original safety acknowledgement. For now, passing `arguments:` to `approve` for a `RubyLLM::Computer` call raises `ArgumentError` and leaves the decision pending.

Each approval applies to one computer call. The same click can select a different button after the screen changes. Passing `remember: true` to `chat.approve` or `question.approve` raises `ArgumentError` and leaves the question pending.

OpenAI can group several actions into a single call, so review the whole batch before approving it. To approve individual actions separately, use [native client tools](provider-tools.md#native-client-toolsets).

A blocked action stops execution. If the person declines, stop the task. OpenAI requires a screenshot as the result and cannot accept a refusal in its place.

`rounds:` limits tool rounds per `complete`, not individual actions. Set your own time and action budgets in the driver. Check the resulting application state before reporting success.