---
layout: default
title: Persistence with acts_as
nav_order: 7
description: Persist application-owned chats and messages while RubyLLM manages its supporting records.
---

# {{ page.title }}

{{ page.description }}
{: .fs-6 .fw-300 }

After reading this guide, you will know:

* How to add RubyLLM to your `Chat` and `Message` models.
* Which records belong to your application and which RubyLLM manages.
* How persisted usage, tool calls, models, and batches behave.
* How to queue messages from a request while a job runs the chat.
* How to query and encrypt the records RubyLLM writes.
* How to use custom or namespaced chat and message classes.

## Two Application Models

Your application owns the conversation: chats and messages. Those are the records where application concerns such as users, permissions, titles, content, retention, and attachments belong.

```ruby
# app/models/chat.rb
class Chat < ApplicationRecord
  acts_as_chat

  belongs_to :user, optional: true
end

# app/models/message.rb
class Message < ApplicationRecord
  acts_as_message

  validates :role, presence: true
end
```

That is the complete application-facing persistence setup. There is no `Model`, `ToolCall`, `UsageEntry`, or `Batch` model to add to `app/models`.

`acts_as_chat` gives the record the chat's readers, such as `cost`, `temperature`, and `tools`. A column of yours with one of those names would be hidden behind them, so the model raises `ArgumentError` naming the column when it loads its columns. Rename the column to fix it.

RubyLLM owns eight supporting tables under the `ruby_llm_` prefix:

* `ruby_llm_models` for the model registry.
* `ruby_llm_tool_calls` for provider tool requests and their result links.
* `ruby_llm_usages` for retry- and cancellation-safe cost and usage tracking.
* `ruby_llm_batches` for provider-side batch state.
* `ruby_llm_mcp_credentials` for encrypted MCP OAuth credentials.
* `ruby_llm_provider_files` for the provider uploads of stored attachments.
* `ruby_llm_queued_messages` for user messages waiting to join a chat.
* `ruby_llm_chat_files` for the files of chats with [files]({% link _core_features/file-stores.md %}#files-in-rails).

They are regular tables installed by migrations, not a Rails engine. Each has a record class under `RubyLLM::ActiveRecord` that you can read and query like any model; [Querying RubyLLM's Records](#querying-rubyllms-records) shows how. RubyLLM writes the rows, so use the public RubyLLM APIs described below to change them.

Their shared abstract base, `RubyLLM::ActiveRecord::Record`, inherits the default database connection. If your chats and messages use a secondary database, [configure the shared connection]({% link _advanced/rails-advanced-config.md %}#using-a-secondary-database) so all related tables stay together.

Do not validate message content as always present. Streaming creates an empty assistant message before content arrives, and a valid assistant message can contain tool calls without text.
{: .warning }

## Working with Persisted Chats

An `acts_as_chat` record exposes the regular chat API and persists transcript changes automatically:

```ruby
chat = Chat.create!(model: "{{ site.models.default_chat }}", user: current_user)

response = chat.ask "What is the capital of France?"

response.content          # => "The capital of France is Paris."
chat.messages.last.content
chat.messages.count       # => 2
```

The flow saves the user message, creates an assistant message, performs the provider operation, and fills the assistant message on success. If the operation fails before producing a useful message, RubyLLM removes the empty assistant record. Usage already incurred by a retry or cancellation remains in the usage ledger.

Use `add_message` to append an existing message without making a provider request. It accepts an attributes Hash, a `RubyLLM::Message`, or a persisted message record and returns a new record in this chat:

```ruby
chat.add_message(role: :user, content: "Keep this context for the next request.")
chat.add_message(previous_chat.messages.first)
```

The original record remains in its conversation. Copying transcript content does not create a new provider usage entry.

System instructions are messages too:

```ruby
chat.with_instructions("You are a concise Ruby expert.")
chat.with_instructions("Use short bullet points.", append: true)

chat.messages.where(role: :system)
```

Runtime-only settings such as fallbacks, tools, temperature, and callbacks live on the memoized `to_llm` chat. Reapply them after loading a fresh record, or define them in an [Agent]({% link _getting_started/agents.md %}).

```ruby
chat.with_fallbacks("{{ site.models.openai_mini }}", "{{ site.models.anthropic_haiku }}")
chat.with_temperature(0.2)
chat.ask "Summarize this conversation."
```

### Resuming Long Responses

A [long response]({% link _getting_started/chat.md %}#long-responses) saves its progress each time Gemini pauses: the assistant record holds the answer so far, its usage rows, and the newest token in `continuation`. If the process dies before the answer finishes, run the chat again and it continues from that point:

```ruby
class ChatResponseJob < ApplicationJob
  retry_on RubyLLM::ServiceUnavailableError

  def perform(chat_id)
    Chat.find(chat_id).with_max_output_tokens(262_144).complete(&:broadcast)
  end
end
```

The finished answer replaces the record's content and clears `continuation`. Reapply the same output budget and runtime settings, because Gemini rejects a token when the request changes.

## Model Storage

The chat belongs to a model record in RubyLLM's internal registry. The familiar readers still expose the provider-facing identity:

```ruby
chat = Chat.create!(model: "{{ site.models.openai_standard }}")

chat.model_id             # => "{{ site.models.openai_standard }}"
chat.provider             # => "openai"
chat.model                # => #<RubyLLM::ActiveRecord::Model ...>
chat.model.context_window
```

The registry itself is persisted internally. Query and refresh it through `RubyLLM.models`:

```ruby
RubyLLM.models.find("{{ site.models.openai_standard }}", provider: :openai)
RubyLLM.models.by_provider(:anthropic)
RubyLLM.models.refresh
```

There is no application-owned `Model` class or configurable registry model class. `acts_as_chat` defines the `model` association against RubyLLM's private record, preserving referential integrity without putting provider metadata in your application models.

On a message, `model` returns the ID from the last successful provider attempt, and `provider` that attempt's provider. `model_info` looks up that ID in the registry:

```ruby
response.model           # => "{{ site.models.openai_standard }}"
response.provider        # => "openai"
response.model_info.name
```

Both readers return `nil` when the message has no recorded model. `model_info` also returns `nil` if the model is no longer in the registry.

If your message table has a `finish_reason` column, the record also exposes `stopped?`, `truncated?`, `tool_call_stop?`, and `content_filtered?`, with the same meanings as a plain message:

```ruby
response.reload.truncated? # => true if a token limit stopped the response
```

## Cost and Usage Tracking

Usage belongs to provider work, not to the transcript. RubyLLM therefore persists one normalized entry for every physical attempt, including automatic retries and cancelled streams that never produced a message.

```ruby
response = chat.ask "Explain Ruby fibers."

response.tokens.input    # aggregate of the attempts that produced it
response.tokens.output
response.cost.total
chat.tokens.input         # includes retries and cancelled attempts
chat.cost.total           # includes retries and cancelled attempts
```

An entry links to the message it produced when there is one. A failed retry or a cancelled generation links only to the chat. Destroying a chat or a message keeps its entries and clears the link, so spend you sum from the ledger stays the same. `acts_as_chat` and `acts_as_message` add a `ruby_llm_usages` association over those rows, with `provider`, `model`, `status`, the token buckets, and `total_cost`, so you can sum spend in SQL. Each attempt also fires a `usage.ruby_llm` event. `chat.tokens` and `chat.cost` remain the value objects.

Token buckets and cost components are numeric columns in `ruby_llm_usages`; cost details are not stored as JSON. This freezes the price calculated when an attempt finishes and keeps the ledger suitable for database aggregation. The 2.0 runtime reads this ledger only; the 2.0 upgrade moves 1.16 message tokens into it before removing the old columns.

Name the association that holds a chat's owner, and every attempt the chat makes is attributed to it. Its usage rows keep both the chat and owner associations. One-shot operations write to the same ledger, with no chat, and accept `owner:`, or take the owner of a surrounding `RubyLLM.with_owner` block. Query an owner's spend through its own association:

```ruby
class Chat < ApplicationRecord
  belongs_to :user
  acts_as_chat owner: :user
end

RubyLLM.with_owner(current_user) do
  RubyLLM.transcribe("memo.m4a")
  RubyLLM.paint("a paper boat in the rain", owner: current_user.account)
end

class User < ApplicationRecord
  has_many :ruby_llm_usages, as: :owner, class_name: "RubyLLM::ActiveRecord::Usage", dependent: :nullify
end

current_user.ruby_llm_usages.sum(:total_cost)
```

See [Cost and Usage Tracking]({% link _core_features/cost-and-usage-tracking.md %}) for owner rules, entry statuses, incomplete totals, cancellation behavior, and instrumentation.

## Tools

Tools remain ordinary Ruby classes:

```ruby
class Weather < RubyLLM::Tool
  description "Gets current weather for a city"
  parameter :city

  def execute(city:)
    "Sunny in #{city}"
  end
end

chat.with_tools(Weather)
chat.ask "What is the weather in Berlin?"
```

RubyLLM persists provider tool requests in `ruby_llm_tool_calls` and exposes `RubyLLM::ToolCall` values from the message:

```ruby
message = chat.messages.find(&:tool_call?)
tool_call = message.tool_calls.first

tool_call.id
tool_call.name
tool_call.arguments
message.tool_results
```

The tool result itself is an application-owned message with the `tool` role. The tool-call row preserves the provider request and links it to that result message.

## Queued Messages

A message sent while a job runs the chat can't join the transcript yet: the reply is mid-stream, or a tool round still owes its results. Whenever a run holds the chat, `ask_later` stores the message in `ruby_llm_queued_messages` instead, and the process that runs the chat takes it at its next step. The [Queueing Messages]({% link _advanced/agentic-workflows.md %}#queueing-messages) guide explains when messages join; on a persisted chat the rules are the same, across processes. So a controller saves every message the same way, and enqueues the job that answers it:

```ruby
class MessagesController < ApplicationController
  def create
    @chat = Chat.find(params[:chat_id])
    @chat.ask_later(params[:content])
    ChatResponseJob.perform_later(@chat.id)

    redirect_to @chat
  end
end
```

A run that ends looks for messages that arrived once it has let the chat go, and starts another loop for them, so a message never waits on a run that was about to end. A job that finds the chat running returns at once. Have it try again later for the case where the run holding the chat died, and its claim has to expire first:

```ruby
class ChatResponseJob < ApplicationJob
  def perform(chat_id)
    chat = Chat.find(chat_id)
    chat.complete(&:broadcast)
    retry_job wait: 1.minute if chat.running?
  end
end
```

`queue` puts a message in the queue whether or not a run holds the chat, and takes options `ask_later` doesn't. A message queued with `steer: false` waits for the turn to end, and `sender` records who sent it:

```ruby
@chat.queue(params[:content], steer: false, sender: Current.user)
```

`queue` returns a `RubyLLM::ActiveRecord::QueuedMessage` record with `content`, `attachments`, `sender`, `queued_at`, and `steer?`. `sender` is a polymorphic association to any record. Give your message model a `sender` association, and the message a queued one becomes is saved with its sender:

```ruby
class Message < ApplicationRecord
  acts_as_message
  belongs_to :sender, class_name: "User", optional: true
end
```

A sender the association can't hold, a record of another class or one whose class was renamed since it was queued, is dropped: the message joins without it. Make the association polymorphic to keep senders of any class.

Attachments are stored with Active Storage and move to the message the queued message becomes, without uploading them again. Messages queued with `steer: false` wait for the next `complete`, so a job that finishes its turn with some waiting should enqueue itself again:

```ruby
self.class.perform_later(chat_id) if chat.queued_messages.any? && !chat.waiting?
```

`queued_messages` returns the waiting records, oldest first, ready to render. `withdraw` takes one back and deletes its attachments:

```ruby
chat.queued_messages.each { |queued| render queued }
chat.queued_messages.find(params[:id]).withdraw # => true, or false once the chat took it
```

`chat.withdraw(queued)` does the same by record or id. Taking and withdrawing each delete the row, and only the process whose delete succeeds goes on, so a message joins once or is withdrawn, never both. Destroying a chat destroys its queued messages.

`around_join` runs inside the transaction that creates the message record and deletes the queued row. Pass attributes to `join.call` and the message is saved with them, so a column of your own is set before anyone sees the message:

```ruby
class ChatAgent < ApplicationAgent
  around_join { |queued, join| join.call(steered: queued.steer?) }
end

ChatAgent.find(chat_id).complete(&:broadcast)
```

Without an agent, call `around_join` on the chat record in your job, before `complete`.

Attributes from nested `around_join` blocks merge, inner ones last, and win over the sender RubyLLM fills in. When the block raises, the transaction rolls back: the message is not created and the row stays queued. When it never calls `join`, the row is deleted, its attachments with it. `join_queued_messages` returns the message records.

## Batches

Submitting persisted chats automatically stores the provider batch state internally:

```ruby
chats = tickets.map do |ticket|
  Chat.create!(model: "{{ site.models.anthropic_haiku }}").ask_later(ticket.body)
end

batch = RubyLLM.batch(chats)
BatchPollJob.perform_later(batch.id)
```

Look the batch up with the public value API from another process:

```ruby
batch = RubyLLM::Batch.find(batch_id)
batch.refresh

if batch.complete?
  batch.messages # appends each result to its persisted chat
end
```

No application `Batch` model is required. See [Batch Processing]({% link _advanced/batches.md %}) for polling and multi-round tool workflows.

## Querying RubyLLM's Records

Every table RubyLLM owns has a record class you can query like your own models:

| Table | Record class |
| --- | --- |
| `ruby_llm_models` | `RubyLLM::ActiveRecord::Model` |
| `ruby_llm_tool_calls` | `RubyLLM::ActiveRecord::ToolCall` |
| `ruby_llm_usages` | `RubyLLM::ActiveRecord::Usage` |
| `ruby_llm_batches` | `RubyLLM::ActiveRecord::Batch` |
| `ruby_llm_mcp_credentials` | `RubyLLM::ActiveRecord::MCPCredential` |
| `ruby_llm_provider_files` | `RubyLLM::ActiveRecord::ProviderFile` |
| `ruby_llm_queued_messages` | `RubyLLM::ActiveRecord::QueuedMessage` |
| `ruby_llm_chat_files` | `RubyLLM::ActiveRecord::ChatFile` |

Their columns are the ones the install generator creates, and each class's API documentation describes its associations and columns.

Sum this month's spend per user from the usage ledger:

```ruby
RubyLLM::ActiveRecord::Usage
  .where(owner_type: "User", created_at: Time.current.all_month)
  .group(:owner_id)
  .sum(:total_cost)
# => {1 => 0.0421, 7 => 1.2093}
```

`total_cost` is `nil` for an attempt RubyLLM could not price, and `sum` skips it. Group by `provider`, `model`, `operation`, or `status` the same way, or call `tokens` and `cost` on a row for the value objects.

List the tools a chat called, and the ones still waiting for a result or an approval:

```ruby
calls = RubyLLM::ActiveRecord::ToolCall.where(message: chat.messages)

calls.pluck(:name, :arguments) # => [["weather", {"city" => "Berlin"}]]
calls.where(result_id: nil)
calls.where(approval: "pending")
```

A message reaches its own calls through `ruby_llm_tool_calls`, and `to_llm` turns a row into a `RubyLLM::ToolCall`.

Find messages that are still queued, across chats:

```ruby
RubyLLM::ActiveRecord::QueuedMessage.where(sender: current_user).includes(:chat)
RubyLLM::ActiveRecord::QueuedMessage.where(steer: false).where(created_at: ...10.minutes.ago)
```

Read these records, but leave writing them to RubyLLM. Creating, updating, or deleting rows yourself can count an attempt twice, lose an approval, or hand a queued message to two processes. Use `queue` and `withdraw`, `approve` and `decline`, `RubyLLM::Batch`, and the MCP server's `deauthorize` to change them.

You can still add your own scopes and columns. Declare them when the application prepares, since RubyLLM's classes live in the gem:

```ruby
# config/initializers/ruby_llm.rb
Rails.application.config.to_prepare do
  RubyLLM::ActiveRecord::Usage.scope :this_month, -> { where(created_at: Time.current.all_month) }
end
```

### Encrypting Records

MCP credentials are always encrypted with [Active Record encryption](https://guides.rubyonrails.org/active_record_encryption.html), so an application that uses MCP authorization needs encryption keys:

```bash
bin/rails db:encryption:init
```

You can encrypt other columns the same way you would your own. A column RubyLLM looks up by value, such as a provider file id or a provider batch id, needs `deterministic: true` to stay queryable:

```ruby
Rails.application.config.to_prepare do
  RubyLLM::ActiveRecord::ProviderFile.encrypts :file_id, deterministic: true
end
```

Active Record cannot read a plain-text value from an encrypted column. When the table already has rows, turn on `config.active_record.encryption.support_unencrypted_data` and `config.active_record.encryption.extend_queries` while you encrypt them once with `RubyLLM::ActiveRecord::ProviderFile.find_each(&:encrypt)`, as the Rails guide describes.

## Attachments and Structured Output

`acts_as_message` declares `has_many_attached :attachments` when Active Storage is loaded. Files passed to `ask` are persisted with the user message. In a controller action, check that an upload parameter is a file before passing it to `ask`:

```ruby
uploaded_file = params[:uploaded_file]
return head :bad_request unless uploaded_file.is_a?(ActionDispatch::Http::UploadedFile)

chat.ask "What is in this file?", with: uploaded_file
```

An upload field can arrive as a String, Array, or Hash. Strong parameters permit Strings, so permitting the field does not prove that it contains a file. Validate every entry when accepting multiple uploads. See [Attachment Security]({% link _core_features/attachments.md %}#attachment-security) for how RubyLLM handles file paths and URLs.

You can also pass stored attachments that the current user is authorized to access:

```ruby
chat.ask "Compare these", with: project.documents
```

Stored files stay in Active Storage until a request needs their bytes. Loading a chat, checking `waiting?`, or listing `pending_questions` downloads nothing, and each file downloads once, when a request first sends it. RubyLLM takes the file's type from the blob's content type.

Files too large to send inline are [uploaded to the provider]({% link _core_features/files.md %}#large-chat-attachments), and RubyLLM records each upload of a blob in `ruby_llm_provider_files`. A chat loaded later, in any process, sends the provider's copy instead of downloading and uploading the file again. The first time a process reuses a copy, RubyLLM asks the provider whether it still has it, and uploads the file again when it is missing or expired. Uploads belong to the account that made them, so a chat that switches to another API key, project, or storage bucket uploads its own copy. Purging a blob deletes its records.

Structured output is stored as JSON text in the application message content:

```ruby
class PersonSchema < Schematist::Schema
  string :name
  integer :age
end

response = chat.with_schema(PersonSchema).ask "Generate a person"
response.parsed                  # => {"name" => "Ada", "age" => 36}
response.content                 # => '{"name":"Ada","age":36}', what the row stores
chat.messages.last.parsed        # the same Hash, read back from the record
```

## Compaction Summaries

A chat with [compaction]({% link _core_features/chat-request-control.md %}#compacting-long-conversations) stores each summary RubyLLM writes as a message row: an assistant message whose `content` holds the summary and whose `raw_content` marks it, with its usage linked like any other response. No column is added, so a model that encrypts `content` encrypts the summary too. `Agent.find` and a reloaded chat send the latest summary in place of the turns it covers, so a summary is written once and reused by every process. Every earlier message keeps its row.

Leave compaction messages out where people read the conversation. The chat UI generator's views do:

```ruby
chat.messages.reject(&:compaction?)
```

## Separate User and LLM Transcripts

The association passed to `acts_as_chat` is the transcript RubyLLM persists and sends to providers. Point it at a separate association when your user-visible transcript has different retention, compaction, moderation, or redaction rules:

```ruby
class Conversation < ApplicationRecord
  has_many :messages

  acts_as_chat messages: :llm_messages,
               message_class: "LlmMessage"
end
```

Your UI can render `conversation.messages` while RubyLLM works with `conversation.llm_messages`.

## Custom and Namespaced Models

Only the chat/message association needs mapping:

```ruby
class Conversation < ApplicationRecord
  acts_as_chat messages: :chat_messages,
               message_class: "ChatMessage"
end

class ChatMessage < ApplicationRecord
  acts_as_message chat: :conversation,
                  chat_class: "Conversation"
end
```

Specify the foreign key when Rails cannot infer it:

```ruby
module Support
  class Conversation < ApplicationRecord
    acts_as_chat messages: :entries,
                 message_class: "Support::Entry",
                 messages_foreign_key: :conversation_id
  end

  class Entry < ApplicationRecord
    acts_as_message chat: :conversation,
                    chat_class: "Support::Conversation",
                    chat_foreign_key: :conversation_id
  end
end
```

Internal usage and tool-call references are polymorphic, so custom names and primary-key types do not require matching application models for RubyLLM's supporting records.

## Extending Your Models

Chats and messages remain normal ActiveRecord models:

```ruby
class Chat < ApplicationRecord
  acts_as_chat

  belongs_to :user
  has_many :favorites, dependent: :destroy

  scope :recent, -> { order(updated_at: :desc) }

  def summary
    messages.last(2).map(&:content).join(" … ")
  end
end
```

Keep transcript content and application relationships in these models. Read cost and usage from [RubyLLM's records](#querying-rubyllms-records) or the `usage.ruby_llm` event instead of copying them into your own tables.

## Next Steps

* [Cost and Usage Tracking]({% link _core_features/cost-and-usage-tracking.md %}) - understand attempts, retries, cancellations, and incomplete totals.
* [Streaming with Hotwire/Turbo]({% link _advanced/rails-streaming.md %}) - broadcast persisted responses in real time.
* [Generators and App Conventions]({% link _advanced/rails-generators.md %}) - see exactly what installation creates.
* [Model Registry]({% link _reference/models.md %}) - inspect and refresh the internal registry through the public API.
