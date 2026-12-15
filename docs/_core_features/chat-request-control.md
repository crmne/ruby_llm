---
layout: default
title: Advanced Request Control
nav_order: 8
description: Reach provider-specific features with custom parameters, wire protocols, request hooks, and HTTP headers
---

# {{ page.title }}

{{ page.description }}
{: .fs-6 .fw-300 }

After reading this guide, you will know:

* How to identify end users to a provider's abuse tooling with `with_end_user`.
* How to compact long conversations automatically or when you choose.
* How to keep tool results within the model's context window.
* How to pass options in the provider's request vocabulary with `with_provider_options`.
* How to choose the wire protocol a provider speaks.
* How to modify the final request payload with `before_request`.
* How to add custom HTTP headers to a request.

## Fluent Configuration

Chat configuration methods use a chainable `with_*` style:

```ruby
chat = RubyLLM.chat
              .with_temperature(0.2)
              .with_max_output_tokens(200)
```

Value setters accept `nil` to clear a setting. Feature switches accept no arguments to enable their default behavior, options to configure it, and `false` to disable it:

```ruby
chat.with_temperature(0.2)
chat.with_temperature(nil)

chat.with_thinking(effort: :high)
chat.with_thinking(false)

chat.with_caching
chat.with_caching(false)
```

The same feature-switch pattern applies to `with_citations` and `with_compaction`. These switches reject `nil`. `with_tools(nil)` clears the tool list; other tool settings are covered in [Controlling Tool Execution]({% link _tools/tool-execution.md %}).

## Identifying End Users

Providers offer a per-user identifier so they can attribute abuse to one of your users instead of your whole account. `with_end_user` sets it once and RubyLLM maps it to whatever the provider calls it:

```ruby
chat = RubyLLM.chat.with_end_user("user-#{current_user.id}")
chat.ask "Hello"
```

Use an opaque ID such as an account's public ID or a UUID. The value is sent as given. Providers without support for end-user attribution ignore this setting.

Agents declare it with the matching `end_user` macro, which also takes a block:

```ruby
class SupportAgent < RubyLLM::Agent
  inputs :account
  end_user { account.public_id }
end
```

## Compacting Long Conversations

A conversation that runs long enough overflows the model's context window, and the provider starts rejecting requests. Well before that, every question resends the whole history, which costs time and money. `with_compaction` condenses the earlier turns into a summary that stands in for them in every later request:

```ruby
chat = RubyLLM.chat(model: "{{ site.models.anthropic_current }}").with_compaction
chat.ask "Let's go through the whole migration plan."
```

It works with every provider. Four options tune it, and they mean the same everywhere:

```ruby
chat.with_compaction(at: 50_000)
chat.with_compaction(at: 100_000, instructions: "Keep every decision and open question.")
chat.with_compaction(at: 50_000, pause_after: true)
chat.with_compaction(at: 200_000, model: "{{ site.models.anthropic_haiku }}")
chat.with_compaction(false)
```

* `at:` is the input-token threshold. Without it, Anthropic, OpenAI, and Azure Responses use their own default. Elsewhere RubyLLM uses the lowest of 60% of the model's context window, the prompt size where the model's long-prompt price starts, and 400,000 tokens. There, pass `at:` for a model the registry has no window for, or the chat never compacts.
* `instructions:` replaces the summary prompt. RubyLLM's own keeps the goal, your instructions, findings and decisions, references, progress, and open questions, and updates the earlier summary rather than starting over.
* `pause_after:` ends the turn once it compacts. The next `complete` answers.
* `model:` picks the model that writes the summary, as a model id or a `RubyLLM::Model`, billed at its own price.

Agents declare it with `compaction`:

```ruby
class ResearchAgent < RubyLLM::Agent
  model "{{ site.models.anthropic_current }}"
  compaction at: 50_000
end
```

Anthropic compacts on its own with `at:`, `instructions:`, and `pause_after:`, from 50,000 tokens up. OpenAI and Azure Responses do with `at:` alone. RubyLLM asks them to. Everywhere else, and whenever you pass `model:`, RubyLLM writes the summary itself.

### What Changes in the Conversation

Nothing is deleted. The summary joins `chat.messages` as an assistant message whose `compaction?` is `true`, and every earlier message stays. Only what the next requests send changes: your instructions, the summary, then the latest turns.

Leave summaries out of what you show people:

```ruby
chat.messages.reject(&:compaction?)
```

### When RubyLLM Compacts

RubyLLM compacts once the last response measured `at:` input tokens or more. It does so between turns, and between the tool rounds of a long turn, never in the middle of a round.

* **It keeps the latest turns.** The turns that fit in 15% of `at:` stay as they are, always at least the latest one. The summary covers the rest, so the next request lands near half of `at:`.
* **Answered tool results go first.** Results the model has already answered from are replaced by a one-line note. When that alone is enough, RubyLLM writes no summary and nothing is billed.
* **It waits before compacting again.** The conversation has to grow by a quarter of `at:` first. Requests start the same way in between, so the provider's prompt cache keeps working.
* **It recovers from a request that is too long.** When the provider raises `RubyLLM::ContextLengthExceededError`, RubyLLM summarizes everything before the latest turn and sends the request once more. If that can't help, the first error is raised.

When the model writing the summary fails with an error the chat's [fallbacks]({% link _advanced/error-handling.md %}#model-fallbacks) cover, the summary moves on to them in order, as an answer does, and a fallback writes it from a transcript. A compaction that fails during a turn, its fallbacks included, is logged, the conversation stays as it was, and the next turn tries again.

### What a Summary Costs

With the chat's own model, the summary request starts the way the last request did, so it reads the provider's prompt cache and costs a fraction of a fresh one. With another `model:`, RubyLLM sends a transcript of the turns to cover instead, cut to fit that model's window. What is cut is never read by the summary model, yet the summary still stands in for it, so pick a `model:` with a window large enough for the turns it covers. Tool calls appear with their arguments, and attachments by name with where to find them: a URL, the path in the chat's [file store]({% link _core_features/file-stores.md %}), or the provider's file id.

Every summary goes through the [usage ledger]({% link _core_features/cost-and-usage-tracking.md %}) under the chat's owner, at the price of the model that wrote it, fallbacks included, and emits `compaction.ruby_llm`. A summary that comes back empty, cut off, or stopped by a content filter is never stored.

### Compaction in Rails

On a persisted chat, the summary is written inside the run. The chat stays `running?` until it is in, so a composer that waits on `running?` waits for it too. A message that steers meanwhile joins the turn, and a cancel stops it. See [Compaction Summaries]({% link _advanced/rails-persistence.md %}#compaction-summaries) for how summaries are stored.

### Compacting Now

Call `compact` to compact at a moment you choose, whatever the conversation measures:

```ruby
chat = RubyLLM.chat(model: "{{ site.models.xai_tokenization }}", provider: :xai)
chat.ask "Research the migration options."

summary = chat.compact

summary.tokens.input
summary.cost.total

chat.messages # includes the original conversation and the compaction message
```

It returns the compaction message. Where RubyLLM writes the summary, it covers every turn before the latest one, and returns `nil` when there is nothing older to summarize. The message and `chat.tokens` include its usage. It works without `with_compaction`, on agents, and on Rails chats. Finish any pending tool calls, including approval decisions, first.

Pass `instructions:` or `model:` to choose the summary prompt or the model that writes it. Each defaults to what `with_compaction` gave:

```ruby
chat.compact(model: "{{ site.models.anthropic_haiku }}", instructions: "Keep every decision.")
```

xAI, OpenAI, Azure, and a local Ollama server compact on request through their Responses APIs, unless you pass `instructions:` or `model:`. Their message has empty text and carries the provider's compacted context, so keep the conversation on a provider and model that can read it. On Ollama, and on Azure deployments that default to Chat Completions, pass `protocol: :responses` when creating the chat.

### Compaction and the Context Budget

A [context budget](#keeping-tool-results-in-budget) and compaction work together. Compaction decides which turns a request sends, once the conversation reaches `at:`. The budget then trims any single request that is still over its `per_request:` share, so it also catches a round that grows faster than compaction comes due.

## Keeping Tool Results in Budget

Tools return as much as they find: a page of campaigns with their HTML, a whole spreadsheet, a log. One such result can fill the model's context window, and a few smaller ones add up over a long turn until requests fail. A context budget keeps tool results within shares of the model's context window. Set it once in your configuration, and every chat and agent uses it:

```ruby
RubyLLM.configure do |config|
  config.context_budget = { per_result: 0.25, per_request: 0.7 }
end
```

The Rails install generator writes this line into `config/initializers/ruby_llm.rb`. Without it, chats have no budget. A [context]({% link _getting_started/configuration.md %}#giving-part-of-your-application-its-own-settings) can set its own.

With `per_result`, a tool result longer than that share is cut when it is added, ending with a note telling the model how much it saw and to ask for a narrower query or the next page. The transcript keeps the cut result, so a persisted chat stores it too. The result of a [tool search]({% link _tools/tool-search.md %}) stays whole, so the tools it found load.

With `per_request`, a request that would take more than that share leaves out the oldest tool results, each replaced by a one-line note telling the model to call the tool again if it needs it. Only the request changes: `chat.messages` keeps every result. The results of the latest round go out whenever they fit, since the model hasn't seen them yet. When that round alone is over the share, its oldest results are left out too, with a note telling the model to ask for less, so the chat can't get stuck failing every request. The cut point moves in steps of about 15% of the budget rather than one result at a time, so the start of the request stays the same for many rounds and the provider's prompt cache keeps working.

Shares are of the context window the model registry lists for the model, and sizes are estimated from characters, at two a token, which is how dense JSON and HTML run. Set either share alone.

A chat or an agent with a budget of its own uses that instead. `with_context_budget` takes the same options, and `nil` turns the budget off for that chat:

```ruby
chat = RubyLLM.chat.with_context_budget(per_result: 0.1, per_request: 0.5)
chat = RubyLLM.chat.with_context_budget(nil)
```

Agents declare it with a macro, which takes `nil` too:

```ruby
class ResearchAgent < RubyLLM::Agent
  context_budget per_result: 0.1, per_request: 0.5
end
```

When the window depends on the chat, such as an agent that runs on a model the registry doesn't know, pass a block. It runs for each chat with the agent's inputs and `chat` in scope, and returns the options, or `nil` for no budget:

```ruby
class UtilityAgent < RubyLLM::Agent
  inputs :model_window

  context_budget { { window: model_window, per_request: 0.7 } if model_window }
end
```

The budget errs on the side of leaving results out. It estimates at two characters a token, so with `per_request: 0.7` a request starts losing results at 140% of the window in characters. Prose runs closer to four characters a token, so that's about 35% of the real window, and a round that would have fit can lose results. Raise `per_request` if your tools return mostly prose.

It only cuts the text of tool results, and it only measures text and tool call arguments. A request can still overflow from what it can't cut or doesn't count: attachments, including those on tool results, long tool call arguments, a long question, and your tool definitions. A provider that refuses such a request raises `RubyLLM::ContextLengthExceededError`.

For a model the registry has no window for, such as one behind your own endpoint, say what it is with `window:`, in tokens. It wins over the registry's window, so set it for one model at a time rather than across [fallbacks]({% link _advanced/error-handling.md %}#model-fallbacks) with very different windows:

```ruby
chat.with_context_budget(window: 128_000, per_request: 0.7)
```

Without a known window the budget can't work out its shares, so it does nothing, and the chat logs a warning once.

With a [file store]({% link _core_features/file-stores.md %}), long results are saved as files first, and the model gets their start and the path, which already fits. The budget still cuts results of tools that opt out with `inline_limit false`.

## Provider Options

Different providers offer unique features and request fields. The `with_provider_options` method takes options written in the provider's own request vocabulary and merges them into the request as-is, overriding any defaults set by RubyLLM. It is the escape hatch for anything RubyLLM does not model as a first-class option.

```ruby
# JSON object mode on the Responses API (OpenAI's default protocol)
chat = RubyLLM.chat.with_provider_options(text: { format: { type: "json_object" } })
response = chat.ask "What is the square root of 64? Answer with a JSON object with the key `result`."
puts JSON.parse(response.content)

# The same option on Chat Completions providers like :ollama and :deepseek
chat = RubyLLM.chat(model: "qwen3", provider: :ollama)
              .with_provider_options(response_format: { type: "json_object" })
```

`with_provider_options` can override any part of the request payload, including the model, token limits, and tools, and RubyLLM passes it through without validation. Available options vary by provider and model, so consult the provider's documentation before overriding anything. To see the exact request being sent, set `RUBYLLM_DEBUG=true`.
{: .warning }

## Choosing the Wire Protocol

RubyLLM normally selects the protocol for your model and operation. Choose one explicitly when a guide requires a different endpoint, such as Responses for a provider's hosted tools.

Override it per chat with the `protocol:` model option, or app-wide with configuration:

```ruby
chat = RubyLLM.chat(model: "{{ site.models.default_chat }}", protocol: :chat_completions)
chat = RubyLLM.chat(model: "{{ site.models.default_chat }}").with_model("{{ site.models.default_chat }}", protocol: :chat_completions)

RubyLLM.configure do |config|
  config.openai_protocol = :chat_completions
end
```

The `protocol:` option sits alongside `provider:` in model selection: a model is identified by its name, its provider, and its protocol. Unknown protocol names raise when the request is rendered or sent, listing the protocols the provider supports. A bare `with_model` returns the chat to the provider's default protocol, just as it re-resolves the provider.

Some OpenAI reasoning models call tools only through the Responses API. A chat with tools on such a model needs `protocol: :responses` when `openai_protocol` or `azure_protocol` selects Chat Completions, or on an Azure deployment whose name does not contain the model's name. Others accept tools over Chat Completions only with thinking turned off, which `with_thinking(effort: :none)` does.

### Perplexity Presets

Perplexity chat runs on its Agent API. Name a preset, which bundles a model, web search, and instructions, or name a model in `provider/model` form:

```ruby
chat = RubyLLM.chat(model: "fast", provider: :perplexity)
chat.ask "What changed in Ruby this week?"

chat = RubyLLM.chat(model: "{{ site.models.perplexity_agent }}", provider: :perplexity)
              .with_provider_tools(:web_search)
```

The presets are `fast`, `low`, `medium`, `high`, `xhigh`, and `wide-research`. They search the web on their own and return [citations]({% link _core_features/citations.md %}). A model searches when you add the `web_search` provider tool. `response.cost` is the total Perplexity bills, search fees included.

The Agent API accepts images and text files, but not PDFs or other documents.

### Perplexity Router

Perplexity's Router requires separate account access and an explicit protocol. Use it for function tools, tool-choice controls, and cache boundaries:

```ruby
chat = RubyLLM.chat(model: "{{ site.models.perplexity_router }}", provider: :perplexity,
                   protocol: :router_chat_completions)
              .with_tools(SearchDocs)
              .with_tool_options(choice: :required, calls: :one)

chat.ask "Find the installation guide."
```

Router requires tool descriptions and strict JSON schemas. For hosted web search, use a preset or the `web_search` provider tool on the default Agent API.

## Request Hooks

Most of the time you can rely on RubyLLM to format messages for each provider. When a provider ships a block type RubyLLM has not wrapped yet, use `before_request` to see the fully rendered payload and adjust it before it is sent. The hook runs on every request, after all RubyLLM formatting and `with_provider_options` merging.

```ruby
chat = RubyLLM.chat
chat.before_request do |payload|
  payload[:messages].last[:content] << { type: "custom_context", data: provider_specific_payload }
end
chat.ask "Analyze this request using the provider-native block above."
```

Hooks mutate the payload in place; return values are ignored (use `payload.replace(new_payload)` to swap it wholesale). Use hooks sparingly: they operate on the provider's wire format, so it is your responsibility to match what the provider expects, and switching providers means revisiting the hook. Nothing a hook adds is persisted; it is applied fresh on each request. For prompt reuse, prefer [Prompt Caching]({% link _core_features/prompt-caching.md %}).

`Chat#render` returns the request the chat would send, with hooks applied, which makes hook output easy to inspect and test.

The same idea applies to tool definitions:

```ruby
class ChangelogTool < RubyLLM::Tool
  description "Formats commits into human-readable changelog entries."
  parameter :commits, type: :array, description: "List of commits to summarize"

  provider_options cache_control: { type: "ephemeral" }

  def execute(commits:)
    # ...
  end
end
```

Providers that do not understand these extra fields silently ignore them, so you can reuse the same tools across models.
See the [Tool Provider Parameters]({% link _tools/tool-parameters.md %}#provider-specific-parameters) section for more detail.

### Inspecting the Payload

To see the exact request a chat would send, without sending it, call `render`. It returns the payload with all formatting, `with_provider_options` merging, and `before_request` hooks applied, which makes it handy in tests:

```ruby
payload = chat.with_provider_options(service_tier: "flex").render
payload[:service_tier] # => "flex"
```

## Custom HTTP Headers

Some providers offer beta features or special capabilities through custom HTTP headers. Use `with_headers` to add them to your requests.

```ruby
chat = RubyLLM.chat(model: "{{ site.models.anthropic_current }}")
      .with_headers("anthropic-beta" => "fine-grained-tool-streaming-2025-05-14")

response = chat.ask "Tell me about the weather"
```

Headers are merged with the provider's own, and the provider's win. `with_headers` cannot replace the authentication headers, such as `Authorization` or `x-api-key`, or the API version headers, such as `anthropic-version`, that the provider sets. Use it to add headers for optional features.

To send a header with every request, not just one chat's, set [`request_headers`]({% link _reference/configuration-connection.md %}#request-headers) in the configuration. A header set with `with_headers` wins over the same one there.


## Next Steps

* [Chat]({% link _getting_started/chat.md %}) - the core conversation interface.
* [Tool Parameters]({% link _tools/tool-parameters.md %}) - pass provider-specific options to tool definitions.
* [Structured Output]({% link _core_features/structured-output.md %}) - get schema-validated responses instead of raw JSON mode.
* [Configuration]({% link _getting_started/configuration.md %}) - set provider protocols and defaults app-wide.
