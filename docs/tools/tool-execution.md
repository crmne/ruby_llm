# Controlling Tool Execution

<p class="fs-6 fw-300">Choose tools, require approval, run calls concurrently, and observe their results</p>

After reading this guide, you will know:

* How to control whether the model can call tools and which one.
* How to limit how many tool calls appear in one assistant response.
* How a tool call pauses to ask a person, for an approval or anything else, and carries on with the answer.
* How to run multiple tool calls concurrently for I/O-bound work.
* How to keep a tool that shares state from running alongside others.
* How a tool ends the turn without another model call.
* How to access the executing tool call from inside a tool.
* What happens when a model does not support function calling.
* How to observe tool calls and results with callbacks.
* How to report what a slow tool is doing while it runs.
* How to stop a tool call that takes too long.
* How to cap tool usage and spend to prevent runaway loops.
* How to run tools that take longer than a request, or pause until something happens.

By default RubyLLM lets the model decide when to call tools and runs them sequentially. When you need tighter control, these options let you steer tool choice, parallelism, and observability per chat.

## Tool Call Controls

Use `choice:` to require or select a tool and `calls:` to limit how many calls the model returns in one response:

```ruby
chat.with_tools(Weather, Calculator)
chat.with_tool_options(choice: :required, calls: :one)
```

### Tool Choice

Use `choice` to control whether the model can call tools and which one it can call.

```ruby
# Model decides if a tool is needed
chat.with_tools(Weather, Calculator).with_tool_options(choice: :auto)

# Model must call a tool
chat.with_tools(Weather, Calculator).with_tool_options(choice: :required)

# Disable tool calls
chat.with_tools(Weather, Calculator).with_tool_options(choice: :none)

# Force one specific tool (symbol or class)
chat.with_tools(Weather, Calculator).with_tool_options(choice: :weather)
chat.with_tools(Weather, Calculator).with_tool_options(choice: Weather)
```

After a required or specific tool executes, RubyLLM clears that choice so the model can answer without calling it again.

Disabling tool calls keeps the tools registered on the chat. Set `choice: :auto` to make them available again. Bedrock Converse has no such setting and raises `ArgumentError`:

```ruby
chat.with_tool_options(choice: :none)
chat.ask "Explain what you can answer without calling a tool."
chat.with_tool_options(choice: :auto)
```

### Calls Per Response

Use `calls` to control how many tool calls the model may return in a single assistant response.

```ruby
chat.with_tools(Weather, Calculator).with_tool_options(calls: :many)

chat.with_tools(Weather, Calculator).with_tool_options(calls: :one)
# equivalent:
chat.with_tools(Weather, Calculator).with_tool_options(calls: 1)
```

Without `calls:`, the provider's default applies. OpenAI and Anthropic honor `calls: :one`; Gemini can still return several calls. MiniMax, Moonshot, and Z.ai have no such setting, so `calls: :one` raises `ArgumentError` on them. Multiple calls run sequentially unless you enable [concurrent execution](#concurrent-tool-execution).

A larger number caps the calls RubyLLM runs from one response, whatever the provider sends. See [Limiting Tool Calls](#limiting-tool-calls).

### Clearing Tools and Options

Call `with_tools(nil)` to clear the attached tool list. It leaves the options set with `with_tool_options` in place; pass `nil` options to reset `choice`, `calls`, `concurrency`, `workers`, and `rounds`:

```ruby
chat.with_tools(nil)       # forget the tools, keep the options
chat.with_tool_options(choice: nil, calls: nil, concurrency: nil, workers: nil, rounds: nil) # reset all five
```

## Asking a Person

Some calls need a person before they can go on: a refund someone must approve, a seat only the traveller can choose. The call pauses until they answer. No process waits for them: `ask` and `complete` return, the chat is `waiting?`, and the `complete` after the answer carries the call on.

### Requiring Approval

Some tools should not run without a human decision: issuing refunds, deleting records, sending email. Declare them with `requires_approval`, and the chat asks before the tool runs:

```ruby
class IssueRefund < RubyLLM::Tool
  description "Issues a refund for an order"
  parameter :order_id, description: "The order to refund"
  parameter :amount, type: :integer, description: "Amount in cents, the whole order when left out", required: false
  requires_approval

  def execute(order_id:, amount: nil)
    Refunds.issue!(order_id, amount:)
  end
end

chat = RubyLLM.chat.with_tools(IssueRefund)
chat.ask "Refund order 42"

question = chat.pending_questions.first
question.approval?           # => true
question.tool_call.name      # => "issue_refund"
question.tool_call.arguments # => {"order_id"=>"42"}
```

An approval is a question answered yes or no. Approve it, then continue the loop:

```ruby
question.approve
chat.complete # runs the tool, then lets the model continue
```

A declined call never runs: the model receives a structured result saying the user denied the call, and the conversation continues from there. Give a note, and the model gets it as the call's result instead, so it knows why:

```ruby
question.decline("The order shipped already")
chat.complete # appends the refusal and asks the model to respond
```

The model sees a note as `{"error":"The order shipped already"}`. To give it a result of your own shape, decline with a Hash, and the model gets that Hash as the call's result:

```ruby
question.decline(error: "Denied", reason: "Refunds over $500 need a manager")
```

A declined call stays declined when the chat resumes without its tool, such as after an integration is disconnected: the model still gets the refusal, and the conversation goes on.

When the user approves a call and says "don't ask again", pass `remember: true`:

```ruby
question.approve(remember: true)
chat.complete
```

Later calls to the same tool run without asking for the rest of the chat. Approving a call that already has a result remembers nothing.

Approve each [computer call](computer-use.md#approvals-and-limits) individually. A [code execution](../advanced/code-execution.md) call also needs its own approval when it asks for a [wider sandbox](../advanced/sandboxes.md#asking-for-a-wider-sandbox). In either case, passing `remember: true` raises `ArgumentError` and leaves the question pending.

When the person approves a call but changes what it does, such as a smaller refund, pass the arguments it should run with:

```ruby
question.approve(arguments: question.tool_call.arguments.merge("amount" => 5000))
chat.complete
```

The tool runs with these arguments in place of the model's, and so do the approval resolver, `before_tool_call`, `around_tool_call`, and the `tool_call.ruby_llm` event. `arguments:` replaces the model's arguments as a whole, so start from `tool_call.arguments` to change one. The model's call stays in the conversation as the model made it, and a note after the call's result tells the model which arguments the person approved:

```
The user approved this call with changed arguments: {"amount":5000,"order_id":"42"}
```

A result that is a Hash, such as an error, stays a JSON object, with the note in its `arguments_note` field, or in `approved_arguments_note` when the result has an `arguments_note` of its own. [Search results](../core-features/citations.md) get the note as one more result titled "Approved arguments".

Whether the call needs approval, and what a resolver decides, are worked out from the approved arguments, and checked again on them just before the tool runs. A call that already started, such as one waiting on a question it asked or on an MCP task, keeps its arguments: `arguments:` raises `ArgumentError` for it, and approving it again changes nothing.

Approving a call again without `arguments:`, before it starts, runs the model's arguments. A call that already has a result keeps the arguments it ran with. A [remote tool call](#remote-tool-approval) runs on the provider with the arguments the model gave, so `arguments:` raises `ArgumentError` for it: decline the call with a note instead.

To read decisions from your application, pass a resolver block. It receives the `ToolCall` and returns `true` to execute, `false` to deny, or `nil` while the decision is pending:

```ruby
class DeleteRecord < RubyLLM::Tool
  requires_approval { |tool_call| Approvals.status(tool_call.id) }
end
```

The resolver can run repeatedly while a call waits, including after a job resumes. Make it an idempotent read. If it creates an approval request, use a find-or-create operation.

### Asking from a Tool

A tool can ask the person something itself while it runs. Call `ask` from `execute`:

```ruby
class BookFlight < RubyLLM::Tool
  description "Books a flight"
  parameter :destination, description: "The city to fly to"

  def execute(destination:)
    seat = ask("Window or aisle?", choices: %w[window aisle]) or return "No seat chosen."
    Flights.book!(destination, seat:)
  end
end

chat = RubyLLM.chat.with_tools(BookFlight)
chat.ask "Book me a flight to Lisbon"

question = chat.pending_questions.first
question.message              # => "Window or aisle?"
question.fields.first.choices # => ["window", "aisle"]

question.answer "window"
chat.complete
```

The call pauses on the question. Once the person answers, `complete` runs `execute` again from the top, and this time `ask` returns the answer.

> [!WARNING]
> Code before `ask` runs again when the call resumes, so make it safe to repeat: ask first, then act.

Without options, `ask` takes free text. With `choices:`, it returns the one the person picked, as a String: a choice given as `17` comes back as `"17"`. A block declares several fields, in the same DSL as [`parameters`](tool-parameters.md), and `ask` returns their values by name. `url:` asks the person to visit a page, such as to connect an account, and `ask` returns `true` once they say they did:

```ruby
name = ask("What name should the booking use?")       # => "Ada Lovelace"

passenger = ask("Who is flying?") do
  string :name, description: "As on the passport"
  integer :age, required: false
end
passenger                                              # => {name: "Ada Lovelace", age: 36}

ask("Connect your calendar", url: calendar.authorization_url)
```

When the value to return is not what the person should read, such as a record's id, pass a Hash that gives each value its title. `ask` returns the value, and the question keeps the titles for whatever shows it:

```ruby
card = ask("Which card?", choices: { "17" => "River bank", "42" => "Money bank" }) # => "42"

question.fields.first.choices       # => ["17", "42"]
question.fields.first.choice_titles # => {"17" => "River bank", "42" => "Money bank"}
```

A value whose title is `nil` is shown as itself.

`ask` returns `nil` when the person declines with `question.decline`. A note they give, `question.decline("I'll choose at the gate")`, follows the tool's result to the model, and a Hash follows it as JSON. A call can ask several questions, one after another, and each run asks them in the same order. An answer only ever reaches the question it was given to: if a run asks something else in its place, such as when a condition skips an earlier question or the choices come from data that changed, the call pauses on the new question, and the questions after it are asked again. A page to visit counts as the same question when only its address changed, since a sign-in link is often new on every run. Outside a chat, nothing can pause the call, so `ask` raises `RubyLLM::InputRequiredError`.

[MCP servers](mcp.md#questions-from-servers) ask their questions the same way, and you answer them the same way.

### Answering Questions

`pending_questions` lists every question the chat waits on, approvals included, in the order the model made the calls. Each one has an `id`, and the chat's `answer`, `approve`, and `decline` take the question or its id, which suits a form:

```ruby
chat.pending_questions.each do |question|
  # Show the person what they decide on, with question.id in the form:
  question.message   # => "Window or aisle?", or nil for an approval
  question.fields    # => the values it asks for, with their choices
  question.url       # => a page to visit, or nil
  question.tool_call # => an approval's call, with its name and arguments
end

# Once they decide, from the form they sent:
if params[:decline]
  chat.decline(params[:question_id], params[:note])   # refuses an approval
else
  chat.answer(params[:question_id], params[:answer]) # an approval's form sends no answer
end
chat.complete
```

Answering an approval approves it, and declining one refuses its call. An approval or a page to visit takes no value, and a blank one counts as none. A question with one field takes its value, and one with several takes them by name, as keywords, a Hash, or the parameters a form sends, of which it keeps only the fields it asks for: `question.answer(name: "Ada", age: 36)`. Strings become the integers, numbers, and booleans the fields ask for, the way a form sends them. Text, and each item of a list, loses the spaces around it, so spaces alone count as left out. An answer the question can't take raises `ArgumentError`: a choice it didn't offer, a field it doesn't ask for, a value of the wrong type, or a required field left out. Its message is a whole sentence you can show the person under the form, naming a field by its title or, without one, by its name in words ("Release name needs an answer."). Answering a question again, or after its call finished, changes nothing, so a form sent twice is safe, and when two people answer one approval at once, the first decision stands. `approve` records its decision whatever came before, so use it to change a decline.

Calls that need no answer still run while the others wait. `chat.ask` and `chat.complete` return the assistant message that holds the waiting calls. If you [drive the loop yourself](../advanced/agentic-workflows.md#driving-the-loop-yourself), stop when the chat is waiting: `chat.step until chat.complete? || chat.waiting?`. While `pending_questions` has any, a person must act.

Finish the pending calls before you send the chat another message. Otherwise `chat.ask` raises `RubyLLM::PendingToolCallsError`.

### Remote Tool Approval

Providers can also request approval for a tool running on an MCP server. These requests appear in `chat.pending_questions` as approvals, and their tool call is `remote?`. Use `approve`, `decline`, and `complete` as above; RubyLLM sends the decision to the provider instead of executing a Ruby tool, with a decline's note as its reason. The provider runs the call as the model made it, so a remote call can't be approved with other `arguments:`. See [MCP servers](provider-tools.md#remote-tool-approval) for a working example.

<div id="approval-in-rails"></div>

### Questions in Rails

With `acts_as_chat`, questions and answers persist on tool-call records. One process can ask, another can record the answer, and a third can carry the call on, even after a deploy. `pending_questions` reads the database only, so rendering questions never builds the chat's tools or connects to its MCP servers.

The [chat UI generator](../advanced/chat-ui.md#questions-and-approvals) builds this interface for you: a card for each question, with Approve and Deny buttons for an approval, and the choices, a field, or a form for a question, that records the answer and continues the conversation in a job. To write your own, follow the same pattern. Load the chat through its agent class in the job to restore the tools:

```ruby
class AnswersController < ApplicationController
  def create
    chat = Chat.find(params[:chat_id])
    if params[:decline]
      chat.decline(params[:question_id])
    else
      chat.answer(params[:question_id], params[:answer])
    end
    CompleteJob.perform_later(chat.id)
  end
end

class CompleteJob < ApplicationJob
  def perform(chat_id)
    SupportAgent.find(chat_id).complete
  end
end
```

`answer` takes the parameters a form sends for a question with several fields, and keeps only the fields the question asks for. Authorize who may answer through your application's permissions, as you would any other action.

A double-submitted answer enqueues two jobs, and that is safe: only one process runs a chat at a time, so the second job finds the chat running or the call answered and returns without running it. Declining an approval that is still pending while its call already runs raises `RubyLLM::ToolCallRunningError`, because the tool is already doing its work:

```ruby
class AnswersController < ApplicationController
  rescue_from RubyLLM::ToolCallRunningError do
    redirect_back fallback_location: root_path, alert: "That action is already running."
  end
end
```

A tool call record's `running?` is `true` while a process runs it, so a message's tool calls can show progress:

```erb
<%% message.ruby_llm_tool_calls.each do |tool_call| %>
  <%%= tool_call.name %>: <%%= tool_call.running? ? "Running…" : tool_call.approval %>
<%% end %>
```

Code before `ask` runs again when the person answers, so keep it safe to repeat. A tool execution can also die after its side effect succeeds but before the result is persisted. That call doesn't run again: the model hears it may have partly run. See [Agents in Background Jobs](../advanced/durable-agents.md#what-a-crash-repeats).

[Agents in Background Jobs](../advanced/durable-agents.md) covers jobs, restarts, and cancellation. A call without a result approved with `remember: true` is recorded as `remembered` on its tool call record, so later calls to that tool run without asking in every process. Arguments given to `approve` persist on the record with the decision, so the process that carries the call on runs it with them. Deploy a RubyLLM release with `arguments:` to every process before you approve with it: a process running an earlier release reads the decision but not the arguments, and runs the model's. Permit what the form sends before you pass it: `chat.approve(params[:question_id], arguments: params.require(:arguments).permit(:order_id, :amount).to_h)`.

## Concurrent Tool Execution

When a model returns multiple tool calls in one response, RubyLLM executes them sequentially by default. For I/O-bound tools, opt in to concurrent execution:

```ruby
chat.with_tools(Weather, StockPrice, Currency).with_tool_options(concurrency: true)
```

`concurrency: true` uses Ruby threads and requires no extra dependencies. You can also choose a mode explicitly:

```ruby
chat.with_tools(Weather, StockPrice, Currency).with_tool_options(concurrency: :threads)
chat.with_tools(Weather, StockPrice, Currency).with_tool_options(concurrency: :fibers)
```

The `:fibers` mode uses the optional `async` gem:

```ruby
gem "async", ">= 2.0"
```

Enable concurrent tool execution globally:

```ruby
RubyLLM.configure do |config|
  config.tool_concurrency = true
end
```

Use `:threads`, `:fibers`, `true`, or `false`.

Override it per chat when needed:

```ruby
chat.with_tool_options(concurrency: false)
```

Rails chat records use the same settings.

With concurrency enabled, tool results are added back to the conversation as each tool finishes. RubyLLM waits
for all tool results before asking the model for the next response.

### Limiting How Many Calls Run at Once

Every call in a response starts at once. When the tools reach a rate-limited API, or each call is heavy, give the response a fixed number of workers:

```ruby
chat.with_tool_options(concurrency: :threads, workers: 4)
```

Every call still runs and returns its result, four at a time, and only four threads or fibers exist. `workers: nil` removes the limit. To skip the calls past a limit instead, see [`calls:`](#limiting-tool-calls).

The limit covers one response of one chat. To share a limit between chats, such as one API quota for the whole application, take a slot in [`around_tool_call`](../core-features/chat-callbacks.md#wrapping-tool-calls), which runs in the thread or fiber that runs the call:

```ruby
SLOTS = Thread::Queue.new
4.times { SLOTS << true }

chat.with_tool_options(concurrency: :threads).around_tool_call do |_call, &run|
  slot = SLOTS.pop
  begin
    run.call
  ensure
    SLOTS << slot
  end
end
```

### Exclusive Tools

Some tools share state that can't take two calls at once, such as a browser page: two clicks in the same round race each other. Declare them `exclusive`:

```ruby
class BrowserClick < RubyLLM::Tool
  description "Clicks an element on the open page"
  parameter :selector, description: "CSS selector"

  exclusive

  def execute(selector:)
    Browser.page.click(selector)
  end
end
```

An exclusive call waits for the calls before it to finish, runs by itself, and the calls after it wait for it. The other tools still run in parallel. When the model asks for two searches, a click, and another search, the two searches run together, then the click, then the last search. Results reach the conversation as they do without `exclusive`.

The order holds across pauses too. When an exclusive call waits for an approval or returns a task, the calls after it stay pending, and run on the `complete` that finishes it. This applies with or without concurrency.

In Rails, a tool call on another thread, or on another fiber when `config.active_support.isolation_level` is `:fiber`, runs as its own unit of work, as Rails expects of any work on another thread. It checks out its own database connection and doesn't see the caller's `Current` attributes. Give the tool what it needs when you create it:

```ruby
class SearchDocuments < RubyLLM::Tool
  description "Searches the account's documents"
  parameter :query, description: "Search query"

  def initialize(account:)
    @account = account
  end

  def execute(query:)
    @account.documents.search(query).map(&:title)
  end
end

chat.with_tools(SearchDocuments.new(account: Current.account)).with_tool_options(concurrency: :fibers)
```

Or set the state the tools need around each call, in the thread or fiber that runs it, with [`around_tool_call`](../core-features/chat-callbacks.md#wrapping-tool-calls):

```ruby
account = Current.account
chat.around_tool_call { |_call, &run| Current.set(account:, &run) }
```

## Ending the Turn

Some tools say the last word. A triage turn exists to file the ticket, and once the tool has filed it, asking the model to respond only buys an extra call and a "Done!" nobody reads. Call `halt` to end the turn with the tool's result:

```ruby
class FileTicket < RubyLLM::Tool
  description "Files the ticket under a category"
  parameter :category, description: "bug, billing, or question"

  def initialize(ticket)
    @ticket = ticket
  end

  def execute(category:)
    @ticket.update!(category:)
    halt "Filed as #{category}"
  end
end

response = chat.ask "Triage this ticket: #{ticket.body}"
response.halted? # => true
response.content # => "Filed as bug"
```

`halt` stops `execute` where you call it, and its argument is the call's result, which reaches the conversation like any other. The other calls of the round still run, then the turn ends: `ask` returns the halted tool result, and `complete?` is `true`. The next `ask` starts a new turn and sends the whole conversation, the halted result included. A tool result that halted has the finish reason `:halted`, which a Rails chat saves, so a reloaded chat knows the turn is over.

## Accessing the Current Tool Call

A tool sometimes needs to know which invocation triggered it, for example to attribute an audit log entry or an outbound API call to the exact tool call. Declare an optional `tool_call:` keyword on `execute` and RubyLLM fills it with the executing `ToolCall`:

```ruby
class SearchTool < RubyLLM::Tool
  description "Searches the knowledge base"
  parameter :query, description: "Search query"

  def execute(query:, tool_call: nil)
    AuditLog.create!(tool_call_id: tool_call&.id, tool_name: tool_call&.name)
    KnowledgeBase.search(query)
  end
end
```

`tool_call:` is reserved for RubyLLM and is not shown to the model. It also works during concurrent execution.

`tool_call.id` identifies one invocation. Use it to match callbacks, approvals and results. It stays the same when you reload a persisted chat or resume a pending call. If a provider reuses an ID in a later response, RubyLLM gives the new invocation its own ID and approval decision automatically.

RubyLLM stores the provider's original identifier separately as `provider_call_id` when serializing or persisting the call. It uses that identifier when sending the result back to the provider.

## Model Compatibility

RubyLLM will attempt to use tools with any model. If the model doesn't support function calling, the provider will return an appropriate error when you call `ask`.

## Monitoring Tool Calls with Callbacks

You can monitor tool execution using additive callbacks to track when tools are called and what they return.

```ruby
chat = RubyLLM.chat(model: "<%= site.models.openai_tools %>")
      .with_tools(Weather)
      .before_tool_call do |tool_call|
        puts "Calling tool: #{tool_call.name}"
        puts "Arguments: #{tool_call.arguments}"
      end
      .after_tool_result do |result|
        puts "Tool returned: #{result}"
      end

response = chat.ask "What's the weather in Paris?"
# Output:
# Calling tool: weather
# Arguments: {"latitude": "48.8566", "longitude": "2.3522"}
# Tool returned: {"temperature": 15, "conditions": "Partly cloudy"}
```

## Reporting Progress

A tool that downloads a large file, reads a scanned document, or pages through search results can take a while. Call `progress` from `execute` to say what it is doing:

```ruby
class ReadReport < RubyLLM::Tool
  description "Reads a scanned report"
  parameter :url, description: "Report URL"

  def execute(url:)
    progress "Downloading #{File.basename(url)}"
    pages = Scanner.pages(url)

    pages.each_with_index.map do |page, index|
      progress "Reading page #{index + 1} of #{pages.size}", value: index + 1, total: pages.size
      page.text
    end.join("\n")
  end
end
```

`after_tool_progress` receives the tool call and a `RubyLLM::Progress` for each report:

```ruby
chat.with_tools(ReadReport).after_tool_progress do |tool_call, progress|
  puts "#{tool_call.name}: #{progress.message}"
end
```

`progress.value` and `progress.total` are set when the tool counts its work, and `progress.fraction` gives the share done. Tools from [MCP servers](mcp.md#progress-and-cancellation) report the server's progress through the same callback.

The callback runs in the thread or fiber that reports, before the tool's result. That includes threads and fibers the tool starts itself, such as a batch of downloads. With concurrent tool execution, callbacks for different tool calls can run at the same time, so keep shared state thread-safe. Tools can report as often as they like; throttle in the callback if you forward reports to a UI. Outside a chat, `progress` does nothing.

### Limiting Tool Calls

Some models, small ones especially, call the same tool over and over and never answer. Stop that loop with `rounds:`:

```ruby
chat = RubyLLM.chat(model: "<%= site.models.openai_tools %>")
              .with_tools(Weather)
              .with_tool_options(rounds: 25)

begin
  chat.ask "Check weather for every major city..."
rescue RubyLLM::ToolRoundLimitError
  chat.complete if keep_going?
end
```

The limit is off by default, and `rounds: nil` removes it. A round is one model response that asks for tools, however many calls it holds. Set the limit per chat or with the `tool_options` macro on an [agent](../getting-started/agents.md).

`complete` raises `RubyLLM::ToolRoundLimitError` once the last round's results are saved, before asking the model again, so no tool call is left unanswered, and the model does not get to reply to that last round. The transcript stays valid. Call `complete` again and it continues with a fresh count, which is how an app offers a "Keep going" button. A pause for [an approval](#requiring-approval), a question, or [a task](#pausing-a-tool-call) starts the count again too. `step` is not limited, since you count those moves yourself.

On a persisted chat, the error leaves the saved transcript as it is and releases the run's claim, so the chat is neither `running?` nor in `Chat.interrupted`. The error is not a `RubyLLM::Error`, so `retry_on RubyLLM::Error` does not run the job again for it. Each `complete` counts from zero, so a job that calls it on a schedule gets a full set of rounds each time. Handle the error instead:

```ruby
class ChatResponseJob < ApplicationJob
  discard_on RubyLLM::ToolRoundLimitError

  def perform(chat_id)
    ChatAgent.find(chat_id).complete
  end
end
```

A model can also ask for hundreds of calls in a single response. Cap them with `calls:`:

```ruby
chat = RubyLLM.chat(model: "<%= site.models.openai_tools %>")
              .with_tools(Weather)
              .with_tool_options(rounds: 25, calls: 50)
```

The first 50 calls of a response run as usual, approvals included. Each call after them, in the response's order, gets a result straight away instead of running:

```json
{"error": "This call didn't run: too many tool calls in one answer (50 at most). Continue step by step, a few calls at a time."}
```

Those calls never run and never ask for approval, so a person sees no question for them, and no denial is recorded. The model reads a result for every call it made and goes on with the turn, usually with fewer calls at a time. A persisted chat saves those results like any other tool result. Calls the provider runs itself, such as a hosted MCP server's, don't count.

The cap is off by default, and `calls: nil` removes it. It applies to each response on its own, and `calls: :one` and `calls: :many` replace it, as it replaces them. Each capped response emits a `tool_calls_capped.ruby_llm` event with how many calls the model asked for, the cap, and how many calls got the error result. See [Instrumentation Events](../reference/instrumentation-events.md#tool-call-cap-events).

### Limiting Spend

A loop that runs on an expensive model costs money before it hits a round limit. Cap what a turn may spend with `cost:`, in US dollars:

```ruby
chat = RubyLLM.chat(model: "<%= site.models.openai_tools %>")
              .with_tools(Weather)
              .with_tool_options(cost: 0.50)

begin
  chat.ask "Check weather for every major city..."
rescue RubyLLM::CostLimitError
  chat.complete if keep_going?
end
```

The turn's cost is what `chat.cost` counts for it: every request to the provider since `complete` started, including retries, failed attempts the provider billed, [fallbacks](../advanced/error-handling.md#model-fallbacks), and [compaction](../core-features/chat-request-control.md) summaries. Before each request after the first, `complete` adds them up, and once they reach the limit it raises `RubyLLM::CostLimitError` instead of asking the model again. As with `rounds:`, every tool call has its result, the transcript stays valid, and another `complete` continues with a fresh count. A pause for a person starts the count again too, and `step` is not limited.

The limit is checked between requests, so the request that crosses it still finishes, and a turn can spend more than the limit by the cost of one request. A model's final answer is never cut off. A compaction summary that is due after an answer that reached the limit waits for the next `complete`. The cap is off by default, and `cost: nil` removes it. Set it per chat or with the `tool_options` macro on an [agent](../getting-started/agents.md). A [subagent](../getting-started/agents.md) runs its own chat, so give it its own limit.

When a request's cost is unknown, because the model registry has no price for its model, RubyLLM can't tell how much the turn spent, so `complete` raises `RubyLLM::CostLimitError` before the next request rather than counting it as free. Give the model a price with [`config.price`](../core-features/cost-and-usage-tracking.md#setting-your-own-prices), or leave the limit off for that chat.

A failed attempt is different. When a request fails before the provider reports any usage, such as one that timed out, its cost stays `nil` in `chat.cost` and the limit leaves it out of the sum, so a retry or a [fallback](../advanced/error-handling.md#model-fallbacks) still runs. A failed attempt the provider billed counts like any other request. The turn can then spend more than the limit by whatever the provider charged for the attempts it never reported.

On a persisted chat, the error behaves like `RubyLLM::ToolRoundLimitError`: the saved transcript stays as it is, the run's claim is released, and `retry_on RubyLLM::Error` doesn't run the job again. Only the current `complete` counts, never what the chat spent before. For a budget across turns, such as a daily limit per customer, sum the [usage ledger](../core-features/cost-and-usage-tracking.md#the-usage-ledger) before you call `complete`.

When you need your own budget, such as counting only the calls that failed, drive the loop yourself:

```ruby
chat = RubyLLM.chat(model: "<%= site.models.openai_tools %>")
              .with_tools(Weather)
              .ask_later("Check weather for every major city...")

10.times do
  chat.step
  break if chat.complete?
end
```

When the budget runs out the transcript is still valid, and calling `step` again resumes where it stopped. See [Driving the Loop Yourself](../advanced/agentic-workflows.md#driving-the-loop-yourself).

### Stopping Repeated Calls

A model that is stuck often makes the same call again and again and gets the same result each time. `rounds:` ends that turn with an error. To let the model recover instead, stop running the call and tell it why. Remember each call's results in [`around_tool_call`](../core-features/chat-callbacks.md#wrapping-tool-calls), and answer the repeat yourself:

```ruby
seen = Hash.new { |hash, key| hash[key] = [] }

chat.around_tool_call do |tool_call, &run|
  results = seen[[tool_call.namespace, tool_call.name, tool_call.arguments]]
  if results.size >= 2 && results.last(2).uniq.one?
    next { error: "This call didn't run: #{tool_call.name} returned the same result the last 2 times. " \
                  "Use that result, change the arguments, or answer." }
  end

  result = run.call
  result = result.content if result.is_a?(RubyLLM::MCP::Result)
  results << result if result.is_a?(String) || result.is_a?(Hash)
end
```

The first two calls with the same arguments run as usual. When both return the same result, the third does not run, and the model reads what the block returned in its place:

```json
{"error": "This call didn't run: search_docs returned the same result the last 2 times. Use that result, change the arguments, or answer."}
```

A call with other arguments runs, and so does one whose result differs from the one before. The block covers every tool the chat runs, including the ones from an [MCP server](mcp.md), whose results it compares by their `content`. It remembers only String and Hash results. A call that pauses for a question or a task, and one that returns attachments, leaves nothing to compare, so it always runs.

Leave out the tools the model is meant to call again with the same arguments, such as one that polls a job's status. Two polls that both return `"working"` would stop the third, and the model would never see the job finish:

```ruby
next run.call if tool_call.name == "job_status"
```

With [concurrent tool execution](#concurrent-tool-execution), identical calls in one response can start before any of them has a result to remember, and then they all run. The block stops the repeat in a later response.

The Hash belongs to the block, so it lives as long as the chat object you registered the block on. A chat you build for each request or job, as `ChatAgent.find(chat_id).complete` does, starts with an empty memory, and a chat object you keep across turns remembers earlier turns. A copy made with `dup` shares the block and its Hash with the original. On an [agent](../getting-started/agents.md#callbacks), register a method with the `around_tool_call` macro and keep the Hash in an instance variable, which gives each agent instance its own.

Keep `rounds:` set as well. It bounds every loop, including one where the model changes an argument each time, and on its own it is enough when ending the turn with an error is an acceptable outcome.

## Timing Out a Tool Call

A tool that waits on a slow service holds up the whole turn. Give it a deadline with `timeout`, in seconds:

```ruby
class Weather < RubyLLM::Tool
  description "Gets current weather for a location"
  timeout 10

  def execute(latitude:, longitude:)
    # ...
  end
end
```

A call that runs longer is stopped, and the model gets a result it can act on, such as telling the user or trying another tool:

```json
{"error": "The weather call ran past its 10-second timeout and was stopped. The call may have partly run, so check before trying it again."}
```

The turn goes on, and a persisted chat saves that result like any other. To answer in your own words, or to report the timeout, add a [`rescue_from`](../advanced/error-handling.md#handling-errors-within-tools) handler for `RubyLLM::ToolTimeoutError`. Its return value becomes the result. A handler for `StandardError` catches timeouts too.

Set a deadline for every tool of a chat, such as the tools of an [MCP server](mcp.md), with `with_tool_options(timeout:)`, or with the `tool_options` macro on an [agent](../getting-started/agents.md):

```ruby
chat = RubyLLM.chat.with_tools(Weather, Search).with_tool_options(timeout: 30)
```

A tool's own `timeout` takes precedence, and `timeout false` lets a tool run without one. `timeout: nil` removes the chat's. Both are off by default.

The deadline covers running the call. Checking on an [MCP task](mcp.md) the server already accepted is not timed, so a slow check leaves the task paused for the next `complete`. A [subagent](../getting-started/agents.md#subagents) called from a timed tool stops with it, along with the tool calls it is running. A [code run](../advanced/code-execution.md) stopped in a file store's folder has still changed files there, so your [`after_file_write`](../core-features/file-stores.md#following-writes) callbacks receive them before the timeout result. They are not timed, so keep them quick.

A timeout stops the call with the error [cancelling the chat](../core-features/streaming.md#cancelling-a-stream) raises, so RubyLLM's own work inside the call cleans up as it does then: an MCP call tells its server to stop. The tool's `ensure` blocks run. Unlike `cancel`, which waits for a tool to return, a timeout interrupts the tool, so declare one only on tools that are safe to interrupt. RubyLLM uses Ruby's `Timeout`, and where the call stops depends on how it runs:

* Under a fiber scheduler, as with `concurrency: :fibers` or in an Async app, the call stops the next time its fiber waits, such as on a socket or a `sleep`. Code between waits always finishes.
* On a thread, sequentially or with `concurrency: :threads`, the call stops wherever its thread is, as with any `Timeout`. RubyLLM holds it back in the few places its own code must not stop, such as an MCP client sending a message, but your code can stop between any two lines. Keep the work of a timed tool safe to interrupt: put cleanup in `ensure`, prefer a client's own timeouts, such as Faraday's, for its requests, and make writes idempotent.

The timeout arrives as a `RubyLLM::CancelledError`, as cancellation does, so a tool that rescues `StandardError` itself gets it there, and its own answer becomes the result. Keep the deadline below [`config.max_run_time`](#long-running-tools) on a persisted chat, and for work that takes longer than a request, [pause the call](#pausing-a-tool-call) instead.

## Long-Running Tools

A persisted chat claims each tool call while it runs, so no other process runs it at the same time. The process running the tool keeps renewing the claim for up to `config.max_run_time`, ten minutes by default. If the process dies, its claim expires within a minute, and another process answers the call as interrupted, so the model hears it may have partly run.

A call that runs longer than `config.max_run_time` counts as crashed, and another process may answer it as interrupted while it still runs, so set `config.max_run_time` above your slowest tool. Tools that [pause their call](#pausing-a-tool-call), like MCP operations that run as [tasks](mcp.md#tasks), release their claim instead, so work that takes longer can run on its own. A tool that [runs in the background](#running-a-tool-call-in-the-background) releases it too, and the model keeps working meanwhile. See [One Process at a Time](../advanced/durable-agents.md#one-process-at-a-time) for how claims work.

## Pausing a Tool Call

Some calls can't finish while the chat waits. A contract sent for signature may wait days for a person to sign it. Return a `RubyLLM::Task` from `execute`, and the chat pauses the call the way it pauses for [an approval](#requiring-approval), so no process waits for it. Then implement `resume`, which carries the call on:

```ruby
class RequestSignature < RubyLLM::Tool
  description "Sends a contract for signature and reports when it is signed"

  def execute(contract_id:, tool_call:)
    envelope = Signatures.find_or_send(Contract.find(contract_id), key: tool_call.id)
    RubyLLM::Task.new(status: :input_required, status_message: "Waiting for the signature",
                      data: { "envelope_id" => envelope.id })
  end

  def resume(task, contract_id:)
    envelope = Signatures.find(task.data["envelope_id"])
    envelope.signed? ? "Signed on #{envelope.signed_on}" : task
  end
end
```

A tool can also call `ask` from `resume`. When the person answers, RubyLLM runs `resume` again with the same task. Keep code before `ask` in `resume` safe to repeat. If `resume` returns a task again, the next poll starts with fresh questions.

`ask` and `complete` return while the call waits. The chat is `waiting?`, and `pending_tasks` returns the tasks:

```ruby
chat = RubyLLM.chat.with_tools(RequestSignature)
chat.ask "Send contract 42 for signature"

chat.waiting?                      # => true
task = chat.pending_tasks.first
task.status_message                # => "Waiting for the signature"
task.input_required?               # => true
```

Each `complete` calls `resume` once for every paused call, with the task and the call's arguments. Return the call's result to finish it, or a task to keep it paused. Once every call has a result, the model carries on.

A task's `status` is `:working` while the work runs on its own, so you check again after its `poll_interval`, and `:input_required` while it waits on a person, so nothing changes until they act. Call `complete` after they do, such as from the controller that records their decision.

If the process dies before the task is saved, the call doesn't run again and the model hears it may have partly run, so `execute` keys the request on `tool_call.id`, which lets a later call find the job instead of starting a second one. `data` is what `resume` needs, as a Hash that serializes to JSON. In Rails, the task persists on its tool call, so one process can pause the chat and another can resume it, even after a deploy. To rebuild a task as your own subclass of `RubyLLM::Task`, override `task(state, tool_call:)` on the tool and return `YourTask.load(state, tool_call:)`. A subclass can override `refresh` to check on its work and `cancel` to stop it; cancelling the chat calls `cancel` on every task it waits on and drops the paused calls.

MCP tools pause the same way when a server runs a call as a [task](mcp.md#tasks). A [subagent that waits for a person](../getting-started/agents.md#subagents-that-wait-for-a-person) pauses its call on a task like this one, holding the ID of the subagent's chat.

## Running a Tool Call in the Background

A paused call stops the whole conversation. A test run that takes five minutes shouldn't keep the model from answering the person's next question. Declare the tool with `background`, and the model keeps working while the call runs:

```ruby
class RunTests < RubyLLM::Tool
  background
  description "Runs the test suite. A run takes minutes."

  def execute(tool_call:)
    build = CI.find_or_start(key: tool_call.id)
    RubyLLM::Task.new(status_message: "Build #{build.id} started. The tests are still running.",
                      data: { "build_id" => build.id })
  end

  def resume(task, **)
    build = CI.find(task.data["build_id"])
    build.finished? ? build.summary : task
  end
end
```

`execute` returns a `RubyLLM::Task`, as for a [paused call](#pausing-a-tool-call). The model reads the task's `status_message` as the call's first result, so say that the work is running and name what identifies it. Then the model goes on: it can call other tools, answer the person, or wait. A tool that returns its result right away answers as usual.

```ruby
chat = RubyLLM.chat(model: "<%= site.models.anthropic_current %>").with_tools(RunTests)
chat.ask "Run the tests, and meanwhile explain what a flaky test is"
# => the model answers while the build runs

chat.waiting?                           # => true
chat.pending_tasks.first.status_message # => "Build 12 started. The tests are still running."
```

Every round of the conversation, and every `complete`, calls `resume` once for each call that is still running. Once `resume` returns a result, the model gets it in its next request and carries on. When the model has nothing to do until a result arrives, it calls a `wait` tool that RubyLLM adds for it, so give none of your own tools that name, and the chat waits on the call's task as for a paused call, without holding a process. A message from the person ends that wait, so the model can answer it while the work runs. The first result, which says the call is running, stays in the conversation, and `background?` is `true` on it:

```ruby
chat.messages.select(&:tool_result?).map(&:background?) # => [true, false]
```

Both results reach `after_tool_result` and `after_message`. Read `background?` on the message to tell them apart: it stays `true` on the first result after the call finishes, and its finish reason is `:background`. Read `pending_tasks` to see which calls are still running. A `resume` that calls `ask` waits for the answer as a paused call does: the question is in `pending_questions`, and the `complete` after the answer carries the call on.

The call's task persists on its tool call, as for a paused call, so in Rails one process can start the work and another can deliver its result. Check on the chat after the task's `poll_interval`, the way you would for a paused call:

```ruby
class ResumeChatJob < ApplicationJob
  def perform(chat_id)
    chat = SupportAgent.find(chat_id)
    chat.complete
    ResumeChatJob.set(wait: 30.seconds).perform_later(chat_id) if chat.pending_tasks.any?
  end
end
```

Running in the background takes an API that accepts a call's result after the model has gone on: OpenAI's Responses API and Anthropic's Messages API, on Anthropic, Bedrock, and Vertex AI. They take it on their newer models only and reject a request that uses it on another. On every other provider, a background tool's task pauses the conversation like any other. When a conversation moves to such a provider, the model reads each finished call with its final result.

## Next Steps

*   [Tool Parameters](tool-parameters.md) - Declare flat arguments, structured schemas, and provider-specific metadata.
*   [Tools](../getting-started/tools.md) - The execution flow, error handling, and security overview.
*   [Agentic Workflows](../advanced/agentic-workflows.md#driving-the-loop-yourself) - Drive the tool loop yourself for full control.
*   [Chat Event Handlers](../core-features/chat-callbacks.md) - Other lifecycle callbacks on a chat.
