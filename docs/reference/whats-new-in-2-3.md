# What's New in 2.3

<p class="fs-6 fw-300">RubyLLM 2.3 searches the web and composes music, runs slow tools in the background, validates structured answers, streams chats to React front ends, and adds five providers for the plans people already pay for.</p>

After reading this guide, you will know:

* How to search the web and read pages without a chat.
* How to compose music and sound effects.
* How to run a tool call in the background while the model keeps working.
* How to stop a slow tool call, and cap what a turn spends.
* How to check structured answers with your own validations, and read them while they stream.
* How to approve a tool call with other arguments, and answer one yourself.
* How to let code call your tools.
* How the providers' own shell, computer, and file editing tools run through yours.
* How to stream a chat to a React, Vue, or Svelte front end.
* How to manage a provider's vector stores, files, and custom voices.
* How long conversations compact on every provider.
* How to read skills and receive events from MCP servers.
* How to stub operations in tests and assert what your code asked for.
* How to use a ChatGPT or GitHub Copilot plan, and a local coding agent.
* How to upgrade.

RubyLLM 2.3 adds two operations, web search and music, gives the tool loop a background mode, deadlines, and a budget, and lets your application check a structured answer before it accepts it. For everything that arrived in 2.2, see [What's New in 2.2](whats-new-in-2-2.md).

## Web Search and Fetch

`RubyLLM.search` returns the pages a provider's search API found, best match first, and `RubyLLM.fetch` returns a page's text as Markdown. Neither asks a model to write an answer:

```ruby
search = RubyLLM.search("Ruby 4.0 release notes", provider: :perplexity, limit: 5, recency: :month)
search.results.first.url # => "https://www.ruby-lang.org/en/news/2025/12/25/ruby-4-0-0-released/"

page = RubyLLM.fetch(search.results.first.url, provider: :deepseek)
page.markdown # => "# Ruby 4.0.0 Released\n\n..."
```

Search works on Perplexity, DeepSeek, Moonshot, Z.ai, and Ollama Cloud, and fetch on all of them but Perplexity, with the keys you already configured. Pass `provider:` on each call, or set `config.default_search_provider` and `config.default_fetch_provider` once and leave it out. RubyLLM has no built-in default for either. The provider reads the page, so your application never connects to the address. Results are the same `RubyLLM::WebSource` values a hosted search returns inside a chat, now with a `snippet` and a `published_on` date.

Wrap both in two small tools and any chat model can search, read, and cite the web, including models without a hosted search tool. Each search and fetch writes its own row in the usage ledger. See [Web Search and Fetch](../getting-started/web-search.md).

## Music and Sound Effects

`RubyLLM.compose` generates a song, an instrumental, or a sound effect from a prompt:

```ruby
RubyLLM.compose("An upbeat surf rock instrumental with twangy guitar").save("surf.mp3")
```

It returns a `RubyLLM::Composition`, which saves like every other media result and holds any lyrics the model wrote in `text`. Lyria composes on Gemini and Vertex AI, and ElevenLabs makes music and sound effects:

```ruby
RubyLLM.compose(
  "A heavy wooden door creaking open in a stone hallway",
  model: "<%= site.models.sound_effect_elevenlabs %>",
  duration: 3
).save("door.mp3")
```

Pass `format:` for another audio format, `with:` for a reference image on models that take one, and a block to receive the audio while it is generated on models that stream. Each call writes a usage row. See [Music and Sound Generation](../getting-started/music-generation.md).

## Background Tool Calls

A paused tool call stops the whole conversation. A test run that takes five minutes shouldn't keep the model from answering the person's next question. Declare the tool with `background`, and the model keeps working while the call runs:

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

chat = RubyLLM.chat(model: "<%= site.models.anthropic_current %>").with_tools(RunTests)
chat.ask "Run the tests, and meanwhile explain what a flaky test is"
# => the model answers while the build runs

chat.waiting?                           # => true
chat.pending_tasks.first.status_message # => "Build 12 started. The tests are still running."
```

The model reads the task's `status_message` as the call's first result and goes on. Every round, and every `complete`, calls `resume` once for each call that is still running, and the model gets the result in its next request. The first result stays in the conversation with `background?` set and the finish reason `:background`.

It works on OpenAI's Responses API and Anthropic's Messages API, on their newer models. On every other provider, a background tool's task pauses the conversation like any other. See [Running a Tool Call in the Background](../tools/tool-execution.md#running-a-tool-call-in-the-background).

## Tool Timeouts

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

A call that runs longer is stopped, and the model gets a result it can act on, such as telling the user or trying another tool. `with_tool_options(timeout: 30)` sets a deadline for every tool of a chat, such as the tools of an MCP server, and `timeout false` on a tool lets it run without one. A `rescue_from` handler for `RubyLLM::ToolTimeoutError` answers in your own words.

A timeout interrupts the tool, so declare one only on tools that are safe to interrupt. See [Timing Out a Tool Call](../tools/tool-execution.md#timing-out-a-tool-call).

## Limiting Spend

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

The turn's cost includes retries, fallbacks, and compaction summaries. Every tool call has its result when the error is raised, so the transcript stays valid and another `complete` continues with a fresh count. The limit is checked between requests, so a turn can spend more than the limit by the cost of one request. See [Limiting Spend](../tools/tool-execution.md#limiting-spend).

## Validating Structured Answers

A schema fixes the shape of an answer. Your application often has rules a schema can't express: a date in the future, a total that matches its line items. Pass `validate:` to check every answer against them, with the Active Model validations you already have:

```ruby
class Booking
  include ActiveModel::Model
  include ActiveModel::Attributes

  attribute :check_in, :date
  attribute :check_out, :date
  validates :check_in, comparison: { greater_than: -> { Date.current } }
  validates :check_out, comparison: { greater_than: :check_in }
end

class BookingSchema < Schematist::Schema
  string :check_in, format: "date"
  string :check_out, format: "date"
end

chat.with_schema(BookingSchema, validate: Booking, retries: 2)

begin
  chat.ask "Book two nights in Lisbon from next Friday"
rescue RubyLLM::OutputValidationError => e
  e.errors       # => ["Check out must be greater than 2027-01-08"]
  e.reply.parsed # => {"check_in" => "2027-01-08", "check_out" => "2027-01-08"}
end
```

When an answer is invalid, RubyLLM sends its error messages back to the model, which answers again. The model gets one more attempt by default, and `retries:` allows more. For a one-off rule, pass a lambda that returns the errors:

```ruby
chat = RubyLLM.chat.with_schema(PersonSchema, validate: lambda { |person|
  "Age must be at least 18" if person["age"] < 18
})
```

Every attempt stays in the conversation and counts in `chat.cost`. Agents take the same options on `schema`. See [Validating Answers](../core-features/structured-output.md#validating-answers).

## Streaming Structured Output

Give `ask` a block to stream a structured answer. `chunk.parsed` holds the answer so far, with open objects, arrays, and strings closed where the text ends, so a progressive UI can render fields as they arrive:

```ruby
chat.with_schema(PersonSchema).ask "Generate a person named Alice" do |chunk|
  chunk.parsed # => {}, then {"name" => "Al"}, then {"name" => "Alice"} ...
end
```

See [Streaming Structured Output](../core-features/structured-output.md#streaming-structured-output).

## Approving with Edited Arguments

When the person approves a call but changes what it does, such as a smaller refund, pass the arguments it should run with:

```ruby
question.approve(arguments: question.tool_call.arguments.merge("amount" => 5000))
chat.complete
```

The tool runs with these arguments in place of the model's, and so do your callbacks. The model's call stays in the conversation as the model made it, and a note after the result tells the model which arguments the person approved. On a persisted chat the arguments are saved with the decision, so another process can carry the call on. See [Requiring Approval](../tools/tool-execution.md#requiring-approval).

## Answering a Call Yourself

An `around_tool_call` block that never calls `run` skips the tool. What it returns now becomes the call's result, as if the tool had returned it:

```ruby
chat.around_tool_call do |call, &run|
  next { error: "Orders are read-only." } if call.name == "cancel_order"

  run.call
end
```

The same block stops a model that makes one call again and again: remember each call's results, and answer the repeat with an error that tells the model to use the result it has. See [Wrapping Tool Calls](../core-features/chat-callbacks.md#wrapping-tool-calls) and [Stopping Repeated Calls](../tools/tool-execution.md#stopping-repeated-calls).

## Code Mode

A task that needs many tool calls, such as checking twenty accounts and reporting the three over budget, costs a model round trip per call, and every result lands in the conversation. Pass `tools:` to `with_code_execution`, and the model writes one program that calls your tools instead:

```ruby
chat = RubyLLM.chat(model: "<%= site.models.default_chat %>")
              .with_tools(Inventory, Demand)
              .with_code_execution(tools: true)

chat.ask "Which of our top 50 SKUs will run out this week?"
```

The results go to the program, and only what it prints reaches the model. `tools: true` offers every tool you registered except the ones that require approval, override `requires_approval?`, or run in the background. Name those in an Array when the code should call them. Each call the code makes runs like any other: your callbacks see it, and an approval pauses the chat.

The program runs in your own [sandbox](../advanced/sandboxes.md), so this works with every model that calls tools, and your tools and MCP servers run in your application. Pass `native: true` to run it in Anthropic's or OpenAI's containers instead. See [Code Mode](../advanced/code-execution.md#code-mode-calling-your-tools-from-code).

## The Providers' Own Tools

OpenAI and Anthropic train their models on tools of their own: a shell, a computer, and a file editor. Declare one next to the RubyLLM feature that does the same work, and its calls run through it, with the same approval rules and callbacks.

A shell command runs in your sandbox, as a `run_code` call:

```ruby
chat = RubyLLM.chat(model: "<%= site.models.openai_computer %>")
              .with_code_execution
              .with_provider_tools({ type: "shell", environment: { type: "local" } })
```

A patch or an editor command changes files through the chat's file store:

```ruby
chat = RubyLLM.chat(model: "<%= site.models.anthropic_provider_tools %>")
              .with_file_store
              .with_provider_tools({ type: "text_editor_20250728", name: "str_replace_based_edit_tool" })
```

OpenAI's computer tool runs through tools in the `computer` namespace, one for each action your executor implements, as Anthropic's computer toolset already did:

```ruby
chat = RubyLLM.chat(model: "<%= site.models.openai_computer %>")
              .with_provider_tools({ type: "computer" })
              .with_tools(Screenshot, Click)
```

See [The Provider's Shell Tool](../advanced/code-execution.md#the-providers-shell-tool), [The Provider's Editing Tools](../core-features/file-stores.md#the-providers-editing-tools), and [Computer Use on the Responses API](../tools/provider-tools.md#computer-use-on-the-responses-api).

## JavaScript Front Ends

Hotwire is the shortest way to a chat UI in Rails. When your front end is React, Vue, or Svelte, its chat library already knows how to render a streaming conversation. In a Rails controller, `stream_chat` answers the request with the chat's reply:

```ruby
class MessagesController < ApplicationController
  def create
    stream_chat ChatAgent.find(params[:chat_id]), format: :ai_sdk
  end

  def index
    render json: RubyLLM::UIStream.messages(ChatAgent.find(params[:chat_id]), format: :ai_sdk)
  end
end
```

`format: :ai_sdk` is the UI message stream the Vercel AI SDK's `useChat` hook reads, and `format: :ag_ui` serves AG-UI clients such as CopilotKit. The stream carries text, thinking, tool calls, approvals, and a tool's questions, and `RubyLLM::UIStream.messages` returns a saved conversation for a page that reloads. The chat, its tools, and its records stay in Ruby, and `RubyLLM::UIStream` does the same in any Rack app. See [Streaming to JavaScript Front Ends](../advanced/javascript-front-ends.md).

## Vector Stores

A vector store is a document index the provider hosts. You upload files, the provider chunks and indexes them, and its `file_search` tool retrieves the passages a question needs:

```ruby
store = RubyLLM::VectorStore.create("Support handbook", provider: :openai)
store.add("handbook.pdf")
store.wait

chat = RubyLLM.chat(model: "<%= site.models.openai_current %>")
              .with_provider_tools(file_search: store)

response = chat.ask "How do I reset a customer's password?"
response.citations
```

The same class manages OpenAI and Azure vector stores, Gemini file search stores, xAI collections, and Mistral libraries. See [Vector Stores](../tools/vector-stores.md).

## Listing and Deleting Provider Files

Providers keep uploaded files until they expire or you delete them, and many count them against a storage quota. List and delete what a provider stores:

```ruby
RubyLLM::UploadedFile.all(provider: :openai).each do |file|
  puts "#{file.id} #{file.filename} #{file.byte_size}"
end

RubyLLM::UploadedFile.delete("file_123", provider: :openai)
```

`all` returns an Enumerator that fetches each page as you iterate, and `delete` on a file removes it too. See [Listing and Deleting](../core-features/files.md#listing-and-deleting).

## Custom Voices

Some providers can learn a new voice from a recording of the speaker. Create a `RubyLLM::Voice` from the sample, then pass it as `voice:`:

```ruby
voice = RubyLLM::Voice.create(
  name: "Narrator",
  sample: "narrator.mp3",
  language: "en",
  provider: :mistral
)

RubyLLM.speak("Chapter one.", voice: voice, model: "<%= site.models.speech_mistral %>")
```

Gemini, OpenAI, ElevenLabs, Mistral, and xAI store custom voices, and Gemini and OpenAI need a recording of the speaker's consent. Mistral and OpenRouter also speak in the voice of a recording without storing one, with `voice_sample:`. Only clone a voice with the speaker's permission. See [Custom Voices](../getting-started/text-to-speech.md#custom-voices).

## Compaction on Every Provider

`with_compaction` condenses the earlier turns of a long conversation into a summary that stands in for them in every later request. It used to work on Anthropic, OpenAI, and Azure only. Now it works with every provider:

```ruby
chat = RubyLLM.chat(model: "<%= site.models.anthropic_current %>").with_compaction
chat.with_compaction(at: 200_000, model: "<%= site.models.anthropic_haiku %>")
```

Where the provider can't compact with the options you gave, RubyLLM writes the summary itself and adds it to `chat.messages` as an assistant message whose `compaction?` is `true`. `model:` picks the model that writes the summary, and the chat's fallbacks cover it when that model fails. `chat.compact` compacts at a moment you choose and takes `instructions:` and `model:`. See [Compacting Long Conversations](../core-features/chat-request-control.md#compacting-long-conversations).

## Skills and Events from MCP Servers

A server can serve [skills](../tools/skills.md) next to its tools. With the Skills extension, `skills` lists them, ready for `with_skills`:

```ruby
class Handbook < RubyLLM::MCP
  url "https://handbook.example.com/mcp"
  extension :skills
end

handbook = Handbook.new
chat = RubyLLM.chat
chat.with_mcp(handbook).with_skills(handbook.skills)
chat.ask "A customer wants a refund for order 1042"
```

Before the model sees a skill's file, RubyLLM checks it against the size and digest the server listed. See [Skills](../tools/mcp.md#skills).

With the Events extension, a server tells your app what happened on it, so your app can start work when an issue is created or an email arrives:

```ruby
class Linear < RubyLLM::MCP
  url "https://mcp.linear.app/mcp"
  inputs :user
  bearer_token { user.linear_token }
  extension :events
end

linear = Linear.new(user: current_user)
issues = linear.event_type("issue.created", team: "ENG")

page = issues.poll(cursor: trigger.cursor)
page.each { |event| trigger.fire(event) }
trigger.update!(cursor: page.cursor)
```

`subscribe` has the server post each event to a webhook instead. See [Events](../tools/mcp.md#events).

`listen(concurrency: :fibers)` runs each listener in an Async task, so one thread holds thousands of subscriptions. See [Listening in Fibers](../tools/mcp.md#listening-in-fibers).

## Stubs for More Operations

`RubyLLM::TestHelper` scripted a model's replies in 2.2. It now stubs ten more operations and records what your code asked for:

```ruby
test "searches with a short query embedding" do
  stub_embed [0.12, -0.03, 0.88]

  Document.search("ruby")

  assert_llm_requested :embed, input: "ruby", dimensions: 256
end
```

`stub_embed`, `stub_paint`, `stub_animate`, `stub_speak`, `stub_transcribe`, `stub_ocr`, `stub_moderate`, `stub_rerank`, `stub_judge`, and `stub_research` each return the object the operation returns in production. `prevent_stray_requests` in `setup` fails a test whose request would reach a provider. File operations on Bedrock and Vertex AI go through Amazon's and Google's storage clients, which it doesn't see, so stub those yourself. See [Testing](../advanced/testing.md#stubbing-other-operations).

## Smaller Additions

The `chat.ruby_llm` event reports how fast the model answered, as `time_to_first_chunk` and `output_tokens_per_second`, and OpenTelemetry traces carry `gen_ai.response.time_to_first_chunk`. See [Performance](instrumentation-events.md#performance).

`config.request_headers = { "X-Gateway-Key" => ENV["GATEWAY_KEY"] }` sends headers with every request to a provider's endpoints, globally or in a context, for an AI gateway between your app and the provider. See [Request Headers](configuration-connection.md#request-headers).

Resolving a model its provider deprecated logs a warning once per model and process. `model.deprecated?` and `model.shutdown_date` read the same data, and `config.model_deprecation_behavior = :raise` turns the warning into a `RubyLLM::DeprecationError` in your test suite. See [When a Model Is Deprecated](models.md#when-a-model-is-deprecated).

A judgment keeps its other answers when the provider refuses one question. The refused answer is a `RubyLLM::Refusal`, and evaluations count it as unassessed. See [Judgments](../advanced/judgments.md).

`config.price` reaches every price the registry keeps, including image, audio token, embedding, reasoning, batch, and long-context prices. It takes them in the shape `model.pricing.to_h` returns. See [Setting Your Own Prices](../core-features/cost-and-usage-tracking.md#setting-your-own-prices).

`config.vertexai_credentials` takes a Google credentials JSON of type `service_account`, `authorized_user`, or `external_account`, so each context can use its own service account. See [Vertex AI Authentication](configuration-providers.md#vertex-ai-authentication-configuration).

An agent's `caching` block can return `true` or a `CachedContent`, as `with_caching` takes them.

The [Guardrails](../advanced/guardrails.md) guide shows where a check can run, on input, on tool calls, and on output, with `RubyLLM.moderate`, judgments, and plain Ruby in a chat's callbacks. The generated chat interface has a guide of its own, [Chat UI](../advanced/chat-ui.md).

RubyLLM's suite now runs on JRuby and on Windows, which found and fixed bugs in the model registry, WebSockets, and MCP stdio servers. A folder file store can't write on Windows yet.

## ChatGPT and GitHub Copilot Plans

Two providers use a plan a person already pays for, with a context for each person. `:chatgpt` takes the token your application gets through Sign in with ChatGPT:

```ruby
context = RubyLLM.context { |config| config.chatgpt_token = current_user.chatgpt_access_token }
models = RubyLLM::Providers::ChatGPT.new(context.config).list_models
chat = context.chat(model: models.fetch(0).id, provider: :chatgpt)
chat.ask("Summarize this week's report") { |chunk| print chunk.content }
```

`:copilot` takes a GitHub user token and talks to the standalone GitHub Copilot CLI:

```ruby
context = RubyLLM.context { |config| config.copilot_token = current_user.copilot_token }
chat = context.chat(model: ENV.fetch("COPILOT_MODEL"), provider: :copilot)
chat.with_tools(Weather).ask("How warm is Berlin?") { |chunk| print chunk.content }
```

Your application handles sign-in, consent, and token storage, and each vendor's plan and policies decide what a person can use. See [ChatGPT](configuration-providers.md#chatgpt) and [GitHub Copilot](configuration-providers.md#github-copilot).

## Local Agents over ACP

`:antigravity`, `:codex`, `:claude_code`, and `:copilot` run a coding agent installed on the machine, over the Agent Client Protocol:

```ruby
RubyLLM.configure { |config| config.antigravity_home = Dir.home }
chat = RubyLLM.chat(model: ENV.fetch("AGENT_MODEL"), provider: :antigravity)
chat.ask("Summarize this report") { |chunk| print chunk.content }
```

RubyLLM speaks the protocol in Ruby, over standard input and output, and the agent uses its own login. Your Ruby tools work with an agent that advertises MCP over ACP, as Claude and Codex did in testing. Use only a trusted agent in an isolated environment, under the operating system account of the person who owns the login. With these five, RubyLLM has twenty-eight built-in providers. See [Local agents over ACP](configuration-providers.md#local-agents-over-acp).

## Provider Features

Hosted research runs on the Gemini API and Perplexity as well as Vertex AI:

```ruby
report = RubyLLM.research(
  "Summarize this year's Ruby releases with sources.",
  provider: :perplexity,
  agent: "<%= site.hosted_agents.perplexity_research %>"
)
```

See [Hosted Research](../advanced/hosted-research.md#choose-a-provider).

Perplexity's decision models answer [judgments](../advanced/judgments.md): choose `<%= site.models.perplexity_judgment %>` with `provider: :perplexity`. They read images passed with `with:`.

Vertex AI takes `protocol: :interactions`, and serves Meta's Muse models through Meta's Responses API. See [Meta Muse](configuration-providers.md#meta-muse).

Hetzner Inference is now a paid product with a new catalog. `:hetzner` chats with it, embeds, and counts tokens. See [Hetzner](configuration-providers.md#hetzner).

Gemini reads Excel workbooks passed with `with:`, and Bedrock Converse takes FLV video and MKA audio.

## Fixes

A stream that delivered text and then closed before the provider's finish event used to return the partial text as a finished message. It now raises `RubyLLM::ConnectionError`, so any fallbacks you configured take over, and streamed transcriptions follow the same rule.

With fallbacks set, an error raised in one of your message callbacks no longer counts as a failure of the model, which asked the next model for a second, billed answer. The error reaches your code.

OpenAI and Azure Responses no longer reject plain chats on models that don't reason, such as `gpt-4o-mini`, with "Encrypted content is not supported with this model" ([#2078](https://github.com/crmne/ruby_llm/issues/2078)).

A chat on Gemini's Interactions API continues after Gemini returns an empty text step or refuses a stale thought signature, where every later request used to fail ([#1868](https://github.com/crmne/ruby_llm/issues/1868)).

Chats on Claude Opus 5.6 and Sonnet 5.6 continue after compaction, new instructions, or a changed tool list. Both models refuse a replayed thinking block once anything before it changed, so RubyLLM asks Anthropic to drop that block and carry on. A response Claude could not match to your schema ends with the `:schema_enforcement_failed` [finish reason](../getting-started/chat.md#finish-reasons) and runs none of its tool calls.

When the model edits an attached file, the next job keeps the edited file with its attachment, where it used to store the original again under a numbered name.

Tool workers keep the Rails role and shard the chat runs on, so a persisted chat on another shard runs its concurrent tools ([#2088](https://github.com/crmne/ruby_llm/issues/2088)).

The [release notes](https://github.com/crmne/ruby_llm/releases) list every fix.

## Upgrades

`bin/rails generate ruby_llm:upgrade` in 2.3 adds a `background_result` reference to `ruby_llm_tool_calls`, for background tool calls, and a `source_blob_key` column to `ruby_llm_chat_files`, which keeps an edited file with its attachment. It also widens the check on `ruby_llm_usages.operation` for the rows music, searches, and fetches write. See [Upgrading](upgrading.md).

`config.price` takes prices in the shape of `model.pricing`. The flat keys 2.2.3 shipped, such as `input: 2.2`, raise `ArgumentError` naming their new form, `text_tokens: { standard: { input_per_million: 2.2 } }`.

`config.vertexai_credentials` replaces `config.vertexai_service_account_key`, which is gone.

Compaction messages now appear in `chat.messages` on every provider. Where you render a conversation to people, leave them out with `reject(&:compaction?)`. `with_compaction` no longer sends OpenRouter's context-compression plugin or vLLM's prompt truncation.

An `around_tool_call` block that skips a call and ends on another expression, such as a logger call, now gives the model that value as the result. End it on `nil`.

An agent's `context` block runs before `create` saves the chat record, so the model resolves with the context's configuration. A block that reads the record's `id` finds an unsaved record.

## Try 2.3

RubyLLM 2.3 requires Ruby 3.2 or later. Install it:

```sh
bundle add ruby_llm --version "~> 2.3.0"
```

Start with [Getting Started](../getting-started/getting-started.md), or follow [Upgrading](upgrading.md) to update a 2.2 application.
