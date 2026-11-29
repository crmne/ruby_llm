---
layout: default
title: Model Registry
nav_order: 1
has_children: true
description: Find models by provider or capability, inspect their pricing, and refresh the registry in plain Ruby and Rails.
redirect_from:
  - /guides/models
---

# {{ page.title }}

{{ page.description }}
{: .fs-6 .fw-300 }

After reading this guide, you will know:

*   How RubyLLM discovers and registers models.
*   How RubyLLM selects and refreshes the bundled, cached, or database registry.
*   How to find and filter available models by provider, type, or capabilities.
*   What `RubyLLM::Model` exposes about a model's capabilities and pricing.
*   How RubyLLM warns you about a model its provider has deprecated.
*   How to use model aliases and resolve the same alias across providers.

## The Model Registry

RubyLLM maintains a registry of known AI models. Every gem includes a snapshot so a new installation works immediately. The latest published registry is also available at [`https://rubyllm.com/models.json`](https://rubyllm.com/models.json).

In plain Ruby, RubyLLM uses the valid registry in your operating system's user cache when it exists, otherwise it uses the bundled snapshot. In Rails applications, RubyLLM stores the registry in its internal `ruby_llm_models` table. Once that table has rows it is authoritative; while it is empty, RubyLLM falls back to the registry file, then to the bundled snapshot.

Each registry entry describes the model:

*   **`id`**: The unique identifier used by the provider (e.g., `gpt-6.1-sol`).
*   **`provider`**: The source provider (`openai`, `anthropic`, etc.).
*   **`type`**: The model's primary function as a Symbol (`:chat`, `:embedding`, and so on).
*   **`name`**: A human-friendly name.
*   **`context_window`**: Max input tokens (e.g., `128_000`).
*   **`max_output_tokens`**: Max output tokens (e.g., `16_384`).
*   **`supports?(:vision)`**: If it can process images and videos.
*   **`supports?(:function_calling)`**: If it can use [Tools]({% link _getting_started/tools.md %}).
*   **`price(:input)`**: Cost in USD per 1 million input tokens.
*   **`price(:output)`**: Cost in USD per 1 million output tokens.
*   **`price(:cache_read)`**: Cost in USD per 1 million cache read tokens, when available.
*   **`price(:cache_write)`**: Cost in USD per 1 million cache write tokens, when available.
*   **`family`**: A broader classification (e.g., `claude-sonnet`).

This registry allows RubyLLM to validate models, route requests correctly, provide capability information, and offer convenient filtering.

Browse all registered models on the [Models]({% link _reference/available-models.md %}) page.

## Refreshing the Registry

Refresh models everywhere with one call:

```ruby
RubyLLM.models.refresh
```

The call has the same meaning in every environment. It replaces the in-memory registry and persists it to the active store: the platform cache in plain Ruby or RubyLLM's internal model table with the Active Record integration. You do not need a second save call.

RubyLLM does not refresh automatically. Network access and provider credentials remain explicit application concerns, and a missing-model lookup never triggers network I/O.

### How Refresh Works

The `refresh` method performs the following steps:

1. **Fetches the published catalog**: Downloads the current registry from rubyllm.com, using its ETag when a file cache is active.
2. **Discovers configured providers**: Queries configured provider APIs, including local providers by default.
3. **Merges the data**: Keeps the published metadata while adding provider-specific or local discoveries.
4. **Persists the result**: Atomically replaces the file cache, or updates RubyLLM's internal Active Record table inside a transaction.

The method returns a chainable `Models` instance, allowing you to immediately query the updated registry:

```ruby
chat_models = RubyLLM.models.refresh.chat_models
```

The published registry is generated from provider APIs and [models.dev](https://models.dev). A failed refresh raises `RubyLLM::ModelRegistryError` and leaves the previously loaded registry available.

A provider that cannot list its models does not fail the refresh. Its previous models stay in the registry, and `RubyLLM::Models.last_provider_failures` tells you which providers they were:

```ruby
RubyLLM.models.refresh
RubyLLM::Models.last_provider_failures.each do |failure|
  puts "#{failure[:name]}: #{failure[:error].message}"
end
```

### Local Provider Models

By default, `refresh` includes models from local providers like Ollama and GPUStack if they're configured. To exclude local providers and only fetch from remote APIs:

```ruby
RubyLLM.models.refresh(remote_only: true)
```

### Cache Location

The default plain Ruby cache locations are:

* Linux: `$XDG_CACHE_HOME/ruby_llm/models.json`, or `~/.cache/ruby_llm/models.json`
* macOS: `~/Library/Caches/RubyLLM/models.json`
* Windows: `%LOCALAPPDATA%\RubyLLM\Cache\models.json`

Set `config.model_registry_file` to use another writable path. See [Connection, Logging and Contexts]({% link _reference/configuration-connection.md %}#model-registry-file).

`refresh` already saves to the active registry store. Use `save_to_json` separately when you want to export the currently loaded registry to another file:

```ruby
RubyLLM.models.save_to_json("/tmp/models.json")
```

### For Gem Maintainers

The source repository includes a maintainer-only task that builds a registry directly from provider APIs and models.dev:

```bash
bundle exec rake models:update
```

These tasks live outside the gem's packaged Rake task directory. They are not application commands and are intentionally unavailable after installing the gem.

The task reports model removals and metadata changes from upstream sources without blocking the refresh. It validates the schema before saving and rejects empty registries or a model count drop greater than 20%, both overall and for each provider. A rejected refresh leaves the registry file unchanged.

After reviewing a large model count drop, you can accept it explicitly:

```bash
ALLOW_MODEL_REGISTRY_DROP=true bundle exec rake models:update
```

The Deploy docs workflow refreshes the published catalog every six hours. You can also run it manually with `refresh_model_registry`, or use `allow_model_registry_drop` to refresh and accept a reviewed count drop. Push builds use the published catalog without refreshing upstream sources.

### Rails Database Registry

For Rails applications, the install generator sets up everything automatically:

```bash
bin/rails generate ruby_llm:install
bin/rails db:migrate
```

This creates RubyLLM's internal model table. Load or refresh it with the same public entry point used by plain Ruby:

```ruby
RubyLLM.models.refresh
```

### When a Model Is Deprecated

Providers announce a shutdown months ahead, and a deprecated model usually keeps working until that date. The provider can stop serving it earlier, and after the date requests to the model are expected to fail. RubyLLM reads the deprecation from the registry, so you hear about it while there is still time to switch:

```ruby
model = RubyLLM.models.find("gpt-5-mini", provider: :openai)
model.deprecated?    # => true
model.shutdown_date  # => #<Date: 2026-12-11>
```

`shutdown_date` is the date the provider announced, or `nil` when it announced none. `deprecated?` is true when there is a shutdown date or when models.dev marks the model deprecated.

Resolving a deprecated model, for a chat or any other operation, logs a warning once per model and process:

```
OpenAI model gpt-5-mini is deprecated and shuts down on 2026-12-11. Move to a current model before then.
```

Turn the warning into a `RubyLLM::DeprecationError` where a failure gets noticed, such as your test suite:

```ruby
RubyLLM.configure do |config|
  config.model_deprecation_behavior = Rails.env.test? ? :raise : :warn
end
```

Once you have planned the move, silence it:

```ruby
RubyLLM.configure do |config|
  config.model_deprecation_behavior = :silence
end
```

The warning is only as current as your registry. The `models.json` bundled with a gem release knows the deprecations announced before that release, so an application that stays on an old release never hears about later ones. Refresh the registry to pick them up, and check the models your application names, for example in a scheduled CI job:

```ruby
RubyLLM.models.refresh

deprecated = %w[gpt-5-mini claude-sonnet-4-6].map { |id| RubyLLM.models.find(id) }.select(&:deprecated?)
abort deprecated.map { |model| "#{model.id}: #{model.shutdown_date}" }.join("\n") if deprecated.any?
```

When it is time to switch, see [Replacing a Retired Model](#replacing-a-retired-model).

### When a Model Disappears

A refresh reports the models your configured provider lists today, so a model you used yesterday can be missing tomorrow, and looking it up raises `RubyLLM::ModelNotFoundError`.

RubyLLM does not guess what you meant by a model it cannot find. Deciding what happens next is application logic, because only your application knows whether an old conversation should move to a successor model, fall back to a different provider, or stop and tell the person using it.

Handle the lookup where you resolve a model:

```ruby
def chat_for(record)
  record.to_llm
rescue RubyLLM::ModelNotFoundError
  record.with_model("{{ site.models.anthropic_current }}")
end
```

Or migrate the records once, after a refresh:

```ruby
Chat.joins(:model).where(ruby_llm_models: { model_id: "claude-3-opus-20240229" }).find_each do |chat|
  chat.with_model("claude-opus-4-5")
end
```

For a chat that should survive on its own, configure fallbacks so the request moves to the next model instead of raising. See [Model Fallbacks]({% link _advanced/error-handling.md %}#model-fallbacks).

In Rails, a refresh deletes the rows for the models the provider no longer lists. A row one of your chats points at is the exception, with or without a foreign key to `ruby_llm_models`: RubyLLM keeps that row, stamps it with `unlisted_at`, and logs one warning per refresh naming the models it kept.

RubyLLM calls those models unlisted, not retired, because a refresh only tells it what the provider listed. A provider that dropped a model and a provider that serves a different catalog in your configured region look the same from here. Vertex AI lists `gemini-embedding-001` in `us-central1` but not in `global`, and `gemini-2.0-flash-001` the other way around.

Listing methods leave unlisted models out. `RubyLLM.models.all`, `chat_models`, `by_provider`, and the rest report what the provider lists, so a picker built from them never offers a model that has gone away:

```ruby
RubyLLM.models.chat_models
```

Resolving by id does not. `find` still returns an unlisted model, so the chats that point at one keep working:

```ruby
RubyLLM.models.find("claude-3-opus-20240229")  # resolves while the row is there
Chat.last.to_llm                               # so an old chat does not raise
```

It is a model you name directly, in code or in a form, that raises once its row is gone.

The `unlisted` scope drives the migration pass after a refresh:

```ruby
RubyLLM.models.refresh

RubyLLM::ActiveRecord::Model.unlisted.find_each do |model|
  Chat.where(model: model).find_each do |chat|
    chat.with_model("claude-opus-4-5")
  end
end
```

`RubyLLM.models.unlisted` reports the same models from the registry, as `RubyLLM::Model` entries.

Once nothing references an unlisted model, the next refresh deletes its row. A model the provider lists again loses its `unlisted_at` on the refresh that carries it.

Only the Rails registry keeps unlisted models. The registry file and the published `models.json` hold what the last refresh returned, so an unlisted model is not in them at all.

### Replacing a Retired Model

When a provider retires a model, which chats move to which replacement is your application's decision. Point new chats at the replacement (`config.default_model`, your agents' `model`, any `with_fallbacks` lists), then update the existing chats with plain Active Record:

```ruby
# lib/tasks/models.rake
task retire_model: :environment do
  Chat.joins(:model)
      .where(ruby_llm_models: { provider: "anthropic", model_id: "claude-sonnet-4-5-20250929" })
      .find_each { |chat| chat.update!(model: "claude-sonnet-4-6", provider: "anthropic") }
end
```

Match the ID the chats store, which is the one the registry resolved (`claude-sonnet-4-5` is stored as its dated ID). Messages and usage rows keep the model and cost they recorded, so `chat.cost` still counts past spend at the old prices, and the next request sends the whole history to the replacement.

Setting the model looks the new ID up in the registry, which in Rails is RubyLLM's model table, and raises `RubyLLM::ModelNotFoundError` when it doesn't know the replacement yet. So load the registry first and check that `RubyLLM.models.find("claude-sonnet-4-6", provider: :anthropic)` finds it: run `bin/rails ruby_llm:load_models` for the installed gem's catalog, or `RubyLLM.models.refresh` for the latest one, before the task. Both replace the stored catalog. A data migration runs before a deploy loads the catalog, so call `RubyLLM.models.load_from_json` at the start of `up`, which loads the installed catalog in memory only, or `RubyLLM.models.refresh` when that catalog doesn't have the replacement either. `load_from_json` loads it in the migration's process only, so run `bin/rails ruby_llm:load_models` after migrating as well, which stores the catalog for new chats. `refresh` already stores it, and a later `ruby_llm:load_models` from an older catalog would undo it. Each process keeps the registry it read, so restart the web and job processes after the load, as a deploy does.

## Exploring and Finding Models

Use `RubyLLM.models` to explore the registry.

### Listing and Filtering

```ruby
all_models = RubyLLM.models.all

chat_models = RubyLLM.models.chat_models
embedding_models = RubyLLM.models.embedding_models
image_models = RubyLLM.models.image_models
audio_models = RubyLLM.models.audio_models

openai_models = RubyLLM.models.by_provider(:openai) # or 'openai'

# Filter by model family (e.g., all Claude Sonnet variants)
claude_sonnet_family = RubyLLM.models.by_family("claude-sonnet")

# Chain filters and use Enumerable methods
openai_vision_models = RubyLLM.models.by_provider(:openai)
                                   .select { |model| model.supports?(:vision) }

puts "Found #{openai_vision_models.count} OpenAI vision models."
```

### Finding a Specific Model

Use `find` to get a `RubyLLM::Model` object containing details about a specific model.

```ruby
model_info = RubyLLM.models.find("{{ site.models.openai_tools }}")

puts "Model: #{model_info.name}"
puts "Provider: #{model_info.provider}"
puts "Context Window: #{model_info.context_window} tokens"

# Find raises ModelNotFoundError if the ID is unknown
# RubyLLM.models.find('no-such-model-exists') # => raises ModelNotFoundError
```

### Model Aliases

Aliases in `lib/ruby_llm/aliases.json` map a short name to each provider's exact ID. Anthropic already serves its models under short IDs, so an alias matters most on Bedrock and Azure, where the same model has a longer name.

```ruby
# 'claude-haiku-4-5' maps to Bedrock's exact ID
chat = RubyLLM.chat(model: "claude-haiku-4-5", provider: :bedrock)
puts chat.model.id # => "anthropic.claude-haiku-4-5-20251001-v1:0"
```

When you call `find` without a provider, RubyLLM resolves the alias and then picks the most preferred provider that carries the model (first-party providers before aggregators). See [Model Resolution]({% link _reference/model-resolution.md %}) for the full procedure.

### Provider-Specific Resolution

Specify the provider if the same alias exists across multiple providers.

```ruby
model_anthropic = RubyLLM.models.find("{{ site.models.anthropic_current }}", provider: :anthropic)

model_bedrock = RubyLLM.models.find("{{ site.models.anthropic_current }}", provider: :bedrock)
```

When you pass a provider, RubyLLM resolves aliases first. For Bedrock, it then applies region/inference-profile resolution (for example `us.` prefixes) before falling back to an exact ID match. See [Model Resolution]({% link _reference/model-resolution.md %}) for the exact order, step by step.

## Next Steps

*   [Tokens and Costs]({% link _core_features/cost-and-usage-tracking.md %}) - turn token usage into a `RubyLLM::Cost` object and aggregate costs across messages.
*   [Custom Endpoints and Unlisted Models]({% link _reference/custom-endpoints.md %}) - target OpenAI-compatible endpoints and use model IDs the registry doesn't list.
*   [Models]({% link _reference/available-models.md %}) - browse every model currently registered with RubyLLM.
