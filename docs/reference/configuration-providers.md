# Provider Setup and Custom Endpoints

<p class="fs-6 fw-300">Configure provider credentials and connect to hosted or local APIs through compatible endpoints.</p>

After reading this guide, you will know:

* How to configure API keys for every supported provider.
* How to set OpenAI organization and project headers.
* How to authenticate with Bedrock credential providers and Vertex AI service accounts.
* How to connect to OpenAI-compatible and Jev-compatible endpoints.
* What each provider's base URL contains, so a custom one ends in the right place.

## API Keys

Configure API keys only for the providers you use. RubyLLM won't complain about missing keys for providers you never touch. This block lists every provider setting.

RubyLLM resolves the provider from the model registry. Pass `provider:` when you want another host for that model or use a custom deployment. See [Model Resolution](model-resolution.md).

```ruby
RubyLLM.configure do |config|
  # Anthropic
  config.anthropic_api_key = ENV["ANTHROPIC_API_KEY"]
  config.anthropic_api_base = ENV["ANTHROPIC_API_BASE"] # Optional, defaults to https://api.anthropic.com, with no path

  # Azure
  config.azure_api_base = ENV["AZURE_API_BASE"] # Azure OpenAI or Foundry resource endpoint
  config.azure_api_key = ENV["AZURE_API_KEY"] # use this or
  config.azure_ai_auth_token = ENV["AZURE_AI_AUTH_TOKEN"] # this
  # config.azure_deployments = { 'gpt-4o-global' => 'gpt-4o' } # optional deployment names

  # Bedrock
  config.bedrock_api_key = ENV["AWS_ACCESS_KEY_ID"]
  config.bedrock_secret_key = ENV["AWS_SECRET_ACCESS_KEY"]
  config.bedrock_region = ENV["AWS_REGION"] # Required for Bedrock
  config.bedrock_session_token = ENV["AWS_SESSION_TOKEN"] # For temporary credentials
  # config.bedrock_credential_provider = Aws::InstanceProfileCredentials.new # Optional Aws::CredentialProvider
  config.bedrock_api_base = ENV["BEDROCK_API_BASE"] # optional custom Bedrock endpoint
  config.bedrock_mantle_api_base = ENV["BEDROCK_MANTLE_API_BASE"] # optional custom bedrock-mantle endpoint
  config.bedrock_batch_s3_uri = ENV["BEDROCK_BATCH_S3_URI"] # s3://bucket/prefix for batches and large attachments
  config.bedrock_batch_role_arn = ENV["BEDROCK_BATCH_ROLE_ARN"] # IAM role Bedrock assumes for batch jobs
  config.bedrock_video_s3_uri = ENV["BEDROCK_VIDEO_S3_URI"] # s3://bucket/prefix for generated videos
  config.bedrock_guardrail_id = ENV["BEDROCK_GUARDRAIL_ID"] # optional, see Guardrails below
  config.bedrock_guardrail_version = ENV["BEDROCK_GUARDRAIL_VERSION"]

  # Cohere
  config.cohere_api_key = ENV["COHERE_API_KEY"]
  config.cohere_api_base = ENV["COHERE_API_BASE"] # optional custom Cohere endpoint

  # Deepgram
  config.deepgram_api_key = ENV["DEEPGRAM_API_KEY"]
  config.deepgram_api_base = ENV["DEEPGRAM_API_BASE"] # Optional, for self-hosted deployments

  # DeepSeek
  config.deepseek_api_key = ENV["DEEPSEEK_API_KEY"]
  config.deepseek_api_base = ENV["DEEPSEEK_API_BASE"] # optional custom DeepSeek endpoint

  # ElevenLabs
  config.elevenlabs_api_key = ENV["ELEVENLABS_API_KEY"]
  config.elevenlabs_api_base = ENV["ELEVENLABS_API_BASE"] # Optional, for the regional residency endpoints

  # Gemini
  config.gemini_api_key = ENV["GEMINI_API_KEY"]
  config.gemini_api_base = ENV["GEMINI_API_BASE"] # Optional, defaults to https://generativelanguage.googleapis.com/v1beta

  # GPUStack
  config.gpustack_api_base = ENV["GPUSTACK_API_BASE"]
  config.gpustack_api_key = ENV["GPUSTACK_API_KEY"]

  # Hetzner
  config.hetzner_api_key = ENV["HETZNER_API_KEY"] # Token from the Hetzner Console
  config.hetzner_api_base = ENV["HETZNER_API_BASE"] # Optional, defaults to https://inference.hetzner.com/v1

  # Meta
  config.meta_api_key = ENV["META_API_KEY"] # Key from dev.meta.ai
  config.meta_api_base = ENV["META_API_BASE"] # Optional, defaults to https://api.meta.ai/v1
  # MiniMax
  config.minimax_api_key = ENV["MINIMAX_API_KEY"]
  config.minimax_api_base = ENV["MINIMAX_API_BASE"] # Optional, defaults to https://api.minimax.io/anthropic

  # Mistral
  config.mistral_api_key = ENV["MISTRAL_API_KEY"]
  config.mistral_api_base = ENV["MISTRAL_API_BASE"] # optional custom Mistral endpoint

  # Moonshot AI
  config.moonshot_api_key = ENV["MOONSHOT_API_KEY"]
  config.moonshot_api_base = ENV["MOONSHOT_API_BASE"] # Optional, defaults to https://api.moonshot.ai/v1

  # Ollama
  config.ollama_api_base = "http://localhost:11434/v1"
  config.ollama_api_key = ENV["OLLAMA_API_KEY"] # optional for authenticated/remote Ollama endpoints

  # Ollama Cloud
  config.ollama_cloud_api_key = ENV["OLLAMA_CLOUD_API_KEY"] # Key from ollama.com/settings/keys
  config.ollama_cloud_api_base = ENV["OLLAMA_CLOUD_API_BASE"] # Optional, defaults to https://ollama.com/v1

  # OpenAI
  config.openai_api_key = ENV["OPENAI_API_KEY"]
  config.openai_api_base = ENV["OPENAI_API_BASE"] # Optional, defaults to https://api.openai.com/v1
  config.openai_organization_id = ENV["OPENAI_ORG_ID"] # optional, see Organization and Project Headers
  config.openai_project_id = ENV["OPENAI_PROJECT_ID"]
  # config.openai_use_system_role = true # optional, see System Role Compatibility
  # config.openai_protocol = :chat_completions # only to use Chat Completions by default; every provider has a <provider>_protocol setting

  # OpenRouter
  config.openrouter_api_key = ENV["OPENROUTER_API_KEY"]
  config.openrouter_api_base = ENV["OPENROUTER_API_BASE"] # optional custom OpenRouter endpoint
  config.openrouter_app_url = "https://myapp.com" # Optional app attribution for OpenRouter rankings
  config.openrouter_app_name = "My App" # Optional app display name in OpenRouter rankings

  # Perplexity
  config.perplexity_api_key = ENV["PERPLEXITY_API_KEY"]
  config.perplexity_api_base = ENV["PERPLEXITY_API_BASE"] # optional custom Perplexity endpoint

  # QwenCloud
  config.qwencloud_api_key = ENV["QWENCLOUD_API_KEY"]
  config.qwencloud_api_base = ENV["QWENCLOUD_API_BASE"] # Optional, defaults to the Singapore region

  # TypeSafe
  config.typesafe_api_key = ENV["TYPESAFE_API_KEY"]
  config.typesafe_api_base = ENV["TYPESAFE_API_BASE"] # optional custom endpoint

  # Vertex AI
  config.vertexai_project_id = ENV["GOOGLE_CLOUD_PROJECT"]
  config.vertexai_location = ENV["GOOGLE_CLOUD_LOCATION"] # a region, "global", or the multi-regions "eu" and "us"
  config.vertexai_credentials = ENV["VERTEXAI_CREDENTIALS"] # Optional: credentials JSON, such as a service account key
  config.vertexai_api_base = ENV["VERTEXAI_API_BASE"] # optional custom Vertex AI endpoint
  config.vertexai_ranking_api_base = ENV["VERTEXAI_RANKING_API_BASE"] # optional Discovery Engine endpoint
  config.vertexai_ranking_config = ENV["VERTEXAI_RANKING_CONFIG"] # optional full rankingConfig resource name
  config.vertexai_batch_gcs_uri = ENV["VERTEXAI_BATCH_GCS_URI"] # gs://bucket/prefix for batches and large attachments
  config.vertexai_token_timeout = 10 # optional seconds to wait for an access token

  # xAI
  config.xai_api_key = ENV["XAI_API_KEY"]
  config.xai_api_base = ENV["XAI_API_BASE"] # optional custom xAI endpoint
  config.xai_management_api_key = ENV["XAI_MANAGEMENT_API_KEY"] # optional, for vector stores

  # Z.ai
  config.zai_api_key = ENV["ZAI_API_KEY"]
  config.zai_api_base = ENV["ZAI_API_BASE"] # Optional, defaults to https://api.z.ai/api/paas/v4
end
```

> [!NOTE]
> Attempting to use an unconfigured provider will raise `RubyLLM::ConfigurationError`. Only configure what you need.

## ChatGPT

Use [Sign in with ChatGPT](https://developers.openai.com/siwc/token-sharing-open-source/) to request ChatGPT plan usage. Your application handles registration, consent, token validation, secure storage and refresh. Paid and remotely hosted apps need OpenAI approval. A regular sign-in alone grants no inference access.

```ruby
context = RubyLLM.context { |config| config.chatgpt_token = current_user.chatgpt_access_token }
models = RubyLLM::Providers::ChatGPT.new(context.config).list_models
chat = context.chat(model: models.fetch(0).id, provider: :chatgpt)
chat.ask("Summarize this week's report") { |chunk| print chunk.content }
```

Create a separate context for each authorized user. Refresh model choices when accounts change. Only treat a successfully returned message as complete. A plan limit can interrupt an answer after text has appeared. RubyLLM does not switch to your OpenAI API key unless you configure an OpenAI fallback with `with_fallbacks`.

## Local agents over ACP

Choose the agent with `provider:`. RubyLLM speaks the [Agent Client Protocol](https://agentclientprotocol.com/get-started/introduction) over standard input and output. Install the executable on your PATH and sign in using the agent's own application.

| Provider | Command | Configuration |
| --- | --- | --- |
| `:antigravity` | `agy acp` | `antigravity_home` |
| `:codex` | `codex-acp` | `codex_home` |
| `:claude_code` | `claude-agent-acp` | `claude_code_home` |
| `:copilot` | `copilot --acp --stdio` | `copilot_home` |

Run as the person who owns the login on a Unix system. Explicitly enable the provider for that operating system account. Choose a model ID the agent offers, or pass `"default"` to keep its selection.

```ruby
RubyLLM.configure { |config| config.antigravity_home = Dir.home }
chat = RubyLLM.chat(model: ENV.fetch("AGENT_MODEL"), provider: :antigravity)
chat.ask("Summarize this report") { |chunk| print chunk.content }
```

RubyLLM speaks ACP directly in Ruby. No Node installation, npm packages, separate MCP executable or listening socket are required by the gem. Choose standalone builds of your agents. [Claude's release archives](https://github.com/agentclientprotocol/claude-agent-acp/releases) include both executables. For [Codex](https://github.com/agentclientprotocol/codex-acp), use a compiled adapter with the Codex executable. The npm distribution of that adapter needs its own JavaScript runtime.

Each step starts a fresh session with your text transcript. Ruby tools require the agent to advertise [MCP over ACP](https://agentclientprotocol.com/rfds/mcp-over-acp). Claude and Codex advertised this capability in testing. The tested Copilot and Antigravity ACP commands support chat and streaming only. When you attach tools to an incompatible agent, RubyLLM raises a configuration error before sending the conversation. Copilot also supports tools through the token configuration below.

RubyLLM handles application tool calls and their approval checks. The client declines agent permission requests and exposes no editor file or terminal operations. The agent itself can still use its own built-in tools and credentials. Use only a trusted agent in an isolated environment. Its account, billing, terms and data handling apply. ACP does not guarantee subscription coverage. For Copilot, configure either a local profile or a user token.

### Active Record

Run each person's agent in a dedicated isolated worker under their own OS account. A home directory setting alone cannot isolate credentials. Never serve multiple users from a shared login. Pass runtime configuration again when a job loads the chat.

```ruby
context = RubyLLM.context { |config| config.codex_home = Dir.home }
chat = Chat.create!(provider: :codex, model: ENV.fetch("AGENT_MODEL"), context: context)
chat.ask("Read this report")
Chat.find(chat.id).with_context(context).ask("What should I follow up on?")
```

The chat stores the provider, model and messages. The worker must check ownership before loading the transcript. The local agent may keep its own logs and history.

## GitHub Copilot

Use a separate context for each person. Your app handles [GitHub OAuth](https://docs.github.com/en/copilot/how-tos/copilot-sdk/setup/github-oauth), stores and refreshes the user token, and checks consent before sharing conversation history and tool results with GitHub. Usage counts against that person's Copilot plan. Their plan and organization policies determine which models they can use.

Install the [standalone GitHub Copilot CLI](https://github.com/github/copilot-cli/releases/tag/v1.0.127) on your PATH. RubyLLM speaks its version 4 JSON-RPC protocol directly over standard input and output. Pin the tested CLI version (1.0.127) and check compatibility before upgrading. No Node.js installation or npm packages are required.

```ruby
context = RubyLLM.context { |config| config.copilot_token = current_user.copilot_token }
chat = context.chat(model: ENV.fetch("COPILOT_MODEL"), provider: :copilot)
chat.with_tools(Weather).ask("How warm is Berlin?") { |chunk| print chunk.content }
```

Set `COPILOT_MODEL` to a model ID available to the user. Each step starts a fresh CLI session. The CLI receives the text history and descriptions of your tools. It has no built-in tools, project settings or saved login. RubyLLM runs requested tools in your app, including the usual approval checks, then sends their results on the next step. A tool loop can use multiple requests. No other provider is tried unless your app explicitly configures a fallback.

RubyLLM limits incoming CLI traffic to 4 MiB per step, including headers and event data. Exceeding that limit raises `RubyLLM::Error`.

This integration supports text, streaming and local tools. Attachments, structured output, provider-hosted tools and generation controls aren't supported.

## TypeSafe

Set `typesafe_api_key` to use TypeSafe's Jev models with [Judgments](../advanced/judgments.md):

```ruby
RubyLLM.configure do |config|
  config.typesafe_api_key = ENV.fetch("TYPESAFE_API_KEY")
end
```

Jev answers probability, choice, and score questions about text or structured data. Use `RubyLLM::Judge` or `RubyLLM.judge`; it does not generate chat messages.

For a local server that implements the same API, see [Jev-Compatible APIs](#jev-compatible-apis).

## Ollama Cloud

Ollama Cloud runs the large open models on Ollama's servers. It speaks the same wire format as local Ollama, but it lives at `https://ollama.com/v1` and requires a key, so it is a separate provider:

```ruby
RubyLLM.configure do |config|
  config.ollama_cloud_api_key = ENV["OLLAMA_CLOUD_API_KEY"] # ollama.com/settings/keys
end

RubyLLM.chat(model: "gpt-oss:120b", provider: :ollama_cloud).ask "Hello from Ollama Cloud"
```

Because `:ollama` and `:ollama_cloud` are separate providers, you can point one at your own machine and the other at the hosted service in the same process:

```ruby
RubyLLM.configure do |config|
  config.ollama_api_base = "http://localhost:11434/v1"
  config.ollama_cloud_api_key = ENV["OLLAMA_CLOUD_API_KEY"]
end

RubyLLM.chat(model: "qwen3", provider: :ollama)              # your GPU
RubyLLM.chat(model: "gpt-oss:120b", provider: :ollama_cloud) # Ollama's GPUs
```

Model names differ between the two. Locally, cloud models carry a `-cloud` suffix (`gpt-oss:120b-cloud`) because your Ollama offloads them; the hosted API serves the plain name (`gpt-oss:120b`). Use the plain name with `:ollama_cloud`.

Ollama retires cloud models regularly, so the shipped registry lags what the service serves today. RubyLLM accepts any model ID you give `:ollama_cloud` without a registry entry, and `refresh` pulls the live catalog:

```ruby
RubyLLM.models.refresh
RubyLLM.models.by_provider(:ollama_cloud).map(&:id)
```

Ollama Cloud does not support [structured output](../core-features/structured-output.md); use local Ollama or another provider when you need a schema.

Ollama Cloud does not serve embeddings, speech, transcription, image generation, or moderation, so those operations raise an error on `:ollama_cloud`. Use another provider, or local Ollama with a model that offers them.

[Judgments](../advanced/judgments.md) on `clef:27b` need a paid Ollama plan or usage credits.

## Hetzner

Hetzner Inference serves open-weight models from Hetzner's data centers. Create an Inference Token in the Hetzner Console and set `hetzner_api_key`:

```ruby
RubyLLM.configure do |config|
  config.hetzner_api_key = ENV["HETZNER_API_KEY"]
end

RubyLLM.chat(model: "<%= site.models.hetzner_chat %>", provider: :hetzner).ask "Hello from Hetzner"
RubyLLM.embed("Hello from Hetzner", model: "<%= site.models.embedding_hetzner %>", provider: :hetzner)
```

RubyLLM accepts any model ID you give `:hetzner` without a registry entry, so models Hetzner adds work right away, and `refresh` pulls the live catalog:

```ruby
RubyLLM.models.refresh
RubyLLM.models.by_provider(:hetzner).map(&:id)
```

Only `<%= site.models.hetzner_vision %>` accepts images, and RubyLLM sends them inline, including remote ones. Text files are sent as text. PDFs, other documents and audio raise `RubyLLM::UnsupportedAttachmentError` before the request is sent.

`with_thinking(effort:)` sends `reasoning_effort` as you give it. The GLM models document `:low`, `:high` and `:max`, and Kolibri 1 every level from `:none` to `:max`. The GLM models always think a little, so they have no off control.

Hetzner caches prompts by itself and takes no cache options, so RubyLLM leaves out `with_caching` options and `cache_until_here` boundaries. Cached tokens are reported as `cache_read`; tokens written to the cache stay in `input`, the price Hetzner bills them at.

`chat.count_tokens` and `RubyLLM.count_tokens` work on the chat models through Hetzner's Anthropic-compatible counting route, including instructions, tools and images.

When the token's monthly spending cap is reached, Hetzner answers with a 429 that RubyLLM raises as `RubyLLM::PaymentRequiredError` without retrying. Raise the cap in the Hetzner Console.

## Meta

Meta's Model API serves the Muse models. Create an API key at dev.meta.ai and set `meta_api_key`:

```ruby
RubyLLM.configure do |config|
  config.meta_api_key = ENV["META_API_KEY"]
end

RubyLLM.chat(model: "muse-spark-1.3").ask "Hello from Muse"
```

RubyLLM talks to Meta through its Responses API, which carries the model's encrypted reasoning from one turn to the next, so tool loops keep their chain of thought. Meta runs web search as a provider tool, `with_provider_tools(:web_search)`, and caches prompts by itself. `with_caching` takes `key:` and a `ttl:` of `"in_memory"` or `"24h"`.

Meta won't fetch many remote images, so RubyLLM downloads them and sends them inline.

`muse-voice-transcribe-1.0` transcribes WAV only: mono, 16-bit PCM at 16 or 24 kHz, up to 10 minutes. Convert other audio first. Meta gives `language:` as a hint in its own words, such as `language: "English"`, and `prompt:` as keywords that bias recognition. Pass `speaker_names: []` for speaker labels, and a block streams the transcript over Server-Sent Events.

Model ids ending in `-contributor`, like `muse-spark-1.3-contributor`, run the same model in Meta's Contributor mode: much cheaper tokens, in exchange for letting Meta train future models on everything you send and get back. Use them for synthetic test and evaluation prompts, never for your users' data or anything you can't share. See Meta's [pricing and rate limits](https://dev.meta.ai/docs/pricing-rate-limits) for the terms and the lower request limits.

## MiniMax

MiniMax chats use its Anthropic-compatible Messages API by default. Create a key on the MiniMax platform and set `minimax_api_key`:

```ruby
RubyLLM.configure do |config|
  config.minimax_api_key = ENV["MINIMAX_API_KEY"]
end

RubyLLM.chat(model: "MiniMax-M3.1-Flash").ask "Hello from MiniMax"
```

Keys from MiniMax's China platform only work on its own endpoint. Point `minimax_api_base` at it:

```ruby
RubyLLM.configure do |config|
  config.minimax_api_key = ENV["MINIMAX_API_KEY"]
  config.minimax_api_base = "https://api.minimax.cn/anthropic"
end
```

MiniMax-M4 also accepts video on the Responses API. If you enable web search on a chat that contains a video, RubyLLM can return the cited pages in `message.web_sources`. You can select this route explicitly with `protocol: :responses`.

```ruby
chat = RubyLLM.chat(model: "<%= site.models.minimax_video_chat %>", provider: :minimax, assume_model_exists: true)
message = chat.with_provider_tools(:web_search).ask("Describe the clip and find a source.", with: "clip.mp4")
message.web_sources
```

The same key reaches MiniMax's media API. These models aren't in the model registry, so pass `provider: :minimax, assume_model_exists: true`:

```ruby
RubyLLM.paint "A red kite over the sea", model: "image-01", provider: :minimax, assume_model_exists: true
RubyLLM.animate "A wave at sunset", model: "MiniMax-H3-Lite", provider: :minimax, assume_model_exists: true
RubyLLM.speak "Hello", model: "speech-2.8-turbo", voice: "English_expressive_narrator", provider: :minimax,
                                                  assume_model_exists: true
RubyLLM.transcribe "meeting.mp3", model: "asr-1.0", provider: :minimax, assume_model_exists: true
```

`paint` with `with:` keeps a person's likeness from a reference image; MiniMax has no masks. `animate` defaults to 768P, five seconds and 16:9 where the endpoint requires them, and `provider_options:` changes them. `transcribe` labels speakers with `speaker_names: []`. Files need a `purpose:` when uploaded; only generated files can be downloaded.

MiniMax decides on its own when to call your tools: it accepts no `with_tool_options(choice:)` other than `:auto`. Of the [provider tools](../tools/provider-tools.md), it runs only `with_provider_tools(:web_search)`, a beta on MiniMax's side; the others raise `RubyLLM::UnsupportedServerToolError`.

## Moonshot AI

Moonshot AI serves the Kimi models. Create an API key on the Kimi platform and set `moonshot_api_key`:

```ruby
RubyLLM.configure do |config|
  config.moonshot_api_key = ENV["MOONSHOT_API_KEY"]
end

RubyLLM.chat(model: "kimi-k3").ask "Hello from Kimi"
```

Keys from Moonshot's China platform only work on its own endpoint. Point `moonshot_api_base` at it:

```ruby
RubyLLM.configure do |config|
  config.moonshot_api_key = ENV["MOONSHOT_API_KEY"]
  config.moonshot_api_base = "https://api.moonshot.cn/v1"
end
```

Kimi models read images only from the request itself, so RubyLLM sends remote images inline. Kimi models can't read an attached document either, so RubyLLM uploads PDFs, Word files and spreadsheets to Kimi's Files API and sends the extracted text in the message. Kimi keeps those uploads in your account's file storage, 10 GiB by default. Audio raises `RubyLLM::UnsupportedAttachmentError` before the request is sent. Kimi models fix their own temperature and reject any other, so leave `with_temperature` unset. Kimi K2.6 ignores a schema while it thinks, so turn thinking off with `with_thinking(false)` to get structured output from it; Kimi K3 follows a schema either way.

Hosted web search runs on Kimi's Responses API, so select that protocol. Kimi bills each search it runs:

```ruby
RubyLLM.chat(model: "kimi-k3", provider: :moonshot, protocol: :responses)
       .with_provider_tools(:web_search)
       .ask "What changed in Ruby this week?"
```

`RubyLLM.ocr` reads a document through the same Files API and removes the upload afterward. Kimi's extraction takes no model, so pass any Kimi model to name the provider. It returns the whole document as one page, so `pages:` raises `ArgumentError`, and images are not supported.

## QwenCloud

QwenCloud is Alibaba's platform for its Qwen models. It also hosts DeepSeek, GLM, and Kimi models. Create an API key in the [QwenCloud console](https://home.qwencloud.com/api-keys) and set `qwencloud_api_key`:

```ruby
RubyLLM.configure do |config|
  config.qwencloud_api_key = ENV["QWENCLOUD_API_KEY"]
end

RubyLLM.chat(model: "qwen4-max").ask "Hello from QwenCloud"
```

A key works only in the region that issued it, and RubyLLM calls Singapore by default. For another region, set `qwencloud_api_base` to the endpoint that matches your key. In mainland China, use a key from the [Qianwen AI Platform](https://platform.qianwenai.com/home/api-keys) with its Beijing endpoint:

```ruby
RubyLLM.configure do |config|
  config.qwencloud_api_key = ENV["QIANWEN_API_KEY"]
  config.qwencloud_api_base = "https://cn-beijing.maas.qianwenaiapi.com/compatible-mode/v1"
end
```

To call two regions from one application, give each its own [context](configuration-connection.md#contexts-isolated-configurations). Which models you can call, and what they cost, depends on the region and your workspace.

Name the provider for a model that its maker serves too, such as `kimi-k3`:

```ruby
RubyLLM.chat(model: "kimi-k3", provider: :qwencloud)
```

[Thinking](../core-features/thinking.md) takes an effort or a budget, not both. With thinking on, QwenCloud accepts only `:auto` and `:none` for `with_tool_options(choice:)`, and several older models can't return structured output, so turn it off with `with_thinking(false)` when you need either.

`cache_until_here` works on every model with explicit caching. `with_caching` adds an automatic boundary on the Qwen4 and Kimi K3 models, and only those take a `ttl:`, of five minutes or one hour; the other models cache repeated prompts by themselves. QwenCloud has no cache keys, so `key:` raises `ArgumentError`. See [Prompt Caching](../core-features/prompt-caching.md).

Attach images, videos, audio, and PDFs to models that read them. Audio needs a model such as `qwen3.8-omni-flash`, and QwenCloud reads PDFs mostly in the Beijing region.

Embedding models aren't in the model catalog, so name the provider and pass `assume_model_exists: true`:

```ruby
RubyLLM.embed("Ruby is a programmer's best friend", model: "text-embedding-v4", provider: :qwencloud,
                                                    assume_model_exists: true)
```

## Z.ai

Z.ai serves Zhipu's GLM models. Create an API key on the Z.ai platform and set `zai_api_key`:

```ruby
RubyLLM.configure do |config|
  config.zai_api_key = ENV["ZAI_API_KEY"]
end

RubyLLM.chat(model: "glm-5.3").ask "Hello from Z.ai"
```

BigModel, Zhipu's platform in China, serves the same API with its own keys. Point `zai_api_base` at it:

```ruby
RubyLLM.configure do |config|
  config.zai_api_key = ENV["BIGMODEL_API_KEY"]
  config.zai_api_base = "https://open.bigmodel.cn/api/paas/v4"
end
```

GLM-5.3 Flash and FlashX and the vision models, whose names carry a `v`, accept images alongside text; the other GLM models take text only. Other attachments, apart from files uploaded to Z.ai, raise `RubyLLM::UnsupportedAttachmentError` before the request is sent. Z.ai caches repeated prompts by itself, so `with_caching` sends nothing, and it accepts no `with_tool_options(choice:)` other than `:auto`.

GLM-5.3 Flash always thinks, so `with_thinking(false)` raises, and it takes only the efforts `:low`, `:high`, and `:max`: Z.ai rejects any other.

Beyond chat, Z.ai serves token counting through `chat.count_tokens`, video through `RubyLLM.animate`, and document parsing through `RubyLLM.ocr`. Its tokenizer counts messages and tools, and leaves out structured output and thinking settings. CogVideoX and GLM-OCR aren't in the model catalog, so name the provider and pass `assume_model_exists: true`:

```ruby
RubyLLM.animate("A calm ocean wave at sunset", model: "cogvideox-3", provider: :zai, assume_model_exists: true,
                                               provider_options: { quality: "speed", duration: 5 })
RubyLLM.ocr("scan.pdf", model: "glm-ocr", provider: :zai, assume_model_exists: true)
```

`RubyLLM.upload("report.pdf", provider: :zai)` stores a PDF or Office file with Z.ai, purpose `user_data` by default, and GLM-5.3 Flash can read it as a chat attachment. Z.ai has no way to read an uploaded file back, so `RubyLLM::UploadedFile.find` and `download` raise an error.

## Bedrock Credential Providers

For IAM roles, assume-role flows, and rotating credentials, configure an AWS SDK credential provider instead of static keys:

```ruby
require "aws-sdk-core"

RubyLLM.configure do |config|
  config.bedrock_region = "us-east-1"
  config.bedrock_credential_provider = Aws::InstanceProfileCredentials.new
end
```

`bedrock_credential_provider` can be any object that responds to `#credentials`, including `Aws::AssumeRoleCredentials` and `Aws::SharedCredentials`. When it is set, RubyLLM uses it instead of `bedrock_api_key`, `bedrock_secret_key`, and `bedrock_session_token`.

## Bedrock Converse and Mantle Endpoints

RubyLLM selects the Bedrock endpoint from the model registry. Converse and Mantle use the same credentials and region. Claude models speak the Anthropic Messages API through InvokeModel on the Converse host, so they keep Anthropic features such as tool search. Pass `protocol: :converse` on a chat, or set `config.bedrock_protocol = :converse`, to send Claude through Converse instead.

Streaming through Converse or InvokeModel needs the `aws-eventstream` gem, which RubyLLM loads when a stream starts. Add `gem "aws-eventstream"` to your Gemfile. Mantle streams without it.

For a custom endpoint, set `bedrock_api_base` for Converse or `bedrock_mantle_api_base` for Mantle. Either can include a port and a path, such as `http://gateway:8080/bedrock`. Requests go under that path. See [Model Resolution](model-resolution.md) for protocol selection.

### Guardrails

To use [moderation](../getting-started/moderation.md) with Bedrock, configure an existing guardrail and give your credentials permission to apply it:

```ruby
RubyLLM.configure do |config|
  config.bedrock_guardrail_id = ENV.fetch("BEDROCK_GUARDRAIL_ID")
  config.bedrock_guardrail_version = ENV.fetch("BEDROCK_GUARDRAIL_VERSION")
end
```

## OpenAI Organization & Project Headers

For OpenAI users with multiple organizations or projects:

```ruby
RubyLLM.configure do |config|
  config.openai_api_key = ENV["OPENAI_API_KEY"]
  config.openai_organization_id = ENV["OPENAI_ORG_ID"]  # Billing organization
  config.openai_project_id = ENV["OPENAI_PROJECT_ID"]    # Usage tracking
end
```

These headers are optional and only needed for organization-specific billing or project tracking.

## Azure Deployments

Pass your Azure deployment name as `model:`. It can differ from the underlying model's name. Listing a model in the catalog does not mean your resource has a deployment for it.

Set `azure_api_base` to your resource URL, deployment URL, or `/openai/v1` base. Use a deployment that supports the operation you call.

`RubyLLM.ocr` on Foundry's Mistral document models needs `azure_api_base` to be the resource's `services.ai.azure.com` endpoint, and `azure_api_key` or `azure_ai_auth_token`.

`RubyLLM.moderate` raises `RubyLLM::Error` for `:azure`. Live requests to Foundry's moderations route returned 404 on resource and project endpoints, and the model catalog holds no moderation model. Azure AI Content Safety is a separate product.

When a deployment name differs from the model it deploys, declare it so RubyLLM uses that model's registry entry for pricing, limits, and capabilities:

```ruby
RubyLLM.configure do |config|
  config.azure_api_base = "https://acme.openai.azure.com"
  config.azure_deployments = { "gpt-4o-global" => "gpt-4o" }
end

chat = RubyLLM.chat(model: "gpt-4o-global", provider: :azure)
chat.model.id # => "gpt-4o-global", the name sent to Azure
```

The chat keeps the deployment name for requests and takes everything else from the `gpt-4o` entry. In Rails, a model row created for the deployment takes that entry's metadata; a row that already existed keeps what it has. Names you don't declare are sent as given, and a declared model the registry doesn't know raises `RubyLLM::ConfigurationError`.

For a custom Cohere embedding deployment name or a dedicated serverless endpoint, select the protocol in a context:

```ruby
cohere = RubyLLM.context do |config|
  config.azure_api_base = ENV.fetch("AZURE_COHERE_ENDPOINT")
  config.azure_api_key = ENV.fetch("AZURE_COHERE_API_KEY")
  config.azure_protocol = :cohere
end

embedding = cohere.embed(
  "Ruby frameworks",
  model: ENV.fetch("AZURE_COHERE_DEPLOYMENT"),
  provider: :azure,
  task_type: "search_query"
)
```

Use the endpoint and key belonging to that deployment. For image-only Embed v3 requests, use the registered model name as the deployment name; custom names use the Embed v4 media format. See [Embeddings](../getting-started/embeddings.md) for text and image inputs.

## Vertex AI Authentication Configuration

RubyLLM authenticates to Vertex AI in one of two ways:

- Application Default Credentials (ADC)
- A credentials JSON via `config.vertexai_credentials`, such as a service account key or an `external_account` configuration for [Workload Identity Federation](https://docs.cloud.google.com/iam/docs/workload-identity-federation)

If `vertexai_credentials` is not set, RubyLLM uses ADC.

`vertexai_credentials` takes the JSON that `GOOGLE_APPLICATION_CREDENTIALS` would point to. RubyLLM accepts the `service_account`, `authorized_user` and `external_account` types, and reads a JSON without a `type` that holds a `private_key` and a `client_email` as a service account key. For an `external_account`, `token_url` and `service_account_impersonation_url` must be `https://*.googleapis.com` URLs, and RubyLLM refuses a `credential_source` with `executable`, `url`, `region_url` or `imdsv2_session_token_url`. A `credential_source` that reads a `file` is accepted. Set it in a context to use another service account for one project:

```ruby
context = RubyLLM.context do |config|
  config.vertexai_project_id = "project-b"
  config.vertexai_credentials = File.read("/etc/gcp/project-b-credentials.json")
end
context.chat(model: "<%= site.models.gemini_current %>", provider: :vertexai).ask("Hello")
```

This JSON must come from you, never from a tenant or another user of your app. It decides which files RubyLLM reads and which URLs it calls for a token.

RubyLLM shares one access token across the process for each combination of credentials and `vertexai_token_timeout`, and refreshes it before it expires, so the Vertex AI requests that share it wait while it refreshes. Except for an `external_account`, googleauth sets no timeout on that token request and tries it six times, so a token endpoint that never answers holds those requests for minutes. Set `vertexai_token_timeout` to give up on each attempt after that many seconds. The token request still goes through Faraday's default connection, with its adapter, proxy, and TLS settings. The timeout applies to every type of credentials except `external_account`, which googleauth fetches through a connection RubyLLM cannot configure. RubyLLM raises an error when `vertexai_credentials` holds an `external_account` and `vertexai_token_timeout` is set. An `external_account` that comes from ADC fetches tokens without the timeout.

### Text to Speech

Enable the Cloud Text-to-Speech API in your Google Cloud project to speak with Chirp 3: HD voices. RubyLLM sends each request to the endpoint of your `vertexai_location`: `eu` uses `eu-texttospeech.googleapis.com`, a region such as `europe-west2` uses `europe-west2-texttospeech.googleapis.com`, and `global` uses the global endpoint. A regional or multi-regional endpoint keeps your data in that region, as Google's [regional endpoints guide](https://docs.cloud.google.com/text-to-speech/docs/endpoints) describes; the global endpoint gives no residency guarantee. Google lists the locations that serve Chirp 3: HD on its [Chirp 3: HD page](https://docs.cloud.google.com/text-to-speech/docs/chirp3-hd). `vertexai_api_base` does not apply to Text-to-Speech. See [Text to Speech](../getting-started/text-to-speech.md) for voices and formats.

### Meta Muse

Vertex AI serves Meta's Muse models, such as `<%= site.models.vertexai_muse %>`, only at the `global` location. Set `vertexai_location` to `"global"` and call the model by its bare name:

```ruby
RubyLLM.chat(model: "<%= site.models.vertexai_muse %>", provider: :vertexai, assume_model_exists: true).ask("Hello")
```

### Reranking

Enable the Discovery Engine API in your Google Cloud project and grant your credentials access to rank documents. RubyLLM uses the project's global `default_ranking_config`. Set `vertexai_ranking_config` to a full resource name if you need a different configuration, or `vertexai_ranking_api_base` for a custom endpoint. See [Reranking](../getting-started/rerank.md) for examples.

## Batch Processing

Some providers need an additional gem or storage location for [batches](../advanced/batches.md). Add the gem for the provider you use to your Gemfile:

| Provider | Gem | Configuration |
| --- | --- | --- |
| Cohere | `avro` | Required to read batch results. |
| Bedrock | `aws-sdk-s3` | Set `bedrock_batch_s3_uri` to an S3 prefix and `bedrock_batch_role_arn` to the role Bedrock assumes. |
| Vertex AI | `google-cloud-storage` | Set `vertexai_batch_gcs_uri` to a Cloud Storage prefix. |

For Bedrock, your credentials need permission to submit jobs, pass the role, and read and write the S3 prefix. The role must trust Bedrock and have access to the input and output objects. For Vertex AI, give your credentials access to submit batch jobs and read and write the Cloud Storage prefix; the service account running the job also needs access to those objects.

## GPUStack Deployments

Configure `gpustack_api_base` and `gpustack_api_key` for your GPUStack installation. The available operations depend on its deployed models and backends.

For [tokenization](../core-features/tokenization.md#tokenizing-text), [token counting](../core-features/tokenization.md#counting-a-chat-request) or [video generation](../advanced/video-generation.md), enable the model proxy and set `gpustack_api_base` to its `/model/proxy/ROUTE_ID/v1` URL, including any installation path prefix. The route ID identifies the deployment; pass its model name separately as `model:`. These operations require a vLLM tokenizer or vLLM-Omni video model respectively. The standard `/v1` gateway does not expose them.

For [provider tools](../tools/provider-tools.md), configure MCP servers on the vLLM deployment. Web search and web fetch use the `web_search_preview` label; code execution uses `code_interpreter`. The backend controls which tools are available and permitted.

## Media Generation

Most media calls use your provider's existing configuration. These services require additional setup:

| Service | Setup |
| --- | --- |
| Bedrock video | Set `bedrock_video_s3_uri` to an output prefix in the same region as the model. Allow Bedrock to write there. Add `aws-sdk-s3` to your Gemfile and give your credentials permission to list and read the output. |
| Vertex AI video | Set `vertexai_location` to a region that serves your Veo model. For Cloud Storage output, add `google-cloud-storage` to your Gemfile and give your credentials read access to the output bucket. |
| ElevenLabs Image & Video | Use a Pro plan or above and a key with Image & Video or Flows permission. The same `elevenlabs_api_key` serves audio, images, and video. Its model-listing endpoint omits media models, so pass a documented model with `assume_model_exists: true` and `provider: :elevenlabs`. |

See [Image Generation](../getting-started/image-generation.md) and [Video Generation](../advanced/video-generation.md) for inputs, output formats, and job handling.

## Custom Endpoints

### OpenAI-Compatible APIs

Connect to any OpenAI-compatible API endpoint, including local models, proxies, and custom servers:

```ruby
RubyLLM.configure do |config|
  # API key - use what your server expects
  config.openai_api_key = ENV["CUSTOM_API_KEY"]  # Or 'dummy-key' if not required

  config.openai_api_base = "http://localhost:8080/v1"  # vLLM, LiteLLM, etc.
end

chat = RubyLLM.chat(model: ENV.fetch("CUSTOM_CHAT_MODEL"), provider: :openai, assume_model_exists: true)
```

#### System Role Compatibility

OpenAI's API now uses 'developer' role for system messages, but some OpenAI-compatible servers still require the traditional 'system' role:

```ruby
RubyLLM.configure do |config|
  # For servers that require 'system' role (e.g., older vLLM, some local models)
  config.openai_use_system_role = true  # Use 'system' role instead of 'developer'

  config.openai_api_base = "http://localhost:11434/v1"  # Ollama, vLLM, etc.
  config.openai_api_key = "dummy-key"  # If required by your server
end
```

### Jev-Compatible APIs

Connect to a local judgment server through an isolated context. The server must implement the System One API used by TypeSafe:

```ruby
local = RubyLLM.context do |config|
  config.typesafe_api_base = "http://localhost:8001"
  config.typesafe_api_key = ENV.fetch("LOCAL_JUDGMENT_API_KEY", "local")
  config.default_judgment_model = ENV.fetch("LOCAL_JUDGMENT_MODEL")
end

judgment = local.judge(
  "Please refund the duplicate charge today.",
  provider: :typesafe,
  assume_model_exists: true,
  questions: {
    urgent: { type: :probability, instructions: "Does this need attention today?" }
  }
)

judgment.urgent.probability
```

Use the server's root URL without `/v1`; RubyLLM appends `/v1/systemone`. Set `LOCAL_JUDGMENT_MODEL` to a model ID the server accepts. `assume_model_exists: true` allows IDs outside the bundled registry. The placeholder key is only for servers with authentication disabled; otherwise set the server's actual key.

The context leaves hosted TypeSafe credentials unchanged. It returns the same [typed answers](../advanced/judgments.md#reading-answers) and uses the shared retries and usage tracking. Unknown pricing remains `nil`.

API compatibility does not imply the same predictions or input limits as Jev. Follow the server's installation instructions and model limits. Supply explicit question instructions for servers that require them, even when your answer descriptions already express the question.

### Gemini API Versions

Gemini offers two API versions: `v1` (stable) and `v1beta` (early access). RubyLLM defaults to `v1beta` for access to the latest features, but you can switch to `v1` to support older models:

```ruby
RubyLLM.configure do |config|
  config.gemini_api_key = ENV["GEMINI_API_KEY"]
  config.gemini_api_base = "https://generativelanguage.googleapis.com/v1"
end
```

Some older models are only available on specific API versions. Check the [Gemini API documentation](https://ai.google.dev/gemini-api/docs/api-versions) for version-specific model availability.

### Provider-Specific API Base URLs

Every provider exposes a provider-specific `*_api_base` setting. Use these when routing a native provider API through a proxy, gateway, private network endpoint, or compatible service:

```ruby
RubyLLM.configure do |config|
  config.perplexity_api_base = ENV["PERPLEXITY_API_BASE"]
  config.mistral_api_base = ENV["MISTRAL_API_BASE"]
  config.xai_api_base = ENV["XAI_API_BASE"]
  config.bedrock_api_base = ENV["BEDROCK_API_BASE"]
  config.vertexai_api_base = ENV["VERTEXAI_API_BASE"]
end
```

Blank strings are treated as unset, so environment variables can be wired directly without causing invalid URL errors.

RubyLLM uses each base URL as you give it and adds each request's path to it, so set the base URL, not an endpoint. A trailing slash is fine. These are the base URLs RubyLLM expects, which are also the defaults where a provider has one:

| Setting | Base URL |
| --- | --- |
| `anthropic_api_base` | `https://api.anthropic.com` |
| `azure_api_base` | `https://RESOURCE.openai.azure.com`, its `/openai/v1` base, or `https://RESOURCE.openai.azure.com/openai/deployments/DEPLOYMENT` |
| `bedrock_api_base` | `https://bedrock-runtime.REGION.amazonaws.com` |
| `bedrock_mantle_api_base` | `https://bedrock-mantle.REGION.api.aws` |
| `cohere_api_base` | `https://api.cohere.com` |
| `deepgram_api_base` | `https://api.deepgram.com`; without a custom base, chat goes to `https://agent.deepgram.com` |
| `deepseek_api_base` | `https://api.deepseek.com` |
| `elevenlabs_api_base` | `https://api.elevenlabs.io` |
| `gemini_api_base` | `https://generativelanguage.googleapis.com/v1beta` |
| `gpustack_api_base` | `http://HOST/v1`, or `http://HOST/model/proxy/ROUTE_ID/v1` |
| `hetzner_api_base` | `https://inference.hetzner.com/v1` |
| `meta_api_base` | `https://api.meta.ai/v1` |
| `minimax_api_base` | `https://api.minimax.io/anthropic` |
| `mistral_api_base` | `https://api.mistral.ai/v1` |
| `moonshot_api_base` | `https://api.moonshot.ai/v1` |
| `ollama_api_base` | `http://localhost:11434/v1` |
| `ollama_cloud_api_base` | `https://ollama.com/v1` |
| `openai_api_base` | `https://api.openai.com/v1` |
| `openrouter_api_base` | `https://openrouter.ai/api/v1` |
| `perplexity_api_base` | `https://api.perplexity.ai` |
| `qwencloud_api_base` | `https://REGION.maas.qwencloudapi.com/compatible-mode/v1`; the default region is `ap-southeast-1` |
| `typesafe_api_base` | `https://api.typesafe.ai` |
| `vertexai_api_base` | `https://LOCATION-aiplatform.googleapis.com/v1beta1` |
| `xai_api_base` | `https://api.x.ai/v1` |
| `zai_api_base` | `https://api.z.ai/api/paas/v4` |

A base URL without `http://` or `https://`, or one that ends in an endpoint path RubyLLM adds itself, such as `/v1/messages`, `/chat/completions`, `/responses`, `/model/...`, or `/models/MODEL:generateContent`, raises `RubyLLM::ConfigurationError` naming the setting and the form it expects. Azure is the exception, since its own documentation uses those forms: it reads a base ending in `/models` as the resource, and one ending in `/openai/v1/responses` as the `/openai/v1` base.

A custom base URL takes the default's place, and RubyLLM adds the same path to it. For a gateway that strips its own prefix and forwards the rest, that means the prefix followed by whatever the default has after the host:

```ruby
RubyLLM.configure do |config|
  config.anthropic_api_base = "https://gateway.example.com/anthropic"
  config.openai_api_base = "https://gateway.example.com/openai/v1"
  config.gemini_api_base = "https://gateway.example.com/gemini/v1beta"
end
```

Through that gateway, `https://gateway.example.com/anthropic/v1` would forward `/v1/v1/messages`, a path Anthropic does not have. A gateway that routes another way, including one whose own prefix ends in `/v1`, needs whichever URL makes it forward the path RubyLLM adds, such as `/v1/messages` for Anthropic.

## Next Steps

- [Custom Endpoints and Unlisted Models](custom-endpoints.md) - work with models RubyLLM doesn't know about.
- [Connection, Logging and Contexts](configuration-connection.md) - timeouts, proxies, and per-tenant isolation.
- [Connection, Logging and Contexts](configuration-connection.md#all-other-settings) - every setting that isn't a provider's.
- [Model Registry](models.md) - discover, select, and refresh the model registry.
