# Upgrade to 2.3

<p class="fs-6 fw-300">Move a RubyLLM 2.2 application to 2.3, one release at a time.</p>

After reading this guide, you will know:

* How RubyLLM upgrades move from one release to the next.
* How to upgrade a 2.2 application and its Rails schema to 2.3.
* Which usage rows music generation, searches, and fetches write, and how the upgrade lets your ledger accept them.
* Which option replaces `vertexai_service_account_key`, and how `config.price` takes prices in the shape of `model.pricing`.
* What an `around_tool_call` block that skips a call now answers with.
* Which errors cut-off streams, failed downloads, spent quotas, and gateway statuses raise.
* What `with_compaction` and `compact` do on providers that can't compact themselves.
* What changes for fallbacks, costs, deprecated models, cancelled chats, unreadable attachments, and rich text content.

This guide covers **2.2 to 2.3**. Coming from 2.1? Follow the [2.2 upgrade guide](https://github.com/crmne/ruby_llm/blob/v2.2.3/docs/_reference/upgrading.md) with RubyLLM 2.2 first.

## One Release at a Time

Each release ships the upgrade steps for the changes since the previous release. When a release changes the Rails schema, `bin/rails generate ruby_llm:upgrade` generates the migrations that take your database from the previous release to the current one. The next release replaces that generator with its own.

To move across several releases, upgrade to each one in turn. Deploy it, run its upgrade, and resolve its deprecation warnings before you continue. Each release's upgrade guide stays in the repository at that release's tag.

## Finish the 2.2 Upgrade

2.3 does not include the 2.2 upgrade generator. Run it while your application still runs 2.2, in every environment, and keep the migration it generated in `db/migrate`.

## Update the Gem

Require 2.3 in your `Gemfile`, so the update stops at this release:

```ruby
gem "ruby_llm", "~> 2.3.0"
```

Then update it in your development branch:

```bash
bundle update ruby_llm
```

Plain Ruby applications rename the two options 2.3 removes, as [Vertex AI Takes One Credentials Option](#vertex-ai-takes-one-credentials-option) and the section on `config.price` show, and read the behavior changes below. Rails applications also upgrade their schema.

## Upgrade the Rails Schema

Rails applications generate and run the 2.3 upgrade:

```bash
bin/rails generate ruby_llm:upgrade
bin/rails db:migrate
```

The migration changes only RubyLLM's own tables, so the generator takes no model names.

It adds a nullable `source_blob_key` column to `ruby_llm_chat_files`. It names the Active Storage blob each attached file came from, so a file the model edited stays with its attachment in later jobs, and the original is not kept again as a numbered copy such as `report-2.txt`. See [Files in Rails](../core-features/file-stores.md#files-in-rails).

Until the column exists, attachments are kept as they were in 2.2. Files kept before it have no source. RubyLLM finds each of them as before, by the blob it shares with its attachment or by its name and content, and records the attachment's blob the first time it does, so from then on the file stays with its attachment. A file the model already edited before then matches nothing, and its attachment is kept again under a numbered name, as it was in 2.2.

It adds a nullable `background_result` reference to `ruby_llm_tool_calls`. It links a call to a tool that [runs in the background](../tools/tool-execution.md#running-a-tool-call-in-the-background) to its first result, which says the call is running, while `result` links the result the call ends with. Until the reference exists, a background tool's task pauses a persisted chat, as any other task does.

It also replaces the check constraint the install generator put on `ruby_llm_usages.operation`, so the table accepts the `composition`, `search`, and `fetch` rows that [music generation](#music-generation-writes-usage-rows) and [searches and fetches](#searches-and-fetches-write-usage-rows) write.

The migration changes no existing data, and it skips what your database already has, so it is safe on an application that followed `main` between releases. Run it before deploying 2.3.

## Music Generation Writes Usage Rows

Each [`RubyLLM.compose`](../getting-started/music-generation.md) call writes a usage row with `operation` set to `composition`. The 2.3 upgrade migration widens the check constraint on `operation` that the install generator created. It also replaces any other check that starts with such a list of known operations, which it can't tell apart from that one, and that includes a condition you added after the list. Read your own checks on `operation` before upgrading, and restore what you still need. Checks in other shapes stay as they are. The migration then tries a row for each new operation, and if the database still refuses one, the migration says so and names your constraints. Without that fix, RubyLLM only logs a warning for each composition and the call goes on without its row.

If the migration reports a check of your own, widen it in a new migration. Keep the name your database gave it and any conditions of your own in the new expression:

```ruby
class AllowNewUsageOperations < ActiveRecord::Migration[8.1]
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

Queries that sum or group `ruby_llm_usages` by `operation` meet the new values once your application composes, searches, or fetches.

## Searches and Fetches Write Usage Rows

[Web searches and page fetches](../getting-started/web-search.md) write usage rows with `operation` set to `search` and `fetch`. The 2.3 upgrade migration widens the install generator's check on `operation` to accept them, under the rules [Music Generation Writes Usage Rows](#music-generation-writes-usage-rows) describes. If a check of your own still refuses them, widen it with the migration shown there, then search once and check that the row appears.

Until the check accepts them, RubyLLM logs a warning for each search or fetch and the call goes on unrecorded.

## Vertex AI Takes One Credentials Option

`config.vertexai_credentials` takes a Google credentials JSON of type `service_account`, `authorized_user`, or `external_account`, with the limits [Vertex AI Authentication](configuration-providers.md#vertex-ai-authentication-configuration) lists. It replaces `config.vertexai_service_account_key`, which is gone, so setting it raises `NoMethodError`. A service account key without a `type` still works. Rename the option:

| Removed | Replacement |
| --- | --- |
| `config.vertexai_service_account_key = x` | `config.vertexai_credentials = x` |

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

## A Skipped Tool Call Takes the Block's Value

In 2.2.3 and earlier, an `around_tool_call` block that never called `run` skipped the tool, and the model read `{"error": "The lookup_order call did not run."}` whatever the block returned. Now a value the block returns, other than `nil`, becomes the call's result, as if the tool had returned it. A block that skips with a bare `next`, or with `yield if ...` in an agent method, still returns `nil`, and nothing changes for it. Check blocks that skip a call and end on another expression, such as a logger call: its value, `true` for a logger, now reaches the model as the result. End those on `nil`, or on the result you mean. A block that calls `run` keeps the tool's result, as before. See [Wrapping Tool Calls](../core-features/chat-callbacks.md#wrapping-tool-calls).

An error the block rescues changes what the model reads too. When the tool raises inside `run` and the block rescues the error, the model used to read that the call did not run, and called the tool again. It now reads the error, such as `{"error": "printer offline"}`.

## Streams Cut Off Before Their Answer Raise

A stream that delivered text and then closed before the provider's finish event returned the partial text as a finished message whose `finish_reason` was `nil`. Streams through the `:interactions` protocol and Mistral's conversation and server tool streams raised a plain `RubyLLM::Error` instead. Every stream cut off after its first event now raises `RubyLLM::ConnectionError`, so any [fallbacks](../advanced/error-handling.md#model-fallbacks) you configured take over. A stream that closes before any event arrives still raises a plain `RubyLLM::Error`, which fallbacks without `on:` don't catch. Your streaming block still receives the chunks that arrived; keep them there if you need the partial text. Code that checked for a `nil` `finish_reason` after a stream should rescue `RubyLLM::ConnectionError` instead.

Streamed transcriptions from OpenAI, Azure, Mistral, and GPUStack follow the same rule. A transcription stream that closed before its final event returned the partial transcript without usage. It now raises `RubyLLM::ConnectionError`.

A provider gem that reuses a built-in protocol needs no change, because each protocol recognizes its own end event, such as `[DONE]` or `response.completed`. A provider gem with a protocol of its own that streams through RubyLLM's shared streaming must give the chunk that ends each answer a `finish_reason`, or the stream raises.

Streamed transcriptions from Deepgram, ElevenLabs, Google Live, Meta, MiniMax, and xAI, and Mistral's streamed speech, raised a plain `RubyLLM::Error` when their stream ended before its final event. They now raise `RubyLLM::ConnectionError` too. `rescue RubyLLM::Error` keeps working.

## Downloads and WebSockets Raise RubyLLM Errors

Downloading a URL attachment, or the file of a generated image or video, now raises RubyLLM's errors. A host that does not answer raises `RubyLLM::ConnectionError`, and a failed status raises `RubyLLM::Error` with the `response`, where it raised a Faraday error such as `Faraday::ResourceNotFound` before. Replace those Faraday classes in your `rescue` lists.

Streamed transcription over WebSockets follows the same rule. A connection that is refused, drops, times out, or fails TLS raises `RubyLLM::ConnectionError`, where it raised `Errno::ECONNREFUSED`, `SocketError`, `OpenSSL::SSL::SSLError`, or a plain `RubyLLM::Error` before. A handshake the provider refuses raises the class of its HTTP status, such as `RubyLLM::UnauthorizedError`. Replace the Ruby classes in your `rescue` lists.

## A Spent Quota Raises PaymentRequiredError

OpenAI answers HTTP 429 with the error code `insufficient_quota` when an account has spent its quota. In 2.2 that raised `RubyLLM::RateLimitError`, so RubyLLM retried the request and then moved on to a fallback. It now raises `RubyLLM::PaymentRequiredError`, as a 402 does, and the request is sent once. Hetzner's spending cap raises it too.

`with_fallbacks` without `on:` no longer falls back on a spent quota. To keep that, name the error:

```ruby
chat.with_fallbacks(
  "<%= site.models.openai_mini %>",
  on: [*RubyLLM::Fallback::DEFAULT_ERRORS, RubyLLM::PaymentRequiredError]
)
```

Code that rescued `RubyLLM::RateLimitError` to notice a spent quota rescues `RubyLLM::PaymentRequiredError` instead. See [Model Fallbacks](../advanced/error-handling.md#model-fallbacks).

## Gateway Statuses Raise ServiceUnavailableError

HTTP 408 and 520 to 524, the statuses Cloudflare gives for a provider it cannot reach, raised a plain `RubyLLM::Error` and were sent once. They now raise `RubyLLM::ServiceUnavailableError`, so RubyLLM [retries](../advanced/error-handling.md#automatic-retries) them and your fallbacks take over. On Bedrock, 408 raises `RubyLLM::ServiceUnavailableError` and 424 raises `RubyLLM::ServerError`. `rescue RubyLLM::Error` keeps working. A request that used to fail at once now takes the time of its retries before it raises.

A response with status 200 whose body RubyLLM cannot read, such as a proxy's sign-in page, raised `NoMethodError` or `TypeError`. It now raises `RubyLLM::Error` with the `response`.

## Callback Errors Reach the Caller

With `with_fallbacks`, an error raised in a message callback such as `after_message`, or in a fallback callback, used to count as a failure of the model. The chat kept the reply it had, asked the next model, and stored a second, billed answer. The error now reaches the caller, as it does without fallbacks, and no fallback model runs. An error `before_request` raises still falls back, because that callback runs inside the provider request.

Rescue inside the callback what the chat should survive:

```ruby
chat.after_message do |message|
  Audit.record(message)
rescue Audit::Unavailable => e
  Rails.logger.warn(e.message)
end
```

See [Model Fallbacks](../advanced/error-handling.md#model-fallbacks).

## Deprecated Models Log a Warning

Resolving a model its provider deprecated now logs a warning, once per model per process, with the shutdown date when the registry knows it. Nothing else changes for the request. Set `config.model_deprecation_behavior` to `:silence` to turn the warning off, or to `:raise` to raise `RubyLLM::DeprecationError`, for example in your test suite:

```ruby
RubyLLM.configure do |config|
  config.model_deprecation_behavior = Rails.env.test? ? :raise : :warn
end
```

See [When a Model Is Deprecated](models.md#when-a-model-is-deprecated).

## Costs That Change

`model.cost_for(tokens)` no longer returns the amount the provider reported for the original request. It prices the tokens with the model you call it on, so comparing models gives each its own cost. `response.cost` and `chat.cost` still use the reported amount. Tokens that carry only a reported amount have nothing to price, so their `cost_for` total is `nil`.

Several costs that were missing or wrong are now what the provider bills, so totals in your reports can move:

* ElevenLabs, Deepgram, and xAI speech count their characters, and ElevenLabs speech has a cost where it had `nil`.
* Streamed ElevenLabs, Deepgram, and xAI transcriptions count their billed seconds, as the same calls without a block do.
* Mistral transcriptions count the audio seconds Mistral bills.
* Gemini and Vertex AI transcriptions move cached input from `tokens.input` to `tokens.cache_read`.
* Gemini image output is priced at the image rate, and text and thinking output at the text rate.
* Tokens Anthropic's advisor tool spends are priced at the advisor model's rates, and get a usage entry of their own with the advisor as its model, on Anthropic and on Bedrock.
* Above a long-context threshold, thinking already counted in output is not charged again.
* A message rebuilt from `to_h` is priced at the provider it names. When that provider lacks the model, its cost is unknown.

See [Pricing Usage Yourself](../core-features/cost-and-usage-tracking.md#pricing-usage-yourself).

## Compaction Works on Every Provider

`with_compaction` used to ask only Anthropic, OpenAI, and Azure to compact, and every other provider ignored it. Now RubyLLM writes a summary itself wherever the provider can't compact with every option you gave, and adds it to `chat.messages` as an assistant message whose `compaction?` is `true`, persisted like any other message. Its request is billed and recorded in the usage ledger. See [Compacting Long Conversations](../core-features/chat-request-control.md#compacting-long-conversations).

* Where you render `chat.messages` to people, leave compaction messages out with `reject(&:compaction?)`: RubyLLM's summaries and the empty messages `compact` gets from OpenAI, Azure, xAI, and Ollama. Rails message records answer `compaction?` too. The chat UI generator's views leave them out; regenerate them, or add the `reject` to yours. A provider compaction message saved by 2.2 has no mark, so `compaction?` is `false` for it.
* OpenRouter's context-compression plugin and vLLM's prompt truncation on GPUStack are no longer what `with_compaction` sends. To keep them, send them yourself: `with_provider_options(plugins: [{ id: "context-compression" }])` on OpenRouter, `with_provider_options(truncate_prompt_tokens: 50_000, truncation_side: "left")` on GPUStack, and remove `with_compaction` from those chats.
* With `instructions:`, OpenAI and Azure now get RubyLLM's summary, which follows them, instead of dropping them.
* `compact` no longer raises `RubyLLM::Error` on providers without a compaction endpoint: it writes RubyLLM's summary, or returns `nil` when there is nothing older than the latest turn.
* RubyLLM's compaction messages can land between the tool rounds of a turn, not only after its answer, and one that only records the tool results it leaves out has no text. `reject(&:compaction?)` leaves both out.
* Where RubyLLM writes the summary, a request the provider refuses as too long no longer raises `RubyLLM::ContextLengthExceededError` at once: RubyLLM summarizes everything before the latest turn and sends it once more, and raises the first refusal only when that can't help.

## Cancel Stops a Chat That Waits on a Person

In 2.2, `cancel` on a chat that waited for an approval or an answer did nothing: its tool calls stayed open, and a later approval ran the tool. Now the next `complete` raises `RubyLLM::CancelledError` and closes those calls as unfinished, as it does for other cancellations, and the chat takes a new message.

Cancelling a chat also stops an agent or chat one of its tools runs. In 2.2 a subagent kept making requests until it was done. It now stops at its own next check. See [Cancelling a Stream](../core-features/streaming.md#cancelling-a-stream).

## A Message Refuses an Attachment It Cannot Read

In 2.2, `ask` and `ask_later` on a persisted chat dropped an attachment that could not be read, such as a URL that answered 503, logged a warning, and sent the message without it. They now raise the error from reading the file, as a plain chat does, and store nothing. Rescue it where you take the upload, and tell the person the file did not arrive.

## Model Text in Rich Text Content Is Stored as Text

With `has_rich_text :content` on your message model, Action Text read a reply or a tool result as HTML and dropped everything in it that looked like a tag. RubyLLM now escapes text from the model and from tools before it assigns it, so it displays and reads back as it was written. If your views relied on HTML in a reply rendering as markup, it now shows as text. A user's message is assigned as before. Rows saved before the upgrade keep what they have.

## Agent Contexts Run Before the Record Is Saved

`Agent.create` and `Agent.create!` used to apply the agent's `context` after saving the record, so the chat's model resolved with the global configuration. They now apply it after validation and before the save, and the model resolves inside it. When you also pass your own `context:`, the agent's context resolves the model, as in `Agent.chat`.

A `context` block that takes no arguments runs at that point too. One that reads the record's `id`, reads what an `after_create` callback sets, or adds messages to the chat finds an unsaved record. Pass what it needs as an [input](../getting-started/agents.md#runtime-inputs), or as an attribute of the record. A block that saves the chat itself can still read and add them, but that save resolves the model before the context exists, with the global configuration, as in earlier releases.

## Agents Send Instructions Set After `find`

Instructions set with `with_instructions` on a chat loaded with `Agent.find` were saved but never sent: the model kept getting the agent's own. They are now sent. Check code that calls `with_instructions` on a found agent's chat and relied on the agent's instructions staying in force.

An agent subclass now inherits its parent's `description`, as it inherits the other macros, so the subclass [used as a tool](../getting-started/agents.md) describes itself with that text and not with a generic one. Give the subclass its own `description` to replace it.

## `run_code` Takes Only the Program With One Language

When [code execution](../advanced/code-execution.md#languages) allows one language, `run_code` no longer has a `language` parameter, and every call runs in that language. Approval screens and logs that read `tool_call.arguments["language"]` find nothing there for those chats. With several languages, a call that names none gets an error telling the model which to choose.

## A Missing MCP Command Sits the Server Out

A stdio MCP server whose command is not installed, or whose directory is missing, raised `Errno::ENOENT` from the chat. The server now sits out like any other server that is down: the chat answers without its tools, RubyLLM logs a warning, and an `mcp_unreachable.ruby_llm` event names the server. Subscribe to that event where you rescued the error. See [When a Server Is Down](../tools/mcp.md#when-a-server-is-down).

A server's `timeout` now also ends a request over HTTP that the server keeps alive with comments and never answers. It raises `RubyLLM::ConnectionError` where it used to wait.

## Claude Reports Output It Could Not Match to a Schema

With [structured output](../core-features/structured-output.md) or strict tools, Claude models later than 5.5 can end a response with a new `finish_reason`, `:schema_enforcement_failed`. Code that handles every finish reason needs a branch for it. Discard the response and ask again: its content can be cut short or empty, and RubyLLM runs none of its tool calls.

## Incomplete Results Fail

Some results that came back incomplete were reported as succeeded. They now fail:

* A Bedrock Voxtral transcription that reaches its output token limit raises `RubyLLM::Error`, as the streamed call already did, where it returned a transcript that stopped mid-sentence.
* An embedding batch slot whose vectors don't match its staged text is marked `:failed` and its request gets no result. Its tokens go to the ledger as a failed entry.
* A video job the provider cancelled or expired on OpenRouter, or cancelled on MiniMax, ends as failed where it stayed pending until `wait` timed out.
* An OpenAI or Azure judgment whose distribution leaves out a declared option raises `RubyLLM::Error` for an invalid judgment.

## Setups That Could Not Work Raise

`with_tools` raises `ArgumentError` for a tool without a name, such as an anonymous `RubyLLM::Tool` subclass that does not define `tool_name`. The provider used to refuse the request. Code execution raises `ArgumentError` for two mounts that share a path or nest, such as `docs` and `docs/api`, where one of them silently won or the run raised `Errno::EEXIST`.

## Local Agent Payloads Hold Messages

In 2.3.0, `before_request` hooks and `chat.render` saw the conversation for a [local agent](configuration-providers.md#local-agents-over-acp) as one String, `payload[:prompt]`. They now see `payload[:messages]`, a list of hashes with `:role`, `:content`, `:tool_calls` and `:tool_call_id`, without the keys that have no value. Change a hook that edits `payload[:prompt]` to edit these messages. A hook that redacts data must also cover the `:arguments` of each tool call.

## Deploy the Schema First

Run the schema upgrade before you deploy 2.3. It only adds nullable columns and widens a check, so workers still on 2.2 keep working while the deploy rolls out.

Run your tests and deploy.

## Older Upgrade Guides

Use the [2.2 upgrade guide](https://github.com/crmne/ruby_llm/blob/v2.2.3/docs/_reference/upgrading.md), the [2.1 upgrade guide](https://github.com/crmne/ruby_llm/blob/v2.1.1/docs/_reference/upgrading.md), the [2.0 upgrade guide](https://github.com/crmne/ruby_llm/blob/v2.0.0/docs/_reference/upgrading.md), or the [1.16 upgrade guide](https://rubyllm.com/v1/upgrading/) for older releases. See [GitHub releases](https://github.com/crmne/ruby_llm/releases) for the full changelog.
