# Chat Event Handlers

<p class="fs-6 fw-300">Hook into the chat lifecycle with additive callbacks for UI updates, logging, and analytics</p>

After reading this guide, you will know:

* Which lifecycle events you can register handlers for.
* Why callbacks are additive.
* How chat callbacks differ from retry- and cancellation-safe usage instrumentation.
* How to observe tool calls, their progress, and tool results as they happen.
* How to run each tool inside a block, such as a tenant or `Current` attributes.
* How to observe messages as they are queued, join the conversation, or are withdrawn.
* How to observe model fallback attempts.
* When callbacks fire for streaming versus non-streaming requests.

Use callbacks to update a UI, log tool activity, or observe model fallbacks. They use the same `before_` and `after_` naming as Rails callbacks.

To replace files a protocol cannot send, use `convert_unsupported_attachments`. See [Converting Unsupported Attachments](attachments.md#converting-unsupported-attachments) for its return values and how it preserves the original conversation.

## Message Events

```ruby
chat = RubyLLM.chat
chat.before_message { print "Assistant > " }
chat.after_message { |message| puts message.content }

chat.ask "What is metaprogramming in Ruby?"
```

Message callbacks run for assistant responses and tool results, with or without streaming. They are additive: registering a second block keeps the first, along with RubyLLM's own persistence callbacks.

## Tool Events

Show which tools the model calls and what they return:

```ruby
chat.before_tool_call do |call|
  puts "Calling #{call.name} with #{call.arguments}"
end

chat.after_tool_result do |result|
  puts "Tool returned: #{result}"
end
```

A slow tool can report what it is doing before its result arrives:

```ruby
chat.after_tool_progress do |call, progress|
  puts "#{call.name}: #{progress.message}"
end
```

See [Reporting Progress](../tools/tool-execution.md#reporting-progress).

### Wrapping Tool Calls

`around_tool_call` runs each tool inside your block, like a Rails `around_action`. Call `run` where the tool should run:

```ruby
chat.around_tool_call do |call, &run|
  ActsAsTenant.with_tenant(account, &run)
end
```

The block runs in the thread or fiber that runs the tool, so a tenant, `Current` attributes, or fiber-local values you set there reach the tool, also with [concurrent tool execution](../tools/tool-execution.md#concurrent-tool-execution). `run` returns the tool's result, and when your block calls `run` the conversation gets that result whatever the block returns. A block that rescues an error the tool raised gives the model its message.

A block that never calls `run` skips the tool. What it returns becomes the call's result, as if the tool had returned it, so you can answer a call yourself:

```ruby
chat.around_tool_call do |call, &run|
  next { error: "Orders are read-only." } if call.name == "cancel_order"

  run.call
end
```

When the block returns `nil` instead, the model reads `{"error": "The cancel_order call did not run."}`. End a block that skips a call on the result you mean, or on `nil`: the value of a last line such as a logger call would become the result.

Only a tool pauses a call. A `RubyLLM::Task` your block returns reaches the model as text, because the tool's `resume` would have to carry on a task it never started. To pause, call `run` and let the tool return the task.

It runs after `before_tool_call` and before `after_tool_result`. Several blocks nest in the order you registered them, the first outermost. An outer block that answers a call never reaches the inner ones, and an inner block's answer is what `run` returns to the outer one.

## Queue Events

[Queued messages](../advanced/agentic-workflows.md#queueing-messages) wait outside the conversation until the loop takes them. One that joins becomes an ordinary user message, and `after_message` receives it in the loop's thread, before `before_message` runs for the reply that answers it:

```ruby
chat.after_message do |message|
  puts "Joined: #{message.content}" if message.role == :user
end
```

To act at the moment a message joins, or to withdraw it instead, wrap the join with `around_join`. It receives the queued message and `join`. See [Joining Queued Messages](../advanced/agentic-workflows.md#joining-queued-messages).

## Fallback Events

```ruby
chat.before_fallback do |fallback|
  puts "Trying #{fallback.to.id} after #{fallback.from.id} failed"
end

chat.after_fallback do |fallback|
  puts "#{fallback.to.id}: #{fallback.succeeded? ? "succeeded" : "failed"}"
end
```

`before_fallback` runs before each fallback attempt; `after_fallback` runs after it succeeds or fails. Both receive a `RubyLLM::Fallback` with `from`, `to`, `error`, `attempt`, `response`, `fallback_error`, `dropped_parameter`, `streaming?`, and `chunks_yielded?`. With [`drop_unsupported: true`](../advanced/error-handling.md#dropping-unsupported-parameters), a retry of the same model without a parameter it rejected is an attempt too: `from` and `to` are the same model, and `dropped_parameter` names what was left out.

## Usage Events

`after_message` observes transcript changes, including the partial reply a cancelled stream keeps. A cancelled request may produce no message, so use `usage.ruby_llm` for accounting across provider attempts, including retries and cancellations. See [Cost and Usage Tracking](cost-and-usage-tracking.md) and [Instrumentation](../advanced/instrumentation.md).

## Next Steps

* [Chat](../getting-started/chat.md) - the core conversation interface these events fire on.
* [Streaming](streaming.md) - stream chunks as the assistant generates them.
* [Cost and Usage Tracking](cost-and-usage-tracking.md) - observe provider attempts independently from messages.
* [Tools](../getting-started/tools.md) - define the tools whose calls and results these callbacks observe.
* [Error Handling](../advanced/error-handling.md#model-fallbacks) - configure model fallbacks and fallback error handling.
* [Rails Integration](../getting-started/rails.md) - see how persistence callbacks run alongside your own.
