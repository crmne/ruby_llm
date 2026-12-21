# Upgrade to 2.2

<p class="fs-6 fw-300">Move a RubyLLM 2.1 application to 2.2, one release at a time.</p>

After reading this guide, you will know:

* How RubyLLM upgrades move from one release to the next.
* How to upgrade a 2.1 application and its Rails schema to 2.2.
* How persisted chats now run in one process at a time, and where a message sent during a reply waits.
* What changes for a crashed job, a tool call a crash cut off, a denial, pending approvals, an MCP input error, a stdio server's environment, a dropped MCP tool call, a write over a folder, a document URL, and a deploy that mixes versions.
* How approvals and questions became one list, and what changes for answers to a server's questions.
* Which six waiting methods and `deny` are gone, and what replaces each.
* What changes for agent `rescue_from` handlers and streamed transcription chunks.
* What `with_compaction` and `compact` do on providers that can't compact themselves.
* How `tool_calls` reads now that it is a collection of calls.
* Which errors failed Responses requests raise, and why malformed tool arguments no longer do.
* Why Bedrock batches report no request counts.
* How `config.price` takes prices in the shape of `model.pricing`.
* Why Claude on Bedrock now speaks the Anthropic Messages API, and how to keep Converse.
* Which option replaces `vertexai_service_account_key`.
* Which job predicates replace `done?` and `completed?`.
* Why agents name their chat record with `chat_class`.
* Which APIs left the documentation but keep working.
* What replaces iterating a chat directly and `chat.cache_until_here`.

This guide covers **2.1 to 2.2**. Coming from 2.0? Follow the [2.1 upgrade guide](https://github.com/crmne/ruby_llm/blob/v2.1.1/docs/_reference/upgrading.md) with RubyLLM 2.1 first.

## One Release at a Time

Each release ships the upgrade steps for the changes since the previous release. When a release changes the Rails schema, `bin/rails generate ruby_llm:upgrade` generates the migrations that take your database from the previous release to the current one. The next release replaces that generator with its own.

To move across several releases, upgrade to each one in turn. Deploy it, run its upgrade, and resolve its deprecation warnings before you continue. Each release's upgrade guide stays in the repository at that release's tag.

## Finish the 2.1 Upgrade

2.2 does not include the 2.1 upgrade generator. Run it while your application still runs 2.1, in every environment, and keep the migration it generated in `db/migrate`.

## Update the Gem

Require 2.2 in your `Gemfile`, so the update stops at this release:

```ruby
gem "ruby_llm", "~> 2.2.0"
```

Then update it in your development branch:

```bash
bundle update ruby_llm
```

Plain Ruby applications replace the waiting methods and `deny`, which 2.2 removes, as [Two Lists and `decline` Replace Seven Methods](#two-lists-and-decline-replace-seven-methods) shows. Rails applications also upgrade their schema and read the changes to persisted chats below.

## Upgrade the Rails Schema

Rails applications generate and run the 2.2 upgrade:

```bash
bin/rails generate ruby_llm:upgrade
bin/rails db:migrate
```

If your chat model is not `Chat`, name it the way you did for the install generator, for example `bin/rails generate ruby_llm:upgrade chat:Conversation`.

It adds `claim_token` and `claimed_until` columns to your chats table and a `claimed_until` column to `ruby_llm_tool_calls`. They record which process runs a chat and its tool calls, and an index on `claimed_until` keeps [`Chat.interrupted`](../advanced/durable-agents.md#resuming-a-crashed-run) fast. It also adds a nullable `provider_call_id` column to tool calls so RubyLLM can distinguish invocations when a provider reuses an ID, a nullable `phase` column to your messages table, which keeps the label OpenAI's Responses API gives each answer so later requests send it back, a nullable `continuation` text column to your messages table, which keeps the token an unfinished [long response](../getting-started/chat.md#long-responses) resumes from, and creates the `ruby_llm_queued_messages` table, which holds [queued messages](../advanced/rails-persistence.md#queued-messages) until a chat takes them, and the `ruby_llm_chat_files` table, which holds the [files](../core-features/file-stores.md#files-in-rails) of chats that use `with_file_store`. It adds nullable `workflow_id`, `workflow_name`, `workflow_step_id`, and `workflow_step_name` columns to `ruby_llm_usages`, which record the workflow each attempt ran in (see [Usage Rows Record Their Workflow](#usage-rows-record-their-workflow)). It also replaces the check constraint the install generator put on `ruby_llm_usages.operation`, so the table accepts the `code_execution` rows [code runs write](#code-runs-write-usage-rows). On MySQL, it widens the `content`, `thinking_text`, and `thinking_signature` columns of your messages table and the `thought_signature` column of `ruby_llm_tool_calls` to long text, so replies over 64 KB fit, and creates queued message `content` as long text. MySQL rebuilds each of those two tables once to change the column types, which blocks writes to it while it runs, so run the migration when a large messages table can pause. Other databases need no change. The migration changes no existing data. The generator also creates an `app/agents/application_agent.rb` that points at your chat model, unless you already have one. New agents from `ruby_llm:agent` inherit from it.

The generator also removes the broadcasting code and the `has_many_attached :attachments` line that `ruby_llm:chat_ui` wrote into your message model, because `acts_as_message` now provides both, and turns on `config.broadcast_messages` when it removes that broadcasting code. It installs Active Storage if your application lacks it. Broadcasting code you wrote yourself stays untouched.

A chat UI generated by 2.1 still uses that broadcasting code: its job calls `broadcast_append_chunk` and its page subscribes to the stream the model names. While your application has either, the generator leaves the message model and `config.broadcast_messages` alone, and the chat UI keeps working as it did. Rerun `ruby_llm:chat_ui` to move the job, the views and the model to RubyLLM's broadcasting together. The 2.2 chat UI also queues messages sent while a reply runs instead of refusing them. Its view helpers ship with RubyLLM, so rerunning the generator no longer writes `app/helpers/messages_helper.rb`; delete the one 2.1 wrote unless you changed it, since a helper you keep there takes the place of RubyLLM's. It adds a `reply_error` column to your chats table with a migration, so run `bin/rails db:migrate` after it.

Run the migration before deploying 2.2.

The upgrade also adds a nullable `namespace` column to `ruby_llm_tool_calls`, which keeps the [tool namespace](../tools/tool-parameters.md#tool-names-and-namespaces) of each call, such as a member of a [native client toolset](../tools/provider-tools.md#native-client-toolsets). Existing calls have no namespace. Remembered approvals apply to tools with the same namespace and name.

If you already ran an unreleased 2.2 upgrade without this column, add it in a new migration before updating:

```ruby
add_column :ruby_llm_tool_calls, :namespace, :string
```

If you already ran an unreleased 2.2 migration that created `provider_id` on `ruby_llm_tool_calls`, rename that column in a new migration before updating:

```ruby
rename_column :ruby_llm_tool_calls, :provider_id, :provider_call_id
```

The upgrade also adds a nullable `source_blob_key` column to `ruby_llm_chat_files`. It names the Active Storage blob each attached file came from, so a file the model edited stays with its attachment in later jobs, and the original is not kept again as a numbered copy such as `report-2.txt`. If you ran the 2.2 upgrade from 2.2.3 or earlier, add the column in a new migration:

```ruby
unless column_exists?(:ruby_llm_chat_files, :source_blob_key)
  add_column :ruby_llm_chat_files, :source_blob_key, :string
end
```

Until it exists, attachments are kept as they were in 2.2.3. Files kept before it have no source. RubyLLM finds each of them as before, by the blob it shares with its attachment or by its name and content, and records the attachment's blob the first time it does, so from then on the file stays with its attachment. A file the model already edited before then matches nothing, and its attachment is kept again under a numbered name, as it was in 2.2.3.

The upgrade also adds a nullable `background_result` reference to `ruby_llm_tool_calls`. It links a call to a tool that [runs in the background](../tools/tool-execution.md#running-a-tool-call-in-the-background) to its first result, which says the call is running, while `result` links the result the call ends with. If you ran the 2.2 upgrade from 2.2.3 or earlier, add it in a new migration:

```ruby
unless column_exists?(:ruby_llm_tool_calls, :background_result_id)
  add_reference :ruby_llm_tool_calls, :background_result, polymorphic: true
end
```

If your messages use UUID primary keys, pass `type: :uuid` to `add_reference`.

Until it exists, a background tool's task pauses a persisted chat, as any other task does.

## Batches Take One Set of Credentials

`RubyLLM.batch` used to send every chat with the first chat's credentials, even when chats came from contexts with different API keys. It now raises `ArgumentError`. Submit one batch per tenant.

## Tool Call IDs Belong to RubyLLM

New tool calls receive a RubyLLM ID rather than exposing the provider's ID. Continue using `tool_call.id` for callbacks, approvals and results. Do not compare it with an ID in a raw provider response. Existing persisted calls keep their IDs, and newly persisted calls keep theirs across reloads and job retries.

Restart every worker on 2.2 before resuming these conversations. A 2.1 worker does not read the saved provider ID.

Each new invocation has its own ID, even when a provider repeats an earlier ID or requests the same arguments again. A one-time approval applies only to that invocation. `remember: true` continues to approve later calls to the same tool, except on a call that already has a result, which now remembers nothing.

For chats with tool calls saved before 2.2, batch redelivery checks still rely on those older provider IDs. Start a new chat for new batches if your provider reuses them.

## Messages Can Broadcast With Turbo

An application that broadcasts its messages itself needs no change: RubyLLM's broadcasting is off unless you turn it on.

```ruby
RubyLLM.configure do |config|
  config.broadcast_messages = true
end
```

With it on, and turbo-rails and Action Cable loaded, `acts_as_message` broadcasts a chat's messages to the chat record's stream, `turbo_stream_from @chat`. It appends an empty assistant reply when it is created, replaces a message when it is saved, removes it when it is destroyed, and refreshes the chat's page after every change and at the end of each run. A refresh carries no request id, so it reaches the page whose request made the change too. Streamed chunks know their record, so a job streams with `chat.complete(&:broadcast)`. See [Streaming with Hotwire/Turbo](../advanced/rails-streaming.md).

Broadcasting renders each message with its partial, chosen by `to_partial_path`, so an application that turns it on needs `messages/_user`, `messages/_assistant`, `messages/_tool`, and `messages/_tool_calls`. A model's `broadcasts:` option overrides the configuration.

## Give Every Chat a Context Budget

2.2 adds a [context budget](../core-features/chat-request-control.md#keeping-tool-results-in-budget), which keeps tool results within shares of the model's context window. Your chats have none until you set it, so they behave as they did in 2.1. We recommend adding the line new applications get from the install generator. Rerunning `ruby_llm:chat_ui` adds it when your initializer sets no budget:

```ruby
RubyLLM.configure do |config|
  config.context_budget = { per_result: 0.25, per_request: 0.7 }
end
```

Without it, one tool result larger than the window stays in the transcript, and every later reply in that chat fails with `RubyLLM::ContextLengthExceededError`. A chat or agent that sets its own budget with `with_context_budget` or the `context_budget` macro keeps it, and `nil` there turns the budget off.

## Code Runs Write Usage Rows

Each [code execution](../advanced/code-execution.md#measuring-runs) run now writes a usage row with `operation` set to `code_execution`. The 2.2 upgrade migration widens the check constraint on `operation` that the install generator created. It also replaces any other check that starts with such a list of known operations, which it can't tell apart from that one, and that includes a condition you added after the list. Read your own checks on `operation` before upgrading, and restore what you still need. Checks in other shapes stay as they are. The migration then tries the row, and if the database still refuses it, the migration says so and names your constraints. Without that fix, RubyLLM only logs a warning and the run goes on, so its seconds go unmetered.

A constraint your application added itself that limits `operation` needs a new migration, and so does an unreleased 2.2 upgrade you already ran. A `NOT NULL` column you added to the table without a default refuses the row too, so give it a default. Name the constraint the migration reported, keep any conditions of your own in the new expression, and use your application's migration version:

```ruby
class AllowCodeExecutionUsage < ActiveRecord::Migration[8.1]
  def up
    remove_check_constraint :ruby_llm_usages, name: "your_constraint_name", if_exists: true
    add_check_constraint :ruby_llm_usages, <<~SQL.squish, name: "your_constraint_name"
      operation IN ('chat', 'embedding', 'moderation', 'image', 'speech', 'transcription',
                    'ocr', 'rerank', 'judgment', 'video', 'research', 'code_execution',
                    'search', 'fetch')
    SQL
  end
end
```

After the fix, run some code and check that the row appears. If you also record runs yourself, remove that recording in the same deploy, or each run is counted twice. Keep your pricing: the row holds the seconds, not a price.

## Music Generation Writes Usage Rows

Each [`RubyLLM.compose`](../getting-started/music-generation.md) call writes a usage row with `operation` set to `composition`. The install generator and the 2.2 upgrade migration list it in the check constraint on `operation`. If you installed or ran the 2.2 upgrade from 2.2.3 or earlier, widen the constraint in a new migration, naming the constraint your database reports:

```ruby
class AllowCompositionUsage < ActiveRecord::Migration[8.1]
  def up
    remove_check_constraint :ruby_llm_usages, name: "your_constraint_name", if_exists: true
    add_check_constraint :ruby_llm_usages, <<~SQL.squish, name: "your_constraint_name"
      operation IN ('chat', 'embedding', 'moderation', 'image', 'speech', 'transcription',
                    'ocr', 'rerank', 'judgment', 'video', 'research', 'code_execution',
                    'composition', 'search', 'fetch')
    SQL
  end
end
```

Until then, RubyLLM logs a warning for each composition and the call goes on without its row.

## Searches and Fetches Write Usage Rows

[Web searches and page fetches](../getting-started/web-search.md) write usage rows with `operation` set to `search` and `fetch`. The 2.2 upgrade migration widens the install generator's check on `operation` to accept them, so an application on 2.1 that has not yet run it needs nothing more, unless a check of its own on `operation` stays in place: widen that one too. If you installed RubyLLM on 2.2, or already ran the 2.2 upgrade, your check lists the operations without these two: widen it in a new migration. Keep the name your database gave it and any conditions of your own in the new expression, then search once and check that the row appears:

```ruby
class AllowWebSearchUsage < ActiveRecord::Migration[8.1]
  def up
    remove_check_constraint :ruby_llm_usages, name: "your_constraint_name", if_exists: true
    add_check_constraint :ruby_llm_usages, <<~SQL.squish, name: "your_constraint_name"
      operation IN ('chat', 'embedding', 'moderation', 'image', 'speech', 'transcription',
                    'ocr', 'rerank', 'judgment', 'video', 'research', 'code_execution',
                    'composition', 'search', 'fetch')
    SQL
  end
end
```

Until the check accepts them, RubyLLM logs a warning for each search or fetch and the call goes on unrecorded.

## Usage Rows Record Their Workflow

Usage rows written inside `RubyLLM.workflow` store the workflow and step, so you can total the cost of a piece of work, including guardrails, embeddings, and other calls outside its chat:

```ruby
RubyLLM.workflow("Support reply", id: "chat-#{chat.id}") do |workflow|
  workflow.step("Retrieve") { RubyLLM.embed(question) }
  workflow.step("Answer") { chat.ask(question) }
end

RubyLLM::ActiveRecord::Usage.where(workflow_id: "chat-#{chat.id}").sum(:total_cost)
```

Rows written before the upgrade have no workflow. Until you run the migration, RubyLLM writes rows without one. See [Usage by Workflow](../core-features/cost-and-usage-tracking.md#usage-by-workflow).

## Usage Rows Record Characters, Audio Seconds, and Search Units

`Tokens` now counts the units some operations bill instead of tokens: `characters` for text-to-speech, `audio_seconds` for transcription billed by duration, and `search_units` for Cohere reranking. `Cost` prices them in components of the same names. Usage rows store them in new `characters`, `audio_seconds`, and `search_units` columns, with `characters_cost`, `audio_seconds_cost`, and `search_units_cost` beside them:

```ruby
RubyLLM::ActiveRecord::Usage.where(operation: "speech").sum(:characters)
```

Rows written before the upgrade have no units. Until you run the migration, RubyLLM writes rows without them. See [Characters, Audio Seconds, and Search Units](../core-features/cost-and-usage-tracking.md#characters-audio-seconds-and-search-units).

## Messages Declare Their Attachments

`acts_as_message` now declares `has_many_attached :attachments`, so you can remove that line from your message model. Without Active Storage, the model boots without attachments and RubyLLM logs how to add them; storing an attachment then raises `RubyLLM::ConfigurationError`. To add Active Storage, run `bin/rails active_storage:install` and `bin/rails db:migrate`.

## The Default Model Is GPT-6.1 Sol

`RubyLLM.chat` without a model, and a persisted chat created without one, now use `gpt-6.1-sol` instead of `gpt-5.6`. To keep the previous model, set it in your configuration:

```ruby
RubyLLM.configure do |config|
  config.default_model = "gpt-5.6"
end
```

## One Process Runs a Chat

In 2.1, two processes that completed the same persisted chat at the same time could both run an approved tool call and both ask the model for a reply, for example when a double-submitted approval enqueued two jobs. In 2.2, `complete`, `step`, `generate`, `run_tools`, and `compact` claim the chat before they call the model or run a tool, and each tool call is claimed before it runs. A process that finds the chat claimed returns without doing anything:

* `complete` returns the latest message, and `step`, `generate`, and `compact` return `nil`.
* `waiting?` is `true`, so loops that stop on `complete? || waiting?` stop.
* `chat.running?` and a tool call record's `running?` are `true`.

The process that holds the claim continues with approvals and questions recorded while it ran. See [One Process at a Time](../advanced/durable-agents.md#one-process-at-a-time).

## A Message Sent During a Reply Waits in the Queue

In 2.1, `ask_later` on a persisted chat saved the message even while another process ran the chat, so a message saved mid-reply could land in the transcript ahead of the reply it interrupted, and one sent during a tool round raised `RubyLLM::PendingToolCallsError`. In 2.2, while a run holds the chat, `ask_later` [queues](../advanced/rails-persistence.md#queued-messages) the message instead, and that run answers it before it lets the chat go. A controller calls `ask_later` and enqueues its job either way:

```ruby
@chat.ask_later(params[:content])
ChatResponseJob.perform_later(@chat.id)
```

The job finds the chat running and returns at once. Have it try again a minute later, for a run that died and whose claim has to expire first:

```ruby
class ChatResponseJob < ApplicationJob
  def perform(chat_id)
    chat = ChatAgent.find(chat_id)
    chat.complete(&:broadcast)
    retry_job wait: 1.minute if chat.running?
  end
end
```

When a stop ends a run while messages wait in the queue, `complete` goes on with them before it returns, and raises `RubyLLM::CancelledError` only when nothing waits. If your job rescued the error to enqueue itself for the queue, it no longer needs to.

## Cancel With Nothing to Stop Does Nothing

In 2.1, `cancel` on a persisted chat always set its `cancelled` column, so a cancel with nothing to stop raised `RubyLLM::CancelledError` in the next reply. In 2.2, once your chats table has the claim columns, `cancel` does nothing when no run holds the chat and nothing waits to run, and `cancelled?` stays `false`. A message recorded after a cancel, while no run holds the chat, clears it. Code that called `cancel` before the first message to stop a run it was about to start should call it after saving the message. See [Cancelling a Background Stream](../advanced/rails-streaming.md#cancelling-a-background-stream).

## Bedrock Mantle Adds the OpenAI Path

OpenAI GPT models on Bedrock Mantle now post under `/openai/v1`, as AWS requires. If you set `bedrock_mantle_api_base` to a URL ending in `/openai` to reach them, remove that suffix.

## Vertex AI Takes One Credentials Option

`config.vertexai_credentials` takes a Google credentials JSON of type `service_account`, `authorized_user`, or `external_account`, with the limits [Vertex AI Authentication](configuration-providers.md#vertex-ai-authentication-configuration) lists. It replaces `config.vertexai_service_account_key`, which is gone, so setting it raises `NoMethodError`. A service account key without a `type` still works. Rename the option:

| Removed | Replacement |
| --- | --- |
| `config.vertexai_service_account_key = x` | `config.vertexai_credentials = x` |

## Crashed Runs Resume After Their Claim Expires

In 2.1, `complete` ran the unfinished tool calls of a crashed job right away. In 2.2, a crashed job keeps its claims for up to a minute, until their leases expire, and `complete` in another process returns until then. A job stopped by a deploy or a restart expires its claims as it stops, so its chat can resume at once. Solid Queue ends a job still running after its shutdown timeout, five seconds by default, with `exit!`, which runs no cleanup, so RubyLLM cuts the claims of that worker's runs to end with the timeout as soon as the worker starts stopping, and the chat can resume as the worker exits. A job retried within that time finds the chat `running?` and does nothing. Check `running?` after `complete` and enqueue the job again later, as [Resuming a Crashed Run](../advanced/durable-agents.md#resuming-a-crashed-run) shows. Don't clear the claim columns yourself, at boot or otherwise: a process that is still alive would then share the chat with another, and both would run its tools and ask the model.

No queue runs the job a crash or a deploy killed again, so the 2.2 chat UI generator writes `ResumeInterruptedChatsJob`, which enqueues the reply job for every chat in `Chat.interrupted`. A chat UI generated by 2.1 can add it by hand:

```ruby
# app/jobs/resume_interrupted_chats_job.rb
class ResumeInterruptedChatsJob < ApplicationJob
  def perform(boot: false)
    Chat.interrupted.find_each { |chat| ChatResponseJob.perform_later(chat.id) }
    expiry = Chat.where(claimed_until: Time.current..).maximum(:claimed_until) if boot
    self.class.set(wait_until: expiry + 1.second).perform_later if expiry
  end
end

# config/initializers/resume_interrupted_chats.rb
Rails.application.server { ResumeInterruptedChatsJob.perform_later(boot: true) }
```

```yaml
# config/recurring.yml
production:
  resume_interrupted_chats:
    class: ResumeInterruptedChatsJob
    schedule: every minute
```

A live run renews its leases from a background thread, which checks out a database connection every 15 seconds and returns it, so leave room in your connection pool for one more connection per running chat. Raise `config.max_run_time` above your slowest model request without streaming and your slowest tool call: a run that goes longer than that without progress counts as crashed: its model request may run again, and its running tool call is answered as interrupted. A tool that runs longer than ten minutes can [pause its call](../tools/tool-execution.md#long-running-tools) instead.

## Interrupted Tool Calls Don't Run Again

In 2.1, a tool call ran again on resume when its process had stopped after the call started, so a deploy or a crash could post to Slack or charge a card twice. In 2.2, a call that had started is answered with an error saying it did not finish and may have partly run, and the model decides what to do. Calls that hadn't started still run after a run that stopped on a TERM. A hard kill can't tell which calls of its round had started, so all of its unfinished calls are answered that way, and so are those of a run Solid Queue's shutdown timeout cut off. A tool that relied on running again should let the model check its work instead.

## Cancelled Chats Close Their Tool Calls

In 2.1, a cancelled chat left its unanswered tool calls open: `ask` raised `PendingToolCallsError` and `complete` ran them, which ran a tool a second time if the cancel arrived after it returned. A tool that returned now keeps its result, and `RubyLLM::CancelledError` closes every other pending call as unfinished, including calls waiting for approval or input, so the next `ask` goes on. Code that checks for pending calls after a cancel finds none.

## Cancelled Streams Keep Their Text

In 2.1, cancelling a streamed reply discarded it: a plain chat added nothing, and a Rails chat deleted the reply record whose chunks it had broadcast. In 2.2, the text streamed so far stays as an assistant message whose `cancelled?` is `true` and whose finish reason is `:cancelled`, and the next request sends it. `after_message` runs for it, and a Rails chat saves it. To keep the old behavior, remove it after the cancel, as [Cancelling a Stream](../core-features/streaming.md#cancelling-a-stream) shows.

## Empty Streams Raise

A streamed request whose response holds no events, such as an empty body or a plain JSON body from a gateway that ignores `stream: true`, returned a blank assistant message in 2.1. It now raises `RubyLLM::Error` and adds nothing to the transcript.

## Streams Cut Off Before Their Answer Raise

A stream that delivered text and then closed before the provider's finish event returned the partial text as a finished message whose `finish_reason` was `nil`. Streams through the `:interactions` protocol and Mistral's conversation and server tool streams raised a plain `RubyLLM::Error` instead. Every cut-off stream now raises `RubyLLM::ConnectionError`, so any [fallbacks](../advanced/error-handling.md#model-fallbacks) you configured take over. Your streaming block still receives the chunks that arrived; keep them there if you need the partial text. Code that checked for a `nil` `finish_reason` after a stream should rescue `RubyLLM::ConnectionError` instead.

Streamed transcriptions from OpenAI, Azure, Mistral, and GPUStack follow the same rule. A transcription stream that closed before its final event returned the partial transcript without usage. It now raises `RubyLLM::ConnectionError`.

A provider gem that reuses a built-in protocol needs no change, because each protocol recognizes its own end event, such as `[DONE]` or `response.completed`. A provider gem with a protocol of its own that streams through RubyLLM's shared streaming must give the chunk that ends each answer a `finish_reason`, or the stream raises.

Streamed transcriptions from Deepgram, ElevenLabs, Google Live, Meta, MiniMax, and xAI, and Mistral's streamed speech, raised a plain `RubyLLM::Error` when their stream ended before its final event. They now raise `RubyLLM::ConnectionError` too. `rescue RubyLLM::Error` keeps working.

## Compaction Works on Every Provider

`with_compaction` used to ask only Anthropic, OpenAI, and Azure to compact, and every other provider ignored it. Now RubyLLM writes a summary itself wherever the provider can't compact with every option you gave, and adds it to `chat.messages` as an assistant message whose `compaction?` is `true`, persisted like any other message. Its request is billed and recorded in the usage ledger. See [Compacting Long Conversations](../core-features/chat-request-control.md#compacting-long-conversations).

* Where you render `chat.messages` to people, leave compaction messages out with `reject(&:compaction?)`: RubyLLM's summaries and the empty messages `compact` gets from OpenAI, Azure, xAI, and Ollama. Rails message records answer `compaction?` too. The chat UI generator's views leave them out; regenerate them, or add the `reject` to yours. A provider compaction message saved by 2.2 has no mark, so `compaction?` is `false` for it.
* OpenRouter's context-compression plugin and vLLM's prompt truncation on GPUStack are no longer what `with_compaction` sends. To keep them, send them yourself: `with_provider_options(plugins: [{ id: "context-compression" }])` on OpenRouter, `with_provider_options(truncate_prompt_tokens: 50_000, truncation_side: "left")` on GPUStack, and remove `with_compaction` from those chats.
* With `instructions:`, OpenAI and Azure now get RubyLLM's summary, which follows them, instead of dropping them.
* `compact` no longer raises `RubyLLM::Error` on providers without a compaction endpoint: it writes RubyLLM's summary, or returns `nil` when there is nothing older than the latest turn.
* RubyLLM's compaction messages can land between the tool rounds of a turn, not only after its answer, and one that only records the tool results it leaves out has no text. `reject(&:compaction?)` leaves both out.
* Where RubyLLM writes the summary, a request the provider refuses as too long no longer raises `RubyLLM::ContextLengthExceededError` at once: RubyLLM summarizes everything before the latest turn and sends it once more, and raises the first refusal only when that can't help.

## Failed Responses Raise What They Report

A non-streaming Responses request that comes back `failed` now raises the same class a stream raises, such as `RubyLLM::RateLimitError`, in place of a plain `RubyLLM::Error`. A `failed` response with no error object raises `RubyLLM::Error` instead of returning an empty message. Embeddings with an error in a successful body raise a `RubyLLM::Error` subclass too. `rescue RubyLLM::Error` keeps working.

## Options a Provider Cannot Carry Raise

Operations used to drop these options silently. They now raise `ArgumentError` before any request, naming the option. Remove the option, or switch provider.

| Operation | Option | Raises on |
| --- | --- | --- |
| `upload` | `uri:` | Every provider except Vertex AI and Bedrock |
| `upload` | `purpose:` | Anthropic, Bedrock, ElevenLabs, Gemini, OpenRouter, Vertex AI |
| `upload` | `expires_in:` | Bedrock, Cohere, ElevenLabs, Gemini, OpenRouter, Vertex AI |
| `transcribe` | `format:` | Cohere, Deepgram, Mistral, xAI |
| `transcribe` | `prompt:` | Cohere, ElevenLabs, xAI |
| `transcribe` | `temperature:` | Deepgram, xAI |
| `transcribe` | `speaker_names:` | Cohere, Gemini `generateContent` models |
| `transcribe` | Non-empty `speaker_names:` (`[]` still requests labels) | Deepgram, Gemini and Vertex AI dedicated transcription, Mistral, xAI |
| `transcribe` | `speaker_references:` | Cohere, Deepgram, ElevenLabs, Gemini `generateContent` models, Mistral, xAI |
| `paint` | `count:` above 1 | ElevenLabs, OpenRouter, Stable Diffusion on Bedrock |
| `speak` | `format:` other than `"pcm"` | Gemini, Vertex AI |
| `embed` | `task_type:` | Azure, Mistral, OpenAI, Perplexity, GPUStack, Titan on Bedrock |
| `embed` | `title:` | Azure, Cohere, Mistral, OpenAI, OpenRouter, Perplexity, GPUStack, Bedrock |

`provider_options:` on `upload` now reach the provider on every path: the multipart form, the Gemini File resource, Bedrock's PutObject, and Vertex AI's `create_file`. A key the provider does not recognize gets its own error, or `ArgumentError` from the Bedrock and Vertex AI SDKs, instead of vanishing. The option `expires_in:` inside `provider_options:` is no longer translated, so pass it as the `expires_in:` keyword.

Three options now take effect instead. `expires_in:` on `upload` reaches Anthropic as `expires_in_seconds`. `content_type:` on `upload` reaches every provider. `size:` also reaches Imagen and OpenRouter, so a request that used to get a square image follows what you asked for. Imagen takes it as an aspect ratio, and a tier such as `"2K"` raises `ArgumentError`. OpenRouter takes ratios, tiers, and pixel dimensions.

A WAV file for streamed transcription whose odd final chunk has no pad byte is now accepted.

## Chat Options a Provider Cannot Carry Raise

These chat options were dropped, ignored by the provider, or downgraded with a log line. They now raise when the request is built.

| Option | Raises on | Do instead |
| --- | --- | --- |
| `with_schema` | DeepSeek Chat Completions | Pass `protocol: :responses` |
| `with_thinking(budget:)` | DeepSeek, Mistral, Ollama | Use `effort:` |
| `with_thinking(effort: :high, display: :full)` | Gemini | Use `display: :summarized` or `display: :omitted` |
| `with_tool_options(choice: :none)` with tools | Bedrock Converse | Remove the tools |
| `with_tool_options(calls: :one)` | Mistral Conversations | Use Chat Completions |
| `with_schema` | MiniMax | Use a provider with structured output |
| `with_tool_options(calls: :one)` | MiniMax, Moonshot, Z.ai | Remove `calls: :one`; these APIs have no such setting |
| `with_caching(id:)` | Gemini Interactions | Use the default protocol |
| `with_caching(ttl:)` or `with_caching(id:)` | Cohere | Use bare `with_caching`; Cohere caches on its own |
| System attachments | Gemini Interactions | Attach to a user message |

`with_thinking(display: :omitted)` on Gemini now takes effect and keeps thoughts out of the response.

## Bedrock Batches Report No Request Counts

`Batch#request_counts` on Bedrock is now `nil`. It used to hold the job's submit and end timestamps under `submitted` and `completed`, which are not counts. Bedrock's job status reports no counts. A persisted batch keeps the old value until its next `refresh`.

## Claude on Bedrock Speaks Anthropic Messages

Bedrock sent Claude through the Converse API in 2.1. It now sends Claude through InvokeModel with the Anthropic Messages API, on the same host, credentials, and model IDs, including cross-region inference profiles such as `eu.anthropic.claude-sonnet-5-5`. Converse cannot carry Anthropic's tool search, so a chat with deferred tools used RubyLLM's own `tool_search` tool, and the call after each search missed the prompt cache. Claude now searches with Anthropic's tool search and keeps the cache.

Other model families and application inference profile ARNs stay on Converse. For Claude, a few things change:

* `before_request` hooks and `with_provider_options` see and take Anthropic Messages fields, such as `thinking` and `output_config`, instead of Converse fields such as `additionalModelRequestFields` and `guardrailConfig`.
* Word, Excel, and other office documents raise `RubyLLM::UnsupportedAttachmentError`. The Anthropic Messages API reads images, PDFs, and text files, including CSV and HTML.
* Batches of Claude chats run as InvokeModel jobs, with Anthropic Messages records.
* A citation of an attached document takes the file name as its title, such as `facts.txt`, as it does on the Anthropic API.

To keep Converse for a chat, pass `protocol: :converse`. To keep it for every Bedrock chat, configure it:

```ruby
RubyLLM.chat(model: "claude-sonnet-4-5", provider: :bedrock, protocol: :converse)

RubyLLM.configure do |config|
  config.bedrock_protocol = :converse
end
```

## Claude 5.5 Requests Carry the Thinking Binding From the Start

Claude Opus 5.5, Sonnet 5.5, Haiku 5.5, and Fable 5.1 refuse a replayed thinking block once the instructions, tools, or earlier messages change, unless the request says to drop it. 2.1.1 added that setting, `thinking: { type: "adaptive", block_binding: { prefix_mismatch_behavior: "drop_block" } }` with the `thinking-binding-controls-2026-08-01` beta, only once the model's own thinking appeared in the history. The request changed mid-conversation, which can invalidate the prompt cache. Every request to these models on the Anthropic API, Bedrock InvokeModel, and Bedrock Converse now carries it from the first call.

These models think adaptively by default, so a chat without `with_thinking` behaves and bills as before. `with_thinking(false)` and other settings that are not adaptive are sent unchanged, without the binding. `before_request` hooks see the `thinking` field on the first request.

## MCP Prompts Take No Attachments

`ask(prompt, with: file)` with an `MCP::Prompt` dropped the attachment in 2.1. It now raises `ArgumentError`.

## Stdio MCP Servers Get a Short Environment

A stdio MCP server inherited your application's whole environment in 2.1, including every API key. It now gets only `HOME`, `LOGNAME`, `PATH`, `SHELL`, `TERM`, `USER`, `TMPDIR`, `LANG`, `LC_ALL`, `LC_CTYPE`, `GEM_HOME`, `GEM_PATH`, their Windows equivalents, and what you set with `env`. A server that relied on anything else, such as a token, a proxy, `NODE_EXTRA_CA_CERTS`, or `BUNDLE_PATH`, now needs it passed explicitly:

```ruby
class Files < RubyLLM::MCP
  command "npx", "-y", "@modelcontextprotocol/server-filesystem", "."
  env NODE_EXTRA_CA_CERTS: ENV.fetch("NODE_EXTRA_CA_CERTS")
end
```

## Dropped MCP Tool Calls Are Sent Again Only When Idempotent

When a response stream from a 2026-07-28 server broke before the answer, 2.1 sent the tool call again, up to three times, so a tool with side effects could run four times. RubyLLM now sends a call again only when the server marks the tool `idempotent?` with the `idempotentHint` annotation. Any other tool call raises `RubyLLM::MCP::Error` after the first dropped stream, and the tool may or may not have run. Other requests, and resuming a stream on older servers, work as before.

## Gemini Returns Every Image It Made

`paint` kept the first image of each Gemini candidate in 2.1, and dropped the rest you were billed for. A response with several images now returns an Array of `Image`, as `count:` does, so check the class if a model can answer one prompt with more than one image. Draft images a model marks as thoughts stay out.

## Unreadable Batch Answers Fail Their Own Slot

One answer RubyLLM could not parse, such as a tool call cut off at the token limit, made `batch.messages` raise for the whole batch in 2.1. That answer now counts as failed in `batch.statuses` and the others arrive.

## Research Jobs Found Finished Report Usage

A `ResearchJob` found by ID after its task finished reported no usage in 2.1. In 2.2 it reports it once per `ResearchJob` object, like `Batch.find`. Finding the same finished task from two processes reports it twice, so collect each task in one place.

## Pricing Changes in `cost_for`

`model.cost_for(chat)` and `model.cost_for(message)`, on plain objects and on Rails records, priced the summed tokens of every request, so several short requests could cross the long-context threshold together and all pay the long-context rate. In 2.2 each request pays the tier its own prompt reached.

`model.cost_for(tokens, tier: :batch)` priced at standard rates when the model had no batch price. In 2.2 those amounts and `total` are `nil`, the same as any other missing price.

A retry that recovered from an HTTP 5xx left `chat.cost.total` `nil`, because the failed attempt's usage was unknown. In 2.2 an attempt the provider answered with an error before streaming anything records zero tokens, so the total is known.

## `config.price` Takes the Shape of `model.pricing`

2.2.3 added `config.price` with flat keys, which reached only text tokens and three units. It now takes a Hash in the shape `model.pricing.to_h` returns: category, then tier, then price. That reaches every price the registry keeps, including image, audio token, embedding, reasoning, batch, and long-context prices.

Flat keys raise `ArgumentError` naming their new form. Move each one, keeping the model, the `provider:`, and the value:

| Removed | Replacement |
| --- | --- |
| `input: x` | `text_tokens: { standard: { input_per_million: x } }` |
| `output: x` | `text_tokens: { standard: { output_per_million: x } }` |
| `cache_read: x` | `text_tokens: { standard: { cache_read_input_per_million: x } }` |
| `cache_write: x` | `text_tokens: { standard: { cache_write_input_per_million: x } }` |
| `characters: x` | `characters: { standard: { input_per_million: x } }` |
| `audio_seconds: x` | `audio_seconds: { standard: { input_per_million: x } }` |
| `search_units: x` | `search_units: { standard: { input_per_million: x } }` |

Keys of one call that go under `text_tokens` share one `standard` Hash:

```ruby
# Before
config.price "<%= site.models.default_chat %>", provider: :azure, input: 2.2, output: 11, cache_read: 0.55

# After
config.price "<%= site.models.default_chat %>", provider: :azure,
             text_tokens: { standard: { input_per_million: 2.2, output_per_million: 11, cache_read_input_per_million: 0.55 } }
```

Costs come out as before. `input:` and `output:` never replaced a model's own audio, image, or embedding prices, and a category the model lists no price for still bills at the text price. Set those now under their own category if you pay something else for them, such as `audio_tokens: { standard: { input_per_million: x } }`. See [Setting Your Own Prices](../core-features/cost-and-usage-tracking.md#setting-your-own-prices).

## Requests That Were Silently Dropped Now Raise or Report

* A Responses API request with a tool in the `computer` or `browser` namespace raises `RubyLLM::Error`. The API reserves those names and dropped the functions without an error. Rename the namespace.
* An Anthropic batch that ended with any successful request is `:succeeded`, with its cancelled requests failed in their own slots. In 2.1, one cancelled request made the whole batch `:cancelled`.
* A finish reason RubyLLM does not map is a lowercase Symbol on every provider. Gemini's `MALFORMED_FUNCTION_CALL` was `:MALFORMED_FUNCTION_CALL` and is now `:malformed_function_call`; Cohere's reasons change the same way.
* `Moderation#model` for a Bedrock guardrail returns the `"id:version"` its usage records, instead of `nil`.
* When an Anthropic server tool pauses a turn, `message.thinking` joins the thinking of every segment instead of keeping only the last.

## Sonar Model Names No Longer Run Perplexity Presets

Perplexity retired Sonar on September 27, 2026. In 2.1, `sonar`, `sonar-pro`, `sonar-reasoning-pro`, and `sonar-deep-research` ran the presets Perplexity recommended in their place, with a deprecation warning. In 2.2 RubyLLM sends them as model names and Perplexity answers. Name the preset instead: `fast` for `sonar`, `low` for `sonar-pro`, `medium` for `sonar-reasoning-pro`, and `high` for `sonar-deep-research`.

```ruby
RubyLLM.chat(model: "fast", provider: :perplexity)
```

## Batches Picked Up by ID Report Usage

A batch collected through `Batch.find` without its chats or requests now reports its usage, to `usage.ruby_llm` and the ledger, once the batch is complete, once per `Batch` object. It reported nothing in 2.1. Collecting the same batch that way from two processes reports it twice, so collect each one in one place.

## `tool_calls` Is a Collection of Calls

`message.tool_calls` used to be a Hash keyed by call ID, or `nil` on a plain message without calls. It is now an Enumerable of `RubyLLM::ToolCall` objects, in the order the provider returned them, on plain messages, chunks, and persisted records alike:

```ruby
response.tool_calls.first
response.tool_calls.map(&:name)
response.tool_calls["call_1"]
```

`[]`, `fetch`, `values`, `keys`, `key?`, `each_key`, `each_value`, `transform_values`, and `size` work as before, and the collection equals an equivalent Hash. Other Hash methods, such as `dig`, `merge`, and `each_pair`, raise `NoMethodError`: call `to_h` first. `include?` now looks for a call, not an ID, so check an ID with `key?`. Two more things change.

Blocks receive a call, not an ID and a call. This covers `each` and everything Enumerable builds on it, such as `map`, `select`, and `any?`, and `select` and `reject` return Arrays. Take one block argument, or call `to_h` for the Hash:

```ruby
# Before
response.tool_calls.each { |id, call| puts "#{id}: #{call.name}" }

# After
response.tool_calls.each { |call| puts "#{call.id}: #{call.name}" }
```

An empty collection is truthy, so `if message.tool_calls` is now always true. Use `message.tool_call?`:

```ruby
# Before
run(message) if message.tool_calls

# After
run(message) if message.tool_call?
```

## Tool Results That Cannot Be Sent Reach the Model as Errors

A tool that returns an array mixing attachments with other values, such as `[attachment, 42]`, used to raise `ArgumentError` out of `ask`. The tool has already run by then, so raising left the call pending to run again. The model now receives `{ error: }` as the tool result and the chat continues, so a `rescue ArgumentError` around `ask` no longer sees this case. Return Strings and attachments from your tools.

## Malformed Tool Arguments Reach the Model as Errors

In 2.1, tool-call arguments that were not a JSON object raised `RubyLLM::ToolCallParseError` out of `ask`, and the turn failed. In 2.2 the call gets an error result instead, without running the tool or asking for approval, and the model calls the tool again. Later requests send the call with empty arguments. A tool call the output token limit cut off still raises `RubyLLM::ToolCallTruncatedError`, so `rescue RubyLLM::ToolCallParseError` keeps catching it. A persisted call keeps the model's text in its `arguments` column, as a JSON string, and its `arguments` reader returns an empty Hash, like `ToolCall#arguments`.

## A Skipped Tool Call Takes the Block's Value

In 2.2.3 and earlier, an `around_tool_call` block that never called `run` skipped the tool, and the model read `{"error": "The lookup_order call did not run."}` whatever the block returned. Now a value the block returns, other than `nil`, becomes the call's result, as if the tool had returned it. A block that skips with a bare `next`, or with `yield if ...` in an agent method, still returns `nil`, and nothing changes for it. Check blocks that skip a call and end on another expression, such as a logger call: its value, `true` for a logger, now reaches the model as the result. End those on `nil`, or on the result you mean. A block that calls `run` keeps the tool's result, as before. See [Wrapping Tool Calls](../core-features/chat-callbacks.md#wrapping-tool-calls).

## Writing Over a Folder Raises

`RubyLLM::FileStore::Directory#write` used to delete a folder at the path it was given, with everything in it. It now raises `ArgumentError` and leaves the folder alone. The `write_file` tool answers the model with the reason, and an attachment named like a folder gets a numbered name beside it. To replace a folder with a file, delete the folder yourself first.

## Same-Named Attachments Both Reach `run_code`

In 2.1, a later attachment overwrote an earlier one with the same name in `attachments/`. The newest still takes the name, and an older one is now `report-2.txt` beside it. Names are compared without case, so `Report.txt` and `report.txt` with different content get separate names on every filesystem.

## Rescue Declines of Running Calls

In 2.1, `deny` on a persisted tool call that had started running recorded a denial the running tool never saw. In 2.2, `decline` says no instead. It changes nothing for a call that no longer waits for approval, such as one another decision approved first, and raises `RubyLLM::ToolCallRunningError` when the approval is still pending but its call is already running, so the decline can't be recorded. `approve` on a running call, and either answer on an answered call, change nothing, where 2.1 overwrote the recorded decision. Rescue the error where you record declines:

```ruby
rescue_from RubyLLM::ToolCallRunningError do
  redirect_back fallback_location: root_path, alert: "That action is already running."
end
```

## Pending Approvals Read the Database

In 2.1, `pending_approvals` on a persisted chat built the chat's tools to find the calls that need a decision, which connected to every MCP server the chat uses, starting stdio servers in the web process. In 2.2, the process that saves a call records whether it waits for approval on the call's record, and `pending_questions`, which lists the approvals, reads only the database. The schema does not change, but the `approval` column of `ruby_llm_tool_calls` now holds `pending` for a call that waits for a decision, where 2.1 left it empty. If your code reads that column and treats an empty value as undecided, treat `pending` the same way:

```ruby
RubyLLM::ActiveRecord::ToolCall.where(approval: [nil, "pending"], result_id: nil)
```

Calls that were already waiting for approval when you deploy have no such record, so `pending_questions` leaves them out. Load the chat through its agent class, so its tools and MCP servers are registered, list those calls from the chat it builds, which still connects to the chat's servers, and approve or decline them by ID:

```ruby
chat = ChatAgent.find(chat_id)
chat.to_llm.pending_questions.select(&:approval?).map(&:id) # => ["call_1a2b3c"]
chat.approve("call_1a2b3c") # or chat.decline("call_1a2b3c", "The order shipped already")
```

## Agent Handlers Cover Every Chat

`rescue_from` handlers used to run only on `Agent.new`. They now also run on the chats and records from `Agent.chat`, `create`, `create!`, and `find`, and on calls chained from a setter such as `agent.with_temperature(0.2).ask("Hi")`. A generated `ChatResponseJob` starts running the handlers your agent declares, so a handler that returns instead of raising keeps that error from Active Job, which no longer retries it. Re-raise in the handler to keep the retry.

`rescue_from` now raises `ArgumentError` when you declare a class that can never match a `StandardError`, such as `Interrupt`. Agents rescue only `StandardError`s, so such a handler never ran: remove it. Handlers for `StandardError` classes, their ancestors such as `Exception`, and modules your error classes include work as before.

## Transcription Chunk Types Are Symbols

`TranscriptionChunk#type` is now `:delta`, `:partial`, `:segment`, or `:done` instead of a wire string such as `"transcript.text.delta"`, and `nil` for a provider event RubyLLM does not normalize. Replace literal comparisons:

```ruby
# Before
print chunk.delta if chunk.type == "transcript.text.delta"

# After
print chunk.delta if chunk.delta?
```

The predicates and constants such as `TranscriptionChunk::DELTA` keep working. `chunk.raw` still holds the provider's event.

## Jobs Use `complete?` and `succeeded?`

`VideoJob`, `ResearchJob`, `Task`, and `MCP::Task` now use the same two predicates as `Batch`: `complete?` means finished either way, and `succeeded?` means finished with a result. `done?` and `completed?` still work on those objects and warn through `RubyLLM.deprecator`. RubyLLM 3.0 removes them.

```ruby
# Before
job.done?
job.completed?

# After
job.complete?
job.succeeded?
```

A `ResearchJob` that stopped early is `complete?` and `incomplete?` but not `succeeded?`, and `message` still carries its partial report. Status values do not change, so `job.status` still returns `:completed`. `TranscriptionChunk#done?` also stays, because it means the end of a stream.

## Rescue Input Errors as Input Errors

Tools can now [ask a person](../tools/tool-execution.md#asking-from-a-tool) something, the way MCP servers do, so `RubyLLM::MCP::InputRequiredError` now inherits from the new `RubyLLM::InputRequiredError` instead of `RubyLLM::MCP::Error`. A `rescue RubyLLM::MCP::Error` no longer catches it. Rescue the general error, which also catches a tool's own unanswered questions:

```ruby
begin
  tool.call(**arguments)
rescue RubyLLM::InputRequiredError => e
  e.requests.each { |request| puts request.message }
end
```

`RubyLLM::MCP::InputRequest` is now `RubyLLM::Question`, the same class under its old name. See [Approvals and Questions Are One List](#approvals-and-questions-are-one-list).

## Approvals and Questions Are One List

A tool call that waits on a person now waits on a `RubyLLM::Question`: the approval of a tool declared with `requires_approval`, a question the tool asks with the new [`ask`](../tools/tool-execution.md#asking-from-a-tool), or a question an MCP server asks. `chat.pending_questions` lists them all, in the order the model made the calls, and each is answered the same way:

```ruby
chat.pending_questions.each do |question|
  question.approval?  # => true for a call that waits on approval
  question.message    # => "Which environment?", or nil for an approval
  question.fields     # => what the question asks for
end

# Once the person decides, record it by the question's id, as a form sends it:
chat.answer(params[:question_id], params[:answer])               # approves an approval
# or: chat.decline(params[:question_id], params[:note])          # refuses an approval
chat.complete
```

`approve`, and `answer` with keyword values, take the same arguments and return the same values. `deny`, `pending_approvals`, `awaiting_approval?`, `pending_inputs`, and `awaiting_input?` are gone: [Two Lists and `decline` Replace Seven Methods](#two-lists-and-decline-replace-seven-methods) gives each one's replacement. Four more things change:

* `answer` checks the answer against the question. A field the question doesn't ask for, a choice it doesn't offer, a value of the wrong type, or a required field left out raises `ArgumentError`, where 2.1 sent the answer to the server as given. A `before_input_request` callback that answers with an extra field now raises from the call, so remove the field. Strings become the integers, numbers, and booleans the fields ask for, the way a form sends them.
* `answer` and `decline` on a chat also take a question's `id`, and a question that was already answered, or whose call has finished, stays as it is. In 2.1, answering a request whose call had finished raised `ArgumentError`.
* `RubyLLM::PendingToolCallsError` tells you to answer the calls' questions instead of naming approvals and inputs. Code that matched its message should rescue the class instead.
* A server that asks the user to visit anything but a web page, an `http` or `https` address, gets a decline before the question reaches the chat or your `before_input_request` callbacks, so a link your app shows for a question can't run script in it. 2.1 passed any address through.

Views that listed `pending_approvals` list `pending_questions` instead, which also holds the questions tools and MCP servers ask, so a chat no longer waits on a question nobody sees. The chat UI 2.2 generates has one card for every question. Rerun `bin/rails generate ruby_llm:chat_ui` for it: it writes `AnswersController`, `questions/_question.html.erb`, `answers/create.turbo_stream.erb`, and `chats/_questions.html.erb`, and adds `resources :answers` to your routes.

## Two Lists and `decline` Replace Seven Methods

2.2 removes six methods that each answered one narrow question about a chat that waits. Three remain: `waiting?` says whether the chat can't go on until something outside it happens, `pending_questions` lists what a person must answer, approvals included, and `pending_tasks` lists the tool calls finishing elsewhere. It removes `deny` too: `decline` is the one way to say no to any question, an approval included, and takes an optional note the model sees, such as `chat.decline(question, "The order shipped already")`. Plain chats, `acts_as_chat` records, and agents answer all of them. Evaluation evidence follows the same list. Replace each removed name with its replacement:

| Removed | Replacement |
| --- | --- |
| `chat.awaiting_approval?` | `chat.waiting? && chat.pending_questions.any?(&:approval?)` |
| `chat.pending_approvals` | `chat.pending_questions.select(&:approval?).map(&:tool_call)` |
| `chat.awaiting_input?` | `chat.waiting? && chat.pending_questions.reject(&:approval?).any?` |
| `chat.pending_inputs` | `chat.pending_questions.reject(&:approval?)` |
| `chat.awaiting_tasks?` | `chat.waiting? && chat.pending_tasks.any?` |
| `chat.awaiting_person?` | `chat.waiting? && (chat.pending_questions.any? || chat.pending_tasks.any?(&:input_required?))` |
| `chat.deny(call)` | `chat.decline(call)` |
| `question.deny` | `question.decline` |
| `pending_approvals` in a chat's evaluation evidence | `pending_questions`, the ids of every question the chat waits on, approvals included |

`approve`, `answer`, and `decline` take a question as well as its call, so code that hands a `pending_approvals` entry to them can hand over the question and drop `.map(&:tool_call)`. On an `acts_as_chat` record, `pending_approvals` returned tool call records, where the replacement returns each call as a `RubyLLM::ToolCall` with the same `id`, `name`, and `arguments`.

`decline` records its answer only while the approval still waits, so of two people deciding at once the first stands, where `deny` overwrote any decision before the call ran. To change a decline, `approve` the call before it runs.

## Providers Fetch Document URLs

In 2.1, RubyLLM downloaded every URL attachment and sent its bytes. In 2.2, PDF and Office document URLs sent through the Responses API on OpenAI, Azure, xAI, OpenRouter, and Meta go to the provider as URLs, and the provider downloads them. A URL that only your servers can reach, such as one on a private network or behind your application's login, worked in 2.1 and fails in 2.2. Attach the file as a local path, an IO, or an Active Storage attachment instead, so RubyLLM sends its bytes. See [Letting the Provider Fetch Document URLs](../core-features/attachments.md#letting-the-provider-fetch-document-urls).

## Responses Keep No Request Headers

In 2.1, `message.raw` and `error.response` still carried the request headers, including the API key, and `error.response` also carried the request body, the whole serialized conversation. In 2.2 they keep neither, so logging or reporting them no longer leaks keys or prompts. To see what a chat sends, use `render` or a `before_request` hook, described in [Advanced Request Control](../core-features/chat-request-control.md#request-hooks).

## A Malformed Response Raises RubyLLM::Error

In 2.1, a successful response with a body RubyLLM could not parse raised `Faraday::ParsingError`. In 2.2 it raises `RubyLLM::Error`, so `rescue RubyLLM::Error` catches it. Replace any `rescue Faraday::ParsingError` in your application.

## Network Failures Raise RubyLLM::ConnectionError

In 2.1, a request that timed out, could not connect, or failed TLS raised `Faraday::TimeoutError`, `Faraday::ConnectionFailed`, or `Faraday::SSLError`, which `rescue RubyLLM::Error` missed. In 2.2 RubyLLM retries it as before, then raises `RubyLLM::ConnectionError`, with the Faraday error as its `cause`. Replace those Faraday classes in your `rescue`, `rescue_from`, and `with_fallbacks(on:)` lists with `RubyLLM::ConnectionError`, and use `error.timeout?` to tell a timeout apart.

Downloading a URL attachment, or the file of a generated image or video, follows the same rule. A host that does not answer raises `RubyLLM::ConnectionError`, and a failed status raises `RubyLLM::Error` with the `response`, where it raised a Faraday error such as `Faraday::ResourceNotFound` before. Replace those Faraday classes too.

Streamed transcription over WebSockets follows the same rule. A connection that is refused, drops, times out, or fails TLS raises `RubyLLM::ConnectionError`, where it raised `Errno::ECONNREFUSED`, `SocketError`, `OpenSSL::SSL::SSLError`, or a plain `RubyLLM::Error` before. A handshake the provider refuses raises the class of its HTTP status, such as `RubyLLM::UnauthorizedError`. Replace the Ruby classes in your `rescue` lists.

MCP servers over HTTP and their authorization servers follow the same rule. In 2.1, an MCP request that could not reach its server raised a Faraday error, and `listen` raised `RubyLLM::MCP::Error`. An unreachable token endpoint raised `RubyLLM::MCP::Error` saying it refused the request, and a token refresh that could not connect counted as refused. In 2.2 each raises `RubyLLM::ConnectionError`. Rescue it next to `RubyLLM::MCP::Error` where you handle MCP failures. Custom transports should now raise `RubyLLM::ConnectionError` instead of `RubyLLM::MCP::Error` when their server can't be reached.

## Agents Say `chat_class`

Use `chat_class` to name your agent's chat record. `chat_model` read like an LLM, as in `RubyLLM.models.chat_models`, and `chat_class` is the name `acts_as_message` already uses. `chat_model` still works and warns through `RubyLLM.deprecator`. RubyLLM 3.0 removes it.

```ruby
class ApplicationAgent < RubyLLM::Agent
  chat_class Chat
end
```

## Agent Contexts Run Before the Record Is Saved

`Agent.create` and `Agent.create!` used to apply the agent's `context` after saving the record, so the chat's model resolved with the global configuration. They now apply it after validation and before the save, and the model resolves inside it. When you also pass your own `context:`, the agent's context resolves the model, as in `Agent.chat`.

A `context` block that takes no arguments runs at that point too. One that reads the record's `id`, reads what an `after_create` callback sets, or adds messages to the chat finds an unsaved record. Pass what it needs as an [input](../getting-started/agents.md#runtime-inputs), or as an attribute of the record. A block that saves the chat itself can still read and add them, but that save resolves the model before the context exists, with the global configuration, as in earlier releases.

## Usage Owners Use `with_owner`

`RubyLLM.with_usage_owner` is now `RubyLLM.with_owner`, the same name a chat uses for its own owner. `with_usage_owner` still works and warns through `RubyLLM.deprecator`. RubyLLM 3.0 removes it. `owner:` on one-shot operations does not change. A chat that should always bill the same record can take it directly, and wins over the block:

```ruby
# Before
RubyLLM.with_usage_owner(current_user) { chat.ask "Summarize this thread" }

# After
chat.with_owner(current_user).ask "Summarize this thread"
```

In Rails, name the association that holds the owner instead, so every process that runs the chat bills it:

```ruby
class Chat < ApplicationRecord
  belongs_to :user
  acts_as_chat owner: :user
end
```

RubyLLM defines no `owner` method on your record, so an `owner` association of your own keeps working. Name it to bill it: `acts_as_chat owner: :owner`.

## Read a Conversation Through `messages`

Chats, agents, and `acts_as_chat` records were Enumerable over their messages, so `chat.map`, `chat.count`, and `chat.first` read the conversation. On a record those names already mean something else in Rails, so iterate `messages` instead. `each` and the Enumerable methods built on it still work and warn through `RubyLLM.deprecator`. RubyLLM 3.0 removes them, and chats stop being Enumerable.

```ruby
# Before
chat.each { |message| puts message.content }
chat.map(&:role)

# After
chat.messages.each { |message| puts message.content }
chat.messages.map(&:role)
```

On a record, use its message association, which is `messages` unless you configured another name, such as `acts_as_chat messages: :chat_messages`. It returns your message records and leaves out instructions kept with `persist: false`. The deprecated methods yielded `RubyLLM::Message` objects, including those instructions. Use `chat.to_llm.messages` when you need exactly what they yielded, which is also what the warning on a record names. An agent wrapping a record reads the same way through `agent.chat`.

## Mark the Message That Ends a Cached Prefix

`chat.cache_until_here` marked whichever message happened to be the latest, and on a record with saved messages that meant the latest saved one, not instructions kept with `persist: false`. Mark the message itself instead: pass `cache_until_here:` to `with_instructions`, or call `cache_until_here` on the message. `chat.cache_until_here` still works on chats, agents, and records and warns through `RubyLLM.deprecator`. RubyLLM 3.0 removes it. `with_caching` and `Message#cache_until_here` do not change.

```ruby
# Before
chat.with_instructions(policy).cache_until_here(ttl: "1h")
chat.add_message(role: :user, content: handbook)
chat.cache_until_here

# After
chat.with_instructions(policy, cache_until_here: { ttl: "1h" })
chat.add_message(role: :user, content: handbook).cache_until_here
```

Marking the instructions ends the cached prefix at them. If saved messages follow the instructions on a record, that prefix is shorter than the one `chat.cache_until_here` marked. To keep the old boundary, leave `cache_until_here:` off `with_instructions` and mark the latest saved message instead, through your message association and with the `ttl:` you passed before:

```ruby
chat.with_instructions(policy)
chat.messages.order(:id).last.cache_until_here(ttl: "1h")
```

If your message association has no inverse, call `chat.reload` after marking the message, so a chat you already used sees the boundary.

## Rename Chat Columns Named After New Methods

`acts_as_chat` records gain `code_execution`, `skills`, `file_store`, `with_code_execution`, `with_skills`, `with_file_store`, `with_owner`, `queue`, `queued_messages`, `withdraw`, `join_queued_messages`, `around_join`, `after_file_write`, and the `ruby_llm_chat_files` association in 2.2. A column of your own with one of those names would be hidden behind RubyLLM's method, so reading it would return RubyLLM's setting, usually `nil`, instead of your value. In 2.2, `acts_as_chat` raises `ArgumentError` naming such a column, and any column a RubyLLM reader hides, such as `cost`, `temperature`, or `tools`, when the model loads its columns. Rename such a column before you upgrade, for example a `code_execution` toggle to `runs_code`:

```ruby
rename_column :chats, :code_execution, :runs_code
```

An association named after one of those readers was hidden the same way, so `acts_as_chat` raises for it too. Rename it, keeping its table and columns:

```ruby
# Before
has_many :tools

# After
has_many :chat_tools, class_name: "Tool", foreign_key: :chat_id
```

## Rename Protocol Method Overrides

Applications need no change. These are internal provider and protocol methods, but a provider gem or a custom provider that overrides one must rename its override, because RubyLLM no longer calls the old name. In 2.2 every method that builds part of a request starts with `render_`, every method that reads part of a response starts with `parse_`, and the two capability predicates drop `supports_`:

```ruby
# 2.1
def format_role(role)
  role.to_s
end

def extract_thinking_text(message_data)
  message_data["reasoning"]
end

def supports_provider_file_references?
  false
end

# 2.2
def render_role(role)
  role.to_s
end

def parse_thinking_text(message_data)
  message_data["reasoning"]
end

def provider_file_references?
  false
end
```

* `format_*` is now `render_*`. The ones providers override most are `format_role`, `format_content`, `format_message_content`, `format_image`, `format_document`, `format_video`, `format_thinking`, `format_tool_calls`, and `format_provider_file`.
* `extract_*` is now `parse_*`, for example `extract_usage`, `extract_thinking_text`, `extract_thinking_signature`, `extract_raw_reasoning`, and `extract_server_tool_use`.
* `supports_embedding_media?` is now `embedding_media?`, and `supports_provider_file_references?` is now `provider_file_references?`.

Calls to the shared modules change the same way, so `Protocols::ChatCompletions::Media.format_content` becomes `Protocols::ChatCompletions::Media.render_content`.

A few methods keep their names: `format_cache_option_keys`, `format_for`, `extract_capabilities`, `extract_citations` in Chat Completions, and `extract_tool_calls` in the Anthropic, Cohere, and Converse streams.

## Request Shapes Are No Longer Documented

`error.request_shape` and `RubyLLM::RequestShape`, with its `Part`, `Problem`, `ToolRound`, and `Turn` classes, are no longer part of the documented API. They keep working through 2.x, so code that logs `e.request_shape` or reports `e.request_shape&.to_h` needs no change.

## Deploy Without Mixing Versions

Workers on 2.1 do not claim chats, so they can still overlap with workers on 2.2 while a deploy rolls out. Run the schema upgrade first, then let the new version replace every worker before you rely on claims. Chats that run once all workers are on 2.2 are covered.

Run your tests and deploy.

## Older Upgrade Guides

Use the [2.1 upgrade guide](https://github.com/crmne/ruby_llm/blob/v2.1.1/docs/_reference/upgrading.md), the [2.0 upgrade guide](https://github.com/crmne/ruby_llm/blob/v2.0.0/docs/_reference/upgrading.md), or the [1.16 upgrade guide](https://rubyllm.com/v1/upgrading/) for older releases. See [GitHub releases](https://github.com/crmne/ruby_llm/releases) for the full changelog.
