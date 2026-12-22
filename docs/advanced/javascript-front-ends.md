# Streaming to JavaScript Front Ends

<p class="fs-6 fw-300">Stream a chat's replies, tool calls, and approvals to a React or other JavaScript front end that speaks the Vercel AI SDK's UI message stream or AG-UI.</p>

After reading this guide, you will know:

*   How to answer the AI SDK's `useChat` from a Rails controller or a Rack app.
*   What a reply carries to the browser, from text to tool calls and usage.
*   Why RubyLLM reads only the newest message the browser sends.
*   How approvals and a tool's questions travel to the browser and back.
*   How to show a saved conversation again when the page reloads.
*   How to serve an AG-UI client, such as CopilotKit, from the same controller.
*   Why tools run on your server, and how one asks the browser for something.

Hotwire is the shortest way to a chat UI in Rails, and the [chat UI generator](chat-ui.md) writes one for you. When your front end is React, Vue, or Svelte, its chat library already knows how to render a streaming conversation. `RubyLLM::UIStream` speaks its protocol, so the chat, its tools, and its records stay in Ruby.

## A Streaming Endpoint

In a Rails controller, `stream_chat` answers the request with the chat's reply:

```ruby
# config/routes.rb
resources :chats do
  resources :messages, only: %i[index create]
end

# app/controllers/messages_controller.rb
class MessagesController < ApplicationController
  def create
    stream_chat ChatAgent.find(params[:chat_id]), format: :ai_sdk
  end
end
```

`format: :ai_sdk` is the UI message stream of the [Vercel AI SDK](https://ai-sdk.dev/docs/ai-sdk-ui/stream-protocol), the one its `useChat` hook reads. `stream_chat` reads what the browser sent, sends the person's message to the chat, and streams the reply as the model writes it. The chat runs while the response streams, after the action returns, and a persisted chat saves the reply as it goes, as it does with [Hotwire](rails-streaming.md).

Find the chat through the person's own records, as you would for any other action. The request names the chat only through your route.

The chat runs after the action returns, so an `around_action` that switches a tenant, shard, or database role has already restored the previous one. Wrap the whole stream instead, so the chat's queries, saves, and tools, and the questions the stream ends with, all run where the action found the chat:

```ruby
def create
  chat = Current.user.chats.find(params[:chat_id])
  stream = RubyLLM::UIStream.new(chat, input: chat_input)
  role = ApplicationRecord.current_role
  shard = ApplicationRecord.current_shard

  response.headers.merge!(stream.headers)
  self.response_body = Enumerator.new do |body|
    ApplicationRecord.connected_to(role:, shard:) { stream.each { |event| body << event } }
  end
end

private

def chat_input
  RubyLLM::UIStream.parse(request.body, format: :ai_sdk)
rescue ArgumentError => e
  raise ActionController::BadRequest, e.message
end
```

Read the role and shard from the class that owns the connection, `ApplicationRecord` in most apps, and switch back through the same class. `RubyLLM::UIStream.parse` raises `ArgumentError` for a body the protocol does not describe, so `chat_input` answers it with a 400, as `stream_chat` does.

## The Front End

On the browser side, point `useChat` at the route:

```tsx
import { useChat } from "@ai-sdk/react"
import { DefaultChatTransport, lastAssistantMessageIsCompleteWithApprovalResponses } from "ai"

export function Chat({ chatId, initialMessages, csrfToken }) {
  const { messages, sendMessage, addToolApprovalResponse, addToolOutput, status } = useChat({
    id: chatId,
    messages: initialMessages,
    transport: new DefaultChatTransport({
      api: `/chats/${chatId}/messages`,
      headers: { "X-CSRF-Token": csrfToken },
      prepareSendMessagesRequest: ({ messages }) => ({ body: { message: messages.at(-1) } }),
    }),
    sendAutomaticallyWhen: lastAssistantMessageIsCompleteWithApprovalResponses,
  })

  // render messages, and call sendMessage({ text }) from your form
}
```

The chat's records are the conversation, so the transport sends only the newest message with `prepareSendMessagesRequest`. Without it, the browser sends every message, and RubyLLM still reads only the last one. Rails checks the CSRF token on a JSON post too: render it with `csrf_meta_tags` and pass it in the header.

## What the Stream Carries

A turn is one assistant message, and each model response in it is a step:

| In RubyLLM | In the stream |
| --- | --- |
| Text as it streams | `text-start`, `text-delta`, `text-end` |
| Thinking as it streams | `reasoning-start`, `reasoning-delta`, `reasoning-end` |
| A tool call | `tool-input-start`, `tool-input-available` |
| Its result | `tool-output-available`, or `tool-output-denied` for a declined call |
| A cited web page | `source-url` |
| A file the reply returns | `file` |
| An approval the chat waits on | `tool-approval-request` |
| A question a tool asks | a `question` tool call, see [Questions](#questions) |
| The reply's end | `finish` with its reason, and the model and token usage as metadata |
| A fallback model taking over | `reset-step`, so the browser drops the text the failed model streamed |

A result can belong to a call from an earlier reply, such as a [background call](../tools/tool-execution.md#running-a-tool-call-in-the-background) that finished since. `useChat` keeps each reply as a message of its own, so the call goes out again just before its result, in a step of its own. When the page reloads, the result shows on the earlier reply, with the call it answers.

The `finish` event's metadata holds the id of the model that answered and the turn's token usage, such as `usage: { inputTokens: 1250, outputTokens: 310 }`. Read it from `message.metadata` in the browser.

## What the Browser Sends

`stream_chat` reads only the newest message the browser sends. A user message becomes the chat's next question, with its text and files. An assistant message carries the person's decisions on what the chat waits on.

Everything before it is left out. The browser's copy of the conversation is not trusted: it could rewrite what the model said, or add tool results nobody ran. The chat's own messages, in your database, are the history the model sees.

Decisions count only for questions the chat still waits on, and the first decision on a question stands. An approval for a call the chat never made, or one already answered, changes nothing, so a page that sends an old answer again, or two tabs that answer at once, are safe. An answer a question can't take, such as a choice it doesn't offer, ends the stream with an `error` event that says why, and none of the request's decisions are recorded.

Files arrive as `data:` URLs, which `useChat` makes from the files a person picks. RubyLLM refuses a file at an address: fetching an address the browser chose would let a request reach your internal network. To attach files that are already uploaded, such as with Active Storage direct uploads, attach them yourself in a block (see [Running the Chat Yourself](#running-the-chat-yourself)).

A body that isn't a conversation raises `ActionController::BadRequest`, which Rails answers with a 400.

## Approvals

A tool declared with `requires_approval` pauses the chat before it runs. The stream ends with a `tool-approval-request` for the call, and the browser renders the tool part in its `approval-requested` state:

```tsx
{part.state === "approval-requested" && (
  <>
    <button onClick={() => addToolApprovalResponse({ id: part.approval.id, approved: true })}>Approve</button>
    <button onClick={() => addToolApprovalResponse({ id: part.approval.id, approved: false, reason: "Not now" })}>Decline</button>
  </>
)}
```

With `sendAutomaticallyWhen: lastAssistantMessageIsCompleteWithApprovalResponses`, the browser posts once every approval in the step is answered. `stream_chat` records each one with `approve` or `decline`, the `reason` becoming the note the model reads, and continues the chat. The tool runs, and its result streams into the same message. See [Requiring Approval](../tools/tool-execution.md#requiring-approval) for the server side.

## Questions

A tool that [asks](../tools/tool-execution.md#asking-from-a-tool) with `ask`, or an MCP server that asks while a call runs, pauses the chat until a person answers. The AI SDK asks people things through client-side tools, so the stream sends the question as a dynamic tool call named `question`. Its input says what to ask:

```json
{
  "message": "Window or aisle?",
  "toolCallId": "call_8f2",
  "toolName": "pick_seat",
  "fields": [{ "name": "answer", "type": "string", "required": true, "choices": ["window", "aisle"] }]
}
```

`fields` describes each value the question takes, as [`Question#fields`](rdoc-ref:RubyLLM::Question) does. A question that asks the person to visit a page has a `url` and no fields. Answer with `addToolOutput`, then send:

```tsx
{part.type === "dynamic-tool" && part.toolName === "question" && part.state === "input-available" && (
  <SeatPicker
    question={part.input}
    onPick={async (seat) => {
      await addToolOutput({ tool: "question", toolCallId: part.toolCallId, output: seat })
      sendMessage()
    }}
    onDecline={async () => {
      await addToolOutput({ tool: "question", toolCallId: part.toolCallId, state: "output-error", errorText: "No preference" })
      sendMessage()
    }}
  />
)}
```

The output is the answer: one value for a question with one field, or an object with a value for each field by name. An `output-error` declines the question, and its `errorText` is the note. RubyLLM checks the answer as `Chat#answer` does, so a value the question can't take ends the stream with an error.

## Reloading a Conversation

`RubyLLM::UIStream.messages` returns a chat's messages as `useChat` keeps them, so a page that reloads shows the conversation where it left off, including an approval or a question that still waits:

```ruby
class MessagesController < ApplicationController
  def index
    render json: RubyLLM::UIStream.messages(ChatAgent.find(params[:chat_id]), format: :ai_sdk)
  end
end
```

Pass the result to `useChat` as `messages`. A turn's assistant messages and tool results become one assistant message, with a step for each model response, the same shape the stream built. A call the person declined comes back in its `output-denied` state. Each message keeps its record's id. Files appear as `data:` URLs.

## Running the Chat Yourself

Give `stream_chat` a block to run the chat yourself. It receives the block each chunk goes to, so it streams a reply nobody asked for, such as a summary when the page opens:

```ruby
stream_chat @chat, format: :ai_sdk do |stream|
  @chat.ask("Summarize this ticket for the agent", &stream)
end
```

To answer the browser's request your own way, build the stream with the input and a block:

```ruby
def create
  @chat = ChatAgent.find(params[:chat_id])
  input = chat_input

  stream = RubyLLM::UIStream.new(@chat, input:) do |chunks|
    input.apply(@chat)
    @chat.with_model(params[:model]) if params[:model]
    if input.message
      @chat.ask(input.message, with: [*input.attachments, *Current.user.uploads], &chunks)
    else
      @chat.complete(&chunks)
    end
  end

  response.headers.merge!(stream.headers)
  self.response_body = stream
end
```

`chat_input` is the method from [A Streaming Endpoint](#a-streaming-endpoint). `RubyLLM::UIStream.parse` returns what the browser sent: `input.message` and `input.attachments` for a new message, and `input.apply(chat)` to record the person's decisions on the chat. A request that only carries decisions has no message, so `complete` carries the chat on. The stream takes `input:` as well as the block, so it knows which calls this page approved and tells it when one of them was declined elsewhere first.

## Without Rails

A `RubyLLM::UIStream` is a Rack body. Return it with its headers from any Rack app:

```ruby
# config.ru
require "ruby_llm"

run lambda { |env|
  chat = load_chat(env)
  input = RubyLLM::UIStream.parse(Rack::Request.new(env).body, format: :ai_sdk)
  stream = RubyLLM::UIStream.new(chat, input:)

  [200, stream.headers, stream]
}
```

`UIStream.new` takes a block as `stream_chat` does. The headers include `cache-control: no-cache`, an `etag` that no other reply has, and `x-accel-buffering: no`, so Rack's ETag middleware and Nginx pass each event on as it is written. Without `input:` or a block, `UIStream.new` raises `ArgumentError`.

## AG-UI

[AG-UI](https://docs.ag-ui.com) is an event protocol for agent front ends, read by CopilotKit and the `@ag-ui/client` library. Stream it with `format: :ag_ui`:

```ruby
class AgentRunsController < ApplicationController
  def create
    stream_chat ChatAgent.find(params[:chat_id]), format: :ag_ui
  end

  def index
    render json: RubyLLM::UIStream.messages(ChatAgent.find(params[:chat_id]), format: :ag_ui)
  end
end
```

```ts
import { HttpAgent } from "@ag-ui/client"

const agent = new HttpAgent({
  url: `/chats/${chatId}/agent_runs`,
  headers: { "X-CSRF-Token": csrfToken },
  initialMessages: await (await fetch(`/chats/${chatId}/agent_runs`)).json(),
})

agent.addMessage({ id: crypto.randomUUID(), role: "user", content: "Refund order 42" })
await agent.runAgent()
```

Each request is a run. It reads the run's last message when it comes from the person, and leaves out the rest of the messages, the client's `tools`, and its `state`, for the reasons in [What the Browser Sends](#what-the-browser-sends). A run streams:

| In RubyLLM | In the stream |
| --- | --- |
| The turn | `RUN_STARTED`, then `RUN_FINISHED` with its `outcome` and token usage |
| Text as it streams | `TEXT_MESSAGE_START`, `TEXT_MESSAGE_CONTENT`, `TEXT_MESSAGE_END` |
| Thinking as it streams | `REASONING_START`, `REASONING_MESSAGE_*`, `REASONING_END` |
| A tool call | `TOOL_CALL_START`, `TOOL_CALL_ARGS`, `TOOL_CALL_END` |
| Its result | `TOOL_CALL_RESULT` |
| Cited web pages | a `CUSTOM` event named `sources`, with each page's `url` and `title` |
| Questions the chat waits on | `MESSAGES_SNAPSHOT`, then `RUN_FINISHED` with an `interrupt` outcome |
| A fallback model taking over | `MESSAGES_SNAPSHOT`, so the browser drops the text the failed model streamed |
| An error | `RUN_ERROR` |
| A cancelled chat | `RUN_FINISHED` with a `cancelled` outcome |

### Interrupts

An approval or a question ends the run with an interrupt for each question the chat waits on. The interrupt's `id` is the question's id. An approval has the reason `tool_call`, the call's `toolCallId`, and a `responseSchema` asking for `approved` and an optional `reason`. Its metadata marks the tool as one the server runs, so the client sends only the decision. A question has the reason `input_required`, its `message`, and the JSON Schema of its fields as `responseSchema`. A question that asks the person to visit a page has its `url` in `metadata`.

The next run resumes them:

```ts
await agent.runAgent({
  resume: agent.pendingInterrupts.map((interrupt) => ({
    interruptId: interrupt.id,
    status: "resolved",
    payload: interrupt.reason === "tool_call" ? { approved: true } : { answer: "aisle" },
  })),
})
```

`{ approved: false, reason: "Not now" }` declines an approval with a note, and `status: "cancelled"` declines any question. A question's payload is an object with a value for each field by name, checked as `Chat#answer` checks it. The run streams the tool's result against the original call, then the rest of the reply.

As the protocol asks, a run must answer every question the chat waits on, and only those, and a run can't send a message while the chat waits. Either ends the run with `RUN_ERROR` and a sentence saying what to do. A run with no new message and no answers announces the questions again, which helps a client that reloaded the page.

## Errors, Stops, and Disconnects

An error during the reply ends the stream with an `error` event, or `RUN_ERROR` in AG-UI, and is raised again, so your error tracking sees it. The event carries the message of a `RubyLLM::Error`, such as a provider's rate limit, and "An error occurred." for any other error, so the browser never shows your app's internals.

A request that arrives while another request or job is answering the same chat ends with an `error` event, or `RUN_ERROR` in AG-UI, asking the person to reload: the run that holds the chat answers, and the reloaded page shows its reply.

A chat cancelled with `cancel` ends the stream with `abort`, or a `cancelled` outcome in AG-UI. When the browser goes away, because the person pressed Stop or closed the tab, RubyLLM cancels the run that streams to it, and no other: the reply keeps the text the person saw, marked `cancelled?`, as [Cancelling a Stream](../core-features/streaming.md#cancelling-a-stream) describes. A tool that is running finishes first.

A reply runs in the request, so it holds a web server thread for as long as it streams. For long agent runs, run the chat in a [background job](durable-agents.md) and stream with Hotwire instead.

## Tools in the Browser

The AI SDK can run a tool in the browser: the server streams a call to a tool it has no code for, and the browser answers with `addToolOutput`. AG-UI clients send tools of their own with each run. RubyLLM runs every tool on your server, and leaves out the tools a client sends. A tool result from the browser is something the person, or anyone with their session, wrote, so it reaches the chat the way other things a person writes do: as an answer to a question.

A tool that needs the browser asks it. This one asks for the person's location, and the browser answers the `question` call with the coordinates:

```ruby
class UserLocation < RubyLLM::Tool
  description "Gets the person's location from their browser"

  def execute
    ask("Share your location?") do
      number :latitude
      number :longitude
    end
  end
end
```

```tsx
if (part.toolName === "question" && part.input.toolName === "user_location") {
  navigator.geolocation.getCurrentPosition(async ({ coords }) => {
    await addToolOutput({ tool: "question", toolCallId: part.toolCallId,
                          output: { latitude: coords.latitude, longitude: coords.longitude } })
    sendMessage()
  })
}
```

RubyLLM checks the answer against the fields, as it checks any answer, and the tool decides what the model sees.

## Next Steps

*   [Streaming with Hotwire/Turbo](rails-streaming.md) streams the same chat with Turbo Streams.
*   [Asking a Person](../tools/tool-execution.md#asking-a-person) covers approvals and questions on the server.
*   [Agents in Background Jobs](durable-agents.md) runs long turns outside the request.
*   [RubyLLM and the Vercel AI SDK](../compare/ai-sdk.md) compares the two frameworks.
*   The [AG-UI interrupts](https://docs.ag-ui.com/concepts/interrupts) page describes resuming a run.
