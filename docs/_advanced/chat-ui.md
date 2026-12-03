---
layout: default
title: The Generated Chat UI
nav_order: 10
description: How the generated chat UI sends, streams, stops, and resumes replies, and how to change its agent and views.
---

# {{ page.title }}

{{ page.description }}
{: .fs-6 .fw-300 }

After reading this guide, you will know:

*   How the chat UI saves a message and answers it in a background job.
*   How replies stream into the page, and how to set up its JavaScript.
*   What happens when a person stops a reply, a reply fails, or a process dies.
*   How the page shows questions, approvals, and attachments.
*   How to change the agent, the views, and the helpers the UI uses.
*   What the generated tests check.

`bin/rails generate ruby_llm:chat_ui` writes a working chat interface into your app. [Adding a Chat UI]({% link _advanced/rails-generators.md %}#adding-a-chat-ui) covers running it. This guide explains what the generated code does, so you can change it or find out why it behaves the way it does.

With the default model names, the pieces live here:

| File | What it does |
| --- | --- |
| `app/agents/chat_agent.rb` | The agent the controllers and the job create and load chats through |
| `app/controllers/chats_controller.rb` | Creates chats; `cancel` is the Stop button |
| `app/controllers/messages_controller.rb` | Saves a message and enqueues its reply |
| `app/controllers/queued_messages_controller.rb` | Withdraws a message sent during a reply |
| `app/controllers/answers_controller.rb` | Records answers to questions and approvals |
| `app/jobs/chat_response_job.rb` | Runs each turn and saves its errors |
| `app/jobs/resume_interrupted_chats_job.rb` | Answers the chats a dead process left |
| `app/views/messages/_assistant.html.erb` | Renders a reply |
| `app/javascript/controllers/chat_message_controller.js` | Streams replies and renders them as Markdown |

## Sending a Message

`MessagesController` saves the person's message with `ask_later` and enqueues `ChatResponseJob` to answer it:

```ruby
@chat.ask_later(content, with: attachments)
ChatResponseJob.perform_later(@chat.id)
```

The message is saved before the job runs, so a job that runs again after a failure does not repeat it.

`MessagesController` answers the send with a Turbo Stream that clears the form and refreshes the page. The message shows right away, in the transcript or queued under it, without waiting for the job. RubyLLM's page refreshes carry no request id, so Turbo never skips one as the page's own. The message form sits in a Turbo Frame, so a page refresh that starts while the message is sending doesn't cancel the send.

`ChatsController#create` enqueues a new chat's first reply a second later, so the new page has subscribed to the chat's stream before the reply starts.

### Switching Models

The message form has the same model picker as the new-chat form, with the chat's current model selected. When a message comes with another model, `MessagesController` switches the chat with `with_model` before `ask_later`. The reply and every later one use it, and a reload shows the new model:

```ruby
provider, model = selected.split(":", 2)
@chat.with_model(model, provider: provider)
```

## Running the Reply

The job completes the chat, streaming each reply with the chunks' own `broadcast`:

```ruby
class ChatResponseJob < ApplicationJob
  discard_on RubyLLM::CancelledError

  def perform(chat_id)
    chat = ChatAgent.find(chat_id)
    chat.complete(&:broadcast)
    retry_job wait: 1.minute if chat.running?
  end
end
```

When another process is running the chat, `complete` returns at once, and the job tries again a minute later. That retry only matters when the other process has died. A live one answers what waits before it lets the chat go, and the claim of a dead one expires within a minute, so the retry finds the chat free. See [One Process at a Time]({% link _advanced/durable-agents.md %}#one-process-at-a-time).

## Messages Sent During a Reply

The message form stays while a reply runs. `ask_later` saves the message when the chat is idle. While a reply runs, it [queues]({% link _advanced/rails-persistence.md %}#queued-messages) the message instead, so the transcript that reply writes stays whole.

The running job answers it right after: a run takes the messages that wait at each step, and looks again once it lets the chat go.

A queued message shows under the transcript, faded, with a Cancel button. The button posts to `QueuedMessagesController#destroy`, which finds the queued message and calls `withdraw` on it.

## Streaming into the Page

Replies stream into the page chunk by chunk. The finished message replaces the streamed text once, when it is saved. New messages, approval cards, and the form appear through page refreshes, so the page always matches what a reload would show.

While the job runs the chat, an empty reply shows "Thinking…". Each finished reply shows what it cost, and the page shows the chat's total. Sending clears the form, and another chat starts empty.

A Stimulus controller that ships with RubyLLM does the work in the browser. It:

- Puts the chunks in order, and ignores an empty reply that arrives after the failed reply's removal.
- Renders assistant replies as Markdown, sanitized with DOMPurify.
- Shows images in a reply as text, so a prompt injection cannot make the browser fetch a URL that leaks the chat. Attachments still show.
- Refreshes the page whenever the chat's stream connects, the `turbo_stream_from` with `data: { chat_stream: true }`, so the page shows what was broadcast before it subscribed or while it was offline. A refresh that arrives while another visit loads waits until that visit ends, since Turbo would drop it.
- Keeps a page refresh from undoing any field a person changed in the message form: what they are typing, the model they picked, or a field your app adds.

Without JavaScript, replies show as plain text. [Message Ordering Issues]({% link _advanced/rails-streaming.md %}#message-ordering-issues) explains how the numbered chunks and page refreshes keep the page in order.

## Setting Up JavaScript

The generator needs Hotwire's `turbo-rails` and `stimulus-rails`, which a plain `rails new` has. It tells you when your app lacks `turbo-rails`. Install them as their guides describe for your JavaScript setup and package manager. An app with no JavaScript yet can add them with an import map:

```bash
bundle add turbo-rails stimulus-rails importmap-rails
bin/rails importmap:install turbo:install stimulus:install
```

How the generator installs the Stimulus controller depends on how your app loads JavaScript.

### With an Import Map

In an app with an import map and no jsbundling-rails, RubyLLM pins the controller as `ruby_llm/chat_message_controller`, along with `marked` and `dompurify`. The generated controller file is one line that loads it, so the controller updates with the gem:

```javascript
// app/javascript/controllers/chat_message_controller.js
export { default } from "ruby_llm/chat_message_controller"
```

Pins in your own `config/importmap.rb` win. To change the controller, replace that line with your own.

An app that switches to importmap-rails after running the generator, without jsbundling-rails, has a copy of the controller instead. Replace it with the line above.

### With jsbundling-rails

In an app that bundles its JavaScript with jsbundling-rails, the generator copies the controller into `app/javascript/controllers/chat_message_controller.js`, even when the app also has importmap-rails. Then:

1. Add the packages it imports with your app's package manager, such as `yarn add marked@18.0.14 dompurify@3.4.16`, or `npm install` with the same two packages.
2. Register the controller as `chat-message`, as you register your other Stimulus controllers. `bin/rails stimulus:manifest:update` does that by rewriting `app/javascript/controllers/index.js` from the files next to it. If you keep that file by hand, add the registration to it yourself.

With another bundler, add the same packages and register the controller the same way.

## Stopping a Reply

While the job runs the chat, the page shows a Stop button. It posts to `ChatsController#cancel`, which calls [`chat.cancel`]({% link _advanced/rails-streaming.md %}#cancelling-a-background-stream). Stop raises `RubyLLM::CancelledError` in the job, which discards it.

When Stop ends a reply while messages wait, `complete` goes on to answer them before the job ends.

## When a Reply Fails

When a reply fails, `complete` saves a message for the person in the chat's `reply_error` column, refreshes the page, and raises. The job fails, and your error reporting sees it.

The page renders the message whenever it loads or refreshes, including the refresh it makes once its stream connects. So it shows a quick failure even when the failure's broadcast came before the page subscribed. The next run clears it.

| Failure | Message | I18n key |
| --- | --- | --- |
| `RubyLLM::ContextLengthExceededError` | "This conversation is too long for the model. Start a new chat." | `ruby_llm.reply_error.too_long` |
| Any other error | "The reply failed. Send your message again." | `ruby_llm.reply_error.failed` |

Change or translate the messages with those I18n keys. The generator adds the column with a migration, so run `bin/rails db:migrate` after it.

## Resuming Interrupted Chats

No queue runs again the job a dead process was running. So the generator also writes `app/jobs/resume_interrupted_chats_job.rb`, which answers the chats a dead process left. It runs:

- Every minute, from Solid Queue's `config/recurring.yml`, when the app has one.
- As soon as the web server boots, from `config/initializers/resume_interrupted_chats.rb`, so a reply a deploy or a restart cut off resumes right away.

A process killed outright leaves claims that expire within a minute. The boot run comes back once when the last of them expires, and resumes those replies about a minute after the kill. See [Resuming a Crashed Run]({% link _advanced/durable-agents.md %}#resuming-a-crashed-run).

## Questions and Approvals

When a tool call [waits on a person]({% link _tools/tool-execution.md %}#asking-a-person), the chat page shows a card for each question in `chat.pending_questions`. Remote tool calls, such as those from MCP servers, get the same cards.

| What waits | What the card shows |
| --- | --- |
| An approval | The call's arguments, with Approve and Deny buttons |
| A `run_code` call that asks for a [wider sandbox]({% link _advanced/sandboxes.md %}) | Its reason, its code, and what that sandbox allows |
| A question with choices | A button for each choice, labeled with the choice's title when it has one |
| A yes-or-no question | Yes and No buttons |
| A question for free text or a number | A field |
| A question with several fields | A form |
| A question that asks the person to visit a page | The page's whole address |

A question a tool asks with `ask`, or an MCP server asks, also gets a Decline button.

While an approval waits, the transcript hides its tool call entry, so the call shows only as a card. The message form gives way to a line asking for an answer, and `MessagesController` redirects a message sent in the meantime back to the chat.

Each card posts to `AnswersController#create`. It records the answer with `chat.answer`, or `chat.decline` for Deny and Decline, replaces the cards with a Turbo Stream, and enqueues `ChatResponseJob` to continue the conversation.

An answer the question can't take, such as a choice it doesn't offer, comes back to the chat page as a notice, and the question keeps waiting. Approved calls run, and a tool that asked runs again with the answer. When the job finishes or pauses for the next question, the page refreshes with the new cards and the message form.

## Attachments

Both message forms take file attachments. Messages show their Active Storage attachments: images inline, and other files as download links with their size. That includes the files a code run returns, such as charts.

## The Agent

The controllers and the job create chats with `ChatAgent.create!` and load them with `ChatAgent.find`, so whatever you add to the agent reaches the UI. [Customizing the Agent]({% link _advanced/rails-generators.md %}#customizing-the-agent) shows how to give it tools, an MCP server, files, and code execution.

The agent is named after your chat model: `chat:Conversation` gives `ConversationAgent`, and `chat:Llm::Chat` gives `Llm::ChatAgent` in `app/agents/llm/chat_agent.rb`.

### Prompt Caching

The generated agent starts with [prompt caching]({% link _core_features/prompt-caching.md %}):

```ruby
class ChatAgent < ApplicationAgent
  caching
end
```

`caching` turns on the provider's default prompt caching. Every reply and every tool round sends the whole conversation again, usually seconds after the last request. Once that unchanged prefix reaches the model's minimum cacheable length, it is read from the cache at a lower price.

- Anthropic caches only when RubyLLM asks it to, and on Bedrock RubyLLM adds cache points.
- OpenAI and Gemini cache on their own either way, and keep the cache as long as they choose.
- On Anthropic and Bedrock the default cache lives for 5 minutes. A chat that sits idle longer pays the cache write surcharge again on its next reply.

If your users come back to chats after longer pauses, pass a longer lifetime, such as `caching ttl: 1.hour`, on models that [accept one]({% link _core_features/prompt-caching.md %}#automatic-prompt-caching). It costs more to write. Pass `caching false` to stop asking for caching.

When your `ApplicationAgent` already declares `caching`, the generated agent leaves it out and inherits that policy.

### Context Budget

The agent's chats use the [context budget]({% link _core_features/chat-request-control.md %}#keeping-tool-results-in-budget) the install generator writes into `config/initializers/ruby_llm.rb`, so you can rewrite the agent freely. The chat UI generator adds it there too when your initializer sets none:

```ruby
config.context_budget = { per_result: 0.25, per_request: 0.7 }
```

A tool result longer than a quarter of the model's context window is cut when it is added. A request that would take more than 70% of the window leaves out the oldest tool results. Without the budget, one tool result larger than the window stays in the transcript, and every later reply in that chat fails with `RubyLLM::ContextLengthExceededError`.

Raise `per_request` if your tools return mostly prose, or remove the line to send every result whole.

## Testing the Chat UI

When the app has `test/test_helper.rb`, the generator writes `test/system/chats_test.rb`. `bin/rails test:system` runs it in a real browser with [scripted replies]({% link _advanced/testing.md %}) and checks:

- Streaming and Stop.
- A message sent right after a reply or Stop.
- Switching the model mid-conversation.
- Cost and errors.

That needs Chrome. The generator adds `capybara` and `selenium-webdriver` to your test group when they're missing.

It writes `test/agents/chat_agent_test.rb` too, which `bin/rails test` runs to check the agent's context budget. In tests of your own, `RubyLLM::TestHelper` scripts the replies, with no provider or key.

## View Conventions

The generated chat UI follows one convention: each message partial uses the local that matches its partial name.

- `messages/_user.html.erb` gets `user`
- `messages/_assistant.html.erb` gets `assistant`
- `messages/_system.html.erb` gets `system`
- `messages/_tool.html.erb` gets `tool`
- `messages/_tool_calls.html.erb` gets `tool_calls`

This comes from Rails partial rendering: `render @chat.messages` calls `to_partial_path`, and Rails injects a local named after that partial.

For compatibility with model broadcasts (`broadcasts_to`), generated message partials also accept a `message` local as a fallback.

A reply that also calls a tool renders as `messages/_tool_calls.html.erb`, which renders `messages/_assistant.html.erb` for its text with `nested: true`, so a change to the assistant card shows on those replies too. An app generated before this keeps its own copy of the card in `_tool_calls.html.erb`, so change both, or regenerate the two partials to adopt it.

Shared partials take explicit locals: `messages/_attachments.html.erb` gets `message`, `chats/_questions.html.erb` gets `chat`, and `questions/_question.html.erb` gets `question` and `chat`.

### Tool Call and Tool Result Partials

Tool-specific partials are generated under `app/views/messages/tool_calls` and `app/views/messages/tool_results`:

```text
app/views/messages/
|-- tool_calls/
|   |-- _default.html.erb
|   `-- _your_tool.html.erb
`-- tool_results/
    |-- _default.html.erb
    `-- _your_tool.html.erb
```

Locals passed to those partials:

- `messages/tool_calls/_your_tool.html.erb` receives `message` and `tool_call`
- `messages/tool_results/_your_tool.html.erb` receives `tool`

`ruby_llm:tool` creates `_your_tool.html.erb` files with the correct names so custom rendering hooks up automatically: `messages/_tool_calls.html.erb` renders `tool_call_partial(tool_call)`, which is the call's own partial in the `tool_calls` folder beside it, or `_default`, and `messages/_tool.html.erb` does the same with `tool_result_partial(tool)`.

Using fixed locals keeps the templates dumb and predictable.

### View Helpers

The views use helpers that RubyLLM adds to every view, so the generator writes no helper of its own:

- `tool_call_partial(tool_call)` and `tool_result_partial(message)` pick a tool's partial, as described above.
- `tool_label(name)` and `tool_result_label(message)` turn a tool's name into a label, such as "Send mail".
- `cost_label(cost)` shows a `RubyLLM::Cost` in US dollars to four decimal places, such as "$0.0123". RubyLLM prices every cost in US dollars, so the label stays in dollars whatever your locale.
- `default_model_display_name` labels the model picker's empty choice with the name of `config.default_model`.

To change one, define a method with the same name in a helper of your own, such as `app/helpers/messages_helper.rb`: it takes the place of RubyLLM's in every view. A chat UI generated before RubyLLM shipped these keeps the `MessagesHelper` the generator wrote, and its methods win the same way.

Turbo Stream templates used by the generated chat UI:

- `messages/create.turbo_stream.erb` resets the message form for `MessagesController#create`.
- `answers/create.turbo_stream.erb` replaces the question cards for `AnswersController#create`.

## Next Steps

*   [Generators and App Conventions]({% link _advanced/rails-generators.md %}) - the other generators and where they put files.
*   [Streaming with Hotwire/Turbo]({% link _advanced/rails-streaming.md %}) - the streaming flow behind the chat UI, for a page of your own.
*   [Durable Agents]({% link _advanced/durable-agents-overview.md %}) - approvals, deploys, and crashed runs.
*   [Testing]({% link _advanced/testing.md %}) - script replies in your own tests.
