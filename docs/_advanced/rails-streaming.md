---
layout: default
title: Streaming with Hotwire/Turbo
seo:
  title: Stream AI Responses in Rails with Turbo Streams
nav_order: 8
description: Broadcast AI responses token by token to the browser with Turbo Streams and background jobs.
---

# {{ page.title }}

{{ page.description }}
{: .fs-6 .fw-300 }

After reading this guide, you will know:

*   How to show user messages instantly while the AI responds in the background.
*   How to stream assistant responses to the browser with Turbo Streams.
*   How to wire a background job to `complete` and broadcast each chunk.
*   How to accept messages while a reply streams.
*   How to handle out-of-order message delivery from Action Cable.

The default persistence flow is built for real-time UIs. Because RubyLLM creates the assistant message before streaming starts, you get a stable DOM target to append tokens into. This guide assembles a controller, a model, a background job, and views into a complete streaming chat, then covers the ordering quirks of Action Cable.

## Instant User Messages

Show user messages immediately for better UX:

```ruby
# app/controllers/messages_controller.rb
class MessagesController < ApplicationController
  def create
    @chat = Chat.find(params[:chat_id])
    @chat.ask_later(params[:content])
    ChatStreamJob.perform_later(@chat.id)

    respond_to do |format|
      format.turbo_stream { head :ok }
      format.html { redirect_to @chat }
    end
  end
end
```

`ask_later` saves the message at once, so the page can show it while the job answers. While a reply runs, it queues the message instead, so the reply's transcript stays whole. See [Messages Sent During a Reply](#messages-sent-during-a-reply).

## Full Streaming Implementation

Turn on RubyLLM's broadcasting in your RubyLLM initializer. With turbo-rails 2.0 or later and Action Cable loaded, `acts_as_message` then broadcasts a chat's messages with Turbo, so a streaming chat needs a job and a view:

```ruby
# config/initializers/ruby_llm.rb
RubyLLM.configure do |config|
  config.broadcast_messages = true
end

# app/models/chat.rb
class Chat < ApplicationRecord
  acts_as_chat
end

# app/models/message.rb
class Message < ApplicationRecord
  acts_as_message
end

# app/jobs/chat_stream_job.rb
class ChatStreamJob < ApplicationJob
  def perform(chat_id)
    Chat.find(chat_id).complete(&:broadcast)
  end
end
```

Each chunk a persisted chat streams knows its record: `chunk.message` is the assistant message it belongs to, and `chunk.broadcast` appends it to that message on the page. When the run ends, the chat's page refreshes. With broadcasting off, `chunk.broadcast` raises `RubyLLM::ConfigurationError` and says how to turn it on.

```erb
<%# app/views/chats/show.html.erb %>
<% turbo_refreshes_with method: :morph, scroll: :preserve %>
<%= turbo_stream_from @chat %>
<div id="messages">
  <%= render @chat.messages %>
</div>

<%# app/views/messages/_assistant.html.erb %>
<% assistant ||= local_assigns[:message] %>
<div id="<%= dom_id(assistant) %>">
  <div id="<%= dom_id(assistant) %>_stream"><%= assistant.content %></div>
</div>
```

The message broadcasts to the chat record's stream, so the view subscribes with `turbo_stream_from @chat`. Rails renders each message with its partial, chosen by `to_partial_path`: `messages/_user`, `messages/_assistant`, `messages/_tool`, and `messages/_tool_calls`. The [chat UI generator]({% link _advanced/chat-ui.md %}#view-conventions) writes all of them.

A model's `broadcasts:` option overrides the configuration either way. An application that broadcasts some models itself turns RubyLLM's broadcasting off for them:

```ruby
class Message < ApplicationRecord
  acts_as_message broadcasts: false
end
```

## Testing a Streaming Job

A message record builds the chunk a streamed reply would yield, with its record and its position, so a test can stand in for the model:

```ruby
message = chat.messages.create!(role: :assistant, content: "")
chunk = message.chunk("Hello", index: 0)

chunk.message   # => message
chunk.broadcast # appends "Hello" to the message on the chat's page
```

Stub the completion to stream it to your job:

```ruby
agent.stub(:complete, ->(&block) { block.call(message.chunk("Hel", index: 0)) }) do
  ChatResponseJob.perform_now(chat.id)
end
```

## Cancelling a Background Stream

`acts_as_chat` stores cancellation requests on the chat record. A stop button can call `cancel` from the web process while the background job is streaming. The job observes the request, clears it, and raises `RubyLLM::CancelledError`.

A request is for the run holding the chat, or for the run about to answer a message that waits. So a stop pressed after `ask_later` or `queue`, before the job claims the chat, stops that reply, whichever process each runs in. A stale request never cancels a later reply:

* A request that arrives as the job finishes is cleared with its run.
* `cancel` does nothing when no run holds the chat and nothing waits to run, and `cancelled?` stays `false`.
* A user message, a new decision on a tool call, or an answer to a tool's question saved after the request, while no run holds the chat, clears it. That includes a request set by writing the `cancelled` column yourself.
* A run that finds nothing waiting clears a request left on the chat.

These rules rely on the `claim_token` and `claimed_until` columns. Without them, `cancel` always records the request, and one that arrives as the job finishes cancels the next reply.

```ruby
# app/controllers/chats_controller.rb
class ChatsController < ApplicationController
  def cancel
    Chat.find(params[:id]).cancel
    head :no_content
  end
end

# app/jobs/chat_stream_job.rb
class ChatStreamJob < ApplicationJob
  def perform(chat_id)
    chat = Chat.find(chat_id)

    chat.complete(&:broadcast)
  rescue RubyLLM::CancelledError
    # Broadcast cancelled UI state if your app needs it.
  end
end
```

The reply record keeps the text streamed before the cancel, with `finish_reason` set to `cancelled`, so the page shows what the person read and the next question sends it to the model. A reply that streamed no text is removed. See [Cancelling a Stream]({% link _core_features/streaming.md %}#cancelling-a-stream) to remove it yourself.

## Messages Sent During a Reply

A message sent while the job streams a reply goes in the chat's queue: `ask_later` queues it whenever a run holds the chat. The running job takes it at its next step, and it broadcasts like any other message once it joins:

```ruby
# app/controllers/messages_controller.rb
def create
  @chat = Chat.find(params[:chat_id])
  @chat.ask_later(params[:content])
  ChatStreamJob.perform_later(@chat.id)

  redirect_to @chat
end
```

The job you enqueue finds the chat running and returns at once. The running job answers the message before it lets the chat go, so a retry only matters when that job died. Its claim expires within a minute:

```ruby
class ChatStreamJob < ApplicationJob
  def perform(chat_id)
    chat = Chat.find(chat_id)
    chat.complete(&:broadcast)
    retry_job wait: 1.minute if chat.running?
  end
end
```

Render what waits beside the transcript, with a way to take it back:

```erb
<%# app/views/chats/show.html.erb %>
<div id="queued_messages">
  <% @chat.queued_messages.each do |queued| %>
    <div id="queued_message_<%= queued.id %>">
      <%= queued.content %>
      <%= button_to "Cancel", chat_queued_message_path(@chat, queued), method: :delete %>
    </div>
  <% end %>
</div>
```

When a queued message joins, its message saves and the page refreshes, so the queued entry gives way to the message in the transcript. When a stop ends a reply while messages wait in the queue, `complete` goes on with them before it returns, as the next `complete` would, and raises `RubyLLM::CancelledError` only when nothing waits. A stopped turn with nothing queued stays stopped: the next `complete` asks the model nothing. See [Queued Messages]({% link _advanced/rails-persistence.md %}#queued-messages) for the job that runs messages queued with `steer: false`.

## Message Ordering Issues

Action Cable processes messages concurrently, which can cause out-of-order delivery:

#### Solution 1: Numbered Chunks and Page Refreshes

This is what `acts_as_message` and the [generated chat UI]({% link _advanced/chat-ui.md %}#streaming-into-the-page) do. Each chunk is sent once, as a span numbered with `chunk.index` that also names the chunk before it:

```html
<span data-seq="7" data-after="5">Hello</span>
```

A small Stimulus controller that ships with RubyLLM keeps the spans in a hidden source element, holds a chunk that arrives before its message, puts them in order, drops repeats, and shows the text up to the first missing chunk. It renders that text as Markdown with [marked](https://marked.js.org) and sanitizes the result with [DOMPurify](https://github.com/cure53/DOMPurify), at most once per animation frame. It shows images and raw HTML as text, because an image the model was tricked into writing would send chat data to its URL without a click; files the chat returns still appear as attachments.

Every other change, such as a new message or an approval card, broadcasts a page refresh. A refresh fetches the chat again and morphs the page into it, so the order refreshes arrive in cannot matter. The empty assistant message is appended as soon as it is created, so it is on the page before its first chunk. When the reply is saved, the message replaces itself once with the full text. The finished message has no `_stream` element, so a chunk that arrives after the replace finds no target and Turbo drops it. The controller also keeps a refresh from emptying a reply that is still streaming, and keeps a late placeholder from replacing a finished one. Without JavaScript, the page shows the source as plain text.

A page of your own can use the same controller. In an app with an import map, RubyLLM pins it as `ruby_llm/chat_message_controller`, so one line registers it as `chat-message`:

```javascript
// app/javascript/controllers/chat_message_controller.js
export { default } from "ruby_llm/chat_message_controller"
```

Morphing needs `<%= yield :head %>` in your layout. The chat UI generator adds it when your layout lacks it.

#### Solution 2: Client-Side Reordering

Use Stimulus to maintain chronological order:

```javascript
// app/javascript/controllers/message_ordering_controller.js
import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = ["message"]

  connect() {
    this.reorderMessages()
    this.observeNewMessages()
  }

  observeNewMessages() {
    // Watch for new messages being added to the DOM
    const observer = new MutationObserver((mutations) => {
      let shouldReorder = false

      mutations.forEach((mutation) => {
        mutation.addedNodes.forEach((node) => {
          if (node.nodeType === 1 && node.matches('[data-message-ordering-target="message"]')) {
            shouldReorder = true
          }
        })
      })

      if (shouldReorder) {
        // Small delay to ensure all attributes are set
        setTimeout(() => this.reorderMessages(), 10)
      }
    })

    observer.observe(this.element, { childList: true, subtree: true })
    this.observer = observer
  }

  disconnect() {
    if (this.observer) {
      this.observer.disconnect()
    }
  }

  reorderMessages() {
    const messages = Array.from(this.messageTargets)

    // Sort by timestamp (created_at)
    messages.sort((a, b) => {
      const timeA = new Date(a.dataset.createdAt).getTime()
      const timeB = new Date(b.dataset.createdAt).getTime()
      return timeA - timeB
    })

    // Reorder in DOM
    messages.forEach((message) => {
      this.element.appendChild(message)
    })
  }
}
```

Update your views to use the controller:

```erb
<%# app/views/chats/show.html.erb %>
<div id="messages" data-controller="message-ordering">
  <%= render @chat.messages %>
</div>

<%# app/views/messages/_message.html.erb %>
<%= turbo_frame_tag message,
    data: {
      message_ordering_target: "message",
      created_at: message.created_at.iso8601
    } do %>
  <!-- message content -->
<% end %>
```

#### Solution 3: Server-Side Ordering

[AnyCable](https://anycable.io) provides order guarantees at the server level through "sticky concurrency" - ensuring messages from the same stream are processed by the same worker. This eliminates the need for client-side reordering code.

#### Why This Happens

Action Cable uses concurrent processing by design for performance.

For strict ordering requirements, consider:
- Server-sent events (SSE) for unidirectional streaming
- WebSocket libraries with ordered stream support like [Lively](https://github.com/socketry/lively/tree/main/examples/chatbot)
- AnyCable for server-side ordering guarantees

The async Ruby stack (Falcon + async-cable) may improve behavior but doesn't guarantee ordering.
{: .note }

## Next Steps

*   [Generators and App Conventions]({% link _advanced/rails-generators.md %}) - generate a ready-made streaming chat UI with one command.
*   [Persistence with acts_as]({% link _advanced/rails-persistence.md %}) - the persistence flow that makes streaming targets possible.
*   [Streaming]({% link _core_features/streaming.md %}) - the underlying streaming API and chunk format.
*   [Scale with Async]({% link _advanced/async.md %}) - run concurrent streams without blocking threads.
