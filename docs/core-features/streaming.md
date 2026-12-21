# Stream Responses

<p class="fs-6 fw-300">Learn how to display AI responses in real-time as they&#39;re generated</p>

After reading this guide, you will know:

*   How to initiate a streaming chat request.
*   How to process the streamed `Chunk` objects.
*   How the final accumulated message is handled.
*   How to show structured output while it streams.
*   How to integrate streaming with web frameworks like Rails and Sinatra.
*   How streaming interacts with Tools.
*   Performance considerations for streaming.

## Basic Streaming

To stream responses, provide a block to the `ask` method on a `Chat` object.

```ruby
chat = RubyLLM.chat

puts "Assistant:"
chat.ask "Write a short story about an adventurous ruby gem." do |chunk|
  print chunk.content # Print content fragment immediately
end
# => (Output appears incrementally) Once upon a time, in the vast digital...
```

RubyLLM normalizes different provider streaming formats (like Server-Sent Events) into standardized `Chunk` objects.

## Understanding Chunks

Each object yielded to the block is a `RubyLLM::Chunk`, a `RubyLLM::Message` that holds only what arrived in that part of the stream. Most applications read three things:

*   `chunk.content` is the text fragment. It can be `nil` or empty on chunks that carry only metadata or tool calls.
*   `chunk.thinking` is the model's reasoning, when the provider streams it.
*   `chunk.tool_calls` holds the partial or complete calls when the model invokes a [Tool](../getting-started/tools.md). Their arguments may arrive incrementally.

`chunk.index` is the chunk's position within its response, starting at 0. Each response in a loop with tool calls starts again at 0, so to put chunks back in order after they cross a channel that may reorder them, carry your own response identifier along with the index. The [`RubyLLM::Chunk` reference](rdoc-ref:RubyLLM::Chunk) covers every reader, including `role`, `model`, `tokens`, and `finish_reason` with its predicates.

> [!WARNING]
> Do not rely on token counts being present or accurate in every chunk. They are typically finalized only in the last chunk or the final returned message.

## Accumulated Response

`ask` returns the completed message after streaming, including any tool interactions:

```ruby
response = chat.ask "Write a short haiku about programming." do |chunk|
  print chunk.content
end

response.content
response.tokens.output
response.cost.total
response.finish_reason
```

Use the chunks for live display and the returned message for the final text and usage. A stream that delivers text and then closes before the provider's finish event raises `RubyLLM::ConnectionError` instead of returning a partial message, so keep the chunks yourself if you need the text that arrived. A stream with no events raises `RubyLLM::Error`.

## Streaming Structured Output

With a [schema](structured-output.md), the answer streams as JSON text, which isn't useful to show until it is complete. Read `chunk.parsed` instead: the answer so far, parsed as far as it has arrived.

```ruby
class RecipeSchema < Schematist::Schema
  string :title
  array :steps, of: :string
end

chat = RubyLLM.chat.with_schema(RecipeSchema)

chat.ask "A recipe for pancakes" do |chunk|
  next unless (recipe = chunk.parsed)

  puts recipe["steps"]&.last
end
```

Each chunk parses everything streamed up to it. Objects, arrays, and strings that are still open close where the text ends, and a key whose value hasn't started is left out:

```ruby
# streamed so far: {"title": "Fluffy Pancakes", "steps": ["Whisk the fl
chunk.parsed # => {"title" => "Fluffy Pancakes", "steps" => ["Whisk the fl"]}
```

So a field appears once its value starts, and the last string or number can still grow. `chunk.parsed` is `nil` until the answer has a value, and for an answer that is not JSON. Each response in a loop with tool calls starts again from nothing. Read the final answer from the Message `ask` returns. RubyLLM parses the text that streams, so this works the same on every provider. One case differs: OpenAI's Responses API can stream commentary before the final answer in the same response. `chunk.parsed` reads all the text that streamed, so it stays `nil` after such commentary, while the returned Message's `parsed` reads only the final answer.

In Rails, render the partial answer into a view as it grows:

```ruby
chat.with_schema(RecipeSchema).ask(prompt) do |chunk|
  next unless (recipe = chunk.parsed)

  Turbo::StreamsChannel.broadcast_replace_to chat, target: "recipe",
    partial: "recipes/preview", locals: { recipe: }
end
```

## Web Application Integration

Streaming is particularly useful in web applications for providing immediate feedback.

### Rails with Turbo Streams

With Rails persistence installed, generate a streaming chat UI:

```bash
bin/rails generate ruby_llm:chat_ui
```

The generator writes a controller, an Active Job, and Turbo Stream views into your application. [Streaming with Hotwire/Turbo](../advanced/rails-streaming.md) shows the complete implementation, including broadcasting chunks to persisted messages.

### JavaScript Front Ends

A React, Vue, or Svelte front end built with the Vercel AI SDK's `useChat` reads its own stream protocol, and CopilotKit and other AG-UI clients read AG-UI. `stream_chat` in a Rails controller, or `RubyLLM::UIStream` in any Rack app, streams a chat's replies, tool calls, and approvals in either. See [Streaming to JavaScript Front Ends](../advanced/javascript-front-ends.md).

### Sinatra with Server-Sent Events (SSE)

SSE is a natural fit for streaming text responses.

```ruby
require "sinatra"
require "ruby_llm"
# ... configuration ...

get "/stream_chat" do
  content_type "text/event-stream"
  stream(:keep_open) do |out|
    chat = RubyLLM.chat
    begin
      chat.ask(params[:prompt] || "Tell me a fun fact.") do |chunk|
        out << "data: #{chunk.content.to_json}\n\n" if chunk.content
      end
      out << "event: complete\ndata: {}\n\n"
    rescue => e
      out << "event: error\ndata: #{ { error: e.message }.to_json }\n\n"
    ensure
      out.close
    end
  end
end
```

## Cancelling a Stream

Call `cancel` to stop the current in-flight chat operation. You can call it from any thread, and with `acts_as_chat` from any process. Use it rather than `Thread#raise`, which can land anywhere, including inside `ensure` blocks and connection handling, and can't reach another process.

RubyLLM checks for cancellation before model requests, before tool execution, and at every event in a stream. When cancellation is observed, it raises `RubyLLM::CancelledError` and clears the cancellation flag so the chat can be reused. So `cancel` takes effect:

* At the next event, while a reply streams. A stream that only sends keep-alive comments has no event to stop at, so it goes on like a stalled one.
* When the tool returns, while a tool is working. RubyLLM can't safely interrupt Ruby code. An agent or chat the tool runs stops at its own next check. A sandbox run isn't stopped either: it finishes first, or ends at its timeout.
* At `request_timeout`, while a request receives nothing at all. It isn't retried, and the partial reply stays. Set [`stream_idle_timeout`](../reference/configuration-connection.md#stalled-streams) to bound how long a stalled stream can hold a chat without shortening long answers.

With `acts_as_chat`, a request from another process is read at most once a second at those same points.

Tool calls that run concurrently each stop at their next checkpoint. After a stop, the turn stays stopped: `complete` asks the model again only for a new message, so a later job can't resume it. A tool that already returned keeps its result, and every other pending tool call is closed as unfinished, so the next `ask` goes on.

```ruby
chat = RubyLLM.chat

begin
  chat.ask("Write a long report") do |chunk|
    print chunk.content
    chat.cancel if should_stop?
  end
rescue RubyLLM::CancelledError
  puts "Generation cancelled"
end
```

The text streamed before the cancel stays in the conversation as an assistant message, so what the person read is what the model sees next. It is marked `cancelled?`, with the finish reason `:cancelled`, and goes to the model like any other reply. Tool calls the reply had not finished and its partial thinking are left out, and a reply that streamed no text adds nothing. To drop the partial reply instead, remove it after the cancel:

```ruby
chat.messages.pop if chat.messages.last&.cancelled?           # a plain chat
chat.messages.last.destroy if chat.messages.last&.cancelled?  # a Rails chat
```

With `acts_as_chat`, `cancel` records the cancellation in the chat record's `cancelled` column. That lets a controller stop a generation running in a background job:

```ruby
# app/controllers/chats_controller.rb
def cancel
  Chat.find(params[:id]).cancel
  head :no_content
end

# app/jobs/chat_stream_job.rb
def perform(chat_id)
  chat = Chat.find(chat_id)
  chat.complete { |chunk| broadcast(chunk) }
rescue RubyLLM::CancelledError
  # Optionally broadcast a cancelled state.
end
```

## Error Handling During Streaming

Errors (like network issues, rate limits, or provider errors) can occur mid-stream. The `ask` method will raise the appropriate `RubyLLM::Error` subclass after the block execution finishes or is interrupted by the error. A stream that delivers events and then closes before the provider finishes its answer raises `RubyLLM::ConnectionError`, even when the connection closes cleanly, so any [fallbacks](../advanced/error-handling.md#model-fallbacks) you configured take over. The fallback's chunks then reach the same block after the text already shown; check `fallback.chunks_yielded?` in a [`before_fallback` callback](../advanced/error-handling.md#fallback-callbacks) to clear it. A stream that sends no events at all raises `RubyLLM::Error`.

```ruby
begin
  chat = RubyLLM.chat
  puts "Assistant:"
  chat.ask("Generate a very long response...") do |chunk|
    print chunk.content
  end
rescue RubyLLM::Error => e
  puts "\n--- Error during streaming ---"
  puts "Error Type: #{e.class}"
  puts "Message: #{e.message}"
  # Check e.response for more details if needed
end
```

Refer to the [Error Handling Guide](../advanced/error-handling.md) for details on specific error types.

## Streaming with Tools

Your streaming block can keep displaying text while RubyLLM runs tools between model responses. Use a callback to show tool activity:

```ruby
chat = RubyLLM.chat.with_tools(Weather)
chat.before_tool_call { |call| puts "\nCalling #{call.name}..." }

chat.ask "What's the weather in Berlin? Latitude 52.52, longitude 13.40." do |chunk|
  print chunk.content
end
```

`Weather` is defined in the [Tools guide](../getting-started/tools.md#creating-a-tool). Tool-call arguments can arrive in partial chunks, so use callbacks when you need the complete call. See [Chat Event Handlers](chat-callbacks.md).

## Next Steps

*   [Using Tools](../getting-started/tools.md)
*   [Rails Integration](../getting-started/rails.md)
*   [Error Handling](../advanced/error-handling.md)
