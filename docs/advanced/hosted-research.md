# Hosted Research

<p class="fs-6 fw-300">Run a hosted research agent with remote tools and collect its report through a durable job ID</p>

After reading this guide, you will know:

* How to submit research to a hosted agent.
* How to connect a remote MCP server.
* How to retrieve a report, citations, and usage.
* How to poll, cancel, or recover an existing task.

## Run a Research Task

```ruby
report = RubyLLM.research(
  "Find the official documentation for deploying an Azure Function.",
  provider: :vertexai,
  agent: "<%= site.hosted_agents.vertexai_research %>",
  provider_tools: {
    mcp: { name: "microsoft_learn", url: "https://learn.microsoft.com/api/mcp" }
  }
)

puts report.content
report.citations
```

`research` submits one task, waits, and returns a `RubyLLM::Message`. `agent:` identifies a hosted agent, separate from a model ID or local `RubyLLM::Agent` class.

Each research task takes one prompt and runs as one job. It does not continue a previous conversation, and nothing continues it later. You can include images or PDFs with `with:`.

## Choose a Provider

Three providers run hosted research agents:

| Provider | `agent:` | Remote tools |
| --- | --- | --- |
| `:vertexai` | A Deep Research agent, such as `"<%= site.hosted_agents.vertexai_research %>"` | `:mcp`, `:web_search` |
| `:gemini` | A Deep Research agent, such as `"<%= site.hosted_agents.gemini_research %>"` | `:mcp`, `:web_search` |
| `:perplexity` | An Agent API effort level, such as `"<%= site.hosted_agents.perplexity_research %>"` | `:web_search`, `:web_fetch`, `:code_execution` |

Vertex AI serves Deep Research from the global location. Configure your [Vertex AI credentials](../getting-started/configuration.md) and select it:

```ruby
RubyLLM.configure do |config|
  config.vertexai_project_id = ENV.fetch("GOOGLE_CLOUD_PROJECT")
  config.vertexai_location = "global"
end
```

The Gemini API runs the same agent with your `gemini_api_key`.

Perplexity runs an Agent API effort level, which bundles a model, search settings, tools, and instructions. The job's `agent` reports the version that ran, such as `"high@2026-10-16.0"`; pass that value to pin the configuration:

```ruby
report = RubyLLM.research(
  "Summarize this year's Ruby releases with sources.",
  provider: :perplexity,
  agent: "<%= site.hosted_agents.perplexity_research %>",
  provider_options: { max_steps: 20 }
)
```

Each provider keeps the research job so that you can poll it by ID, and keeps no conversation for RubyLLM to continue. OpenAI and Azure OpenAI have no hosted research agent: their deep research models were retired, and background mode on a chat model is a long chat request, not a research job.

## Work with a Background Task

Use `research_later` to get the job ID immediately:

```ruby
job = RubyLLM.research_later(
  "Find the official Ruby documentation and explain where its API reference lives.",
  provider: :vertexai,
  agent: "<%= site.hosted_agents.vertexai_research %>"
)

job.id
job.status # => :pending
```

Save `job.id` in your application. A later Rails job or Ruby process can retrieve it without submitting the task again:

```ruby
job = RubyLLM::ResearchJob.find(saved_job_id, provider: :vertexai)
job.refresh

puts job.message.content if job.succeeded?
```

`job.wait(timeout: 300, interval: 5)` polls for up to five minutes. Both values are in seconds. A wait timeout raises `RubyLLM::ResearchJob::TimeoutError` and leaves the independent task running. The exception retains it as `error.job`.

In Rails, call these methods from a service or Active Job and store the remote ID on an application record. RubyLLM does not create a persisted chat or manage a research-task table for you.

## Read the Report

Read the report using the same result objects as chat:

```ruby
job.wait
report = job.message

report.content
report.citations
report.thinking
report.server_tool_calls
job.tokens
job.cost.total
```

`job.raw` preserves the original task response. A complete report has `finish_reason: :stop`. A task that reaches its output budget can return `job.incomplete?` with a partial message and `finish_reason: :max_tokens`. Failed and cancelled tasks raise when you read `message`; their status and error remain available on the job.

`job.tokens` reports task usage. `job.cost` uses the price the provider reports, such as Perplexity's, and remains unknown when the service supplies none. `report.model` names the model that ran when the provider reports one, and is `nil` for Deep Research.

Each `ResearchJob` object reports its usage to `usage.ruby_llm` and the ledger once, when it first sees the task finished. That includes a job you `find` after it finished, so collect each task in one place.

Reports can omit intermediate tool calls, thinking summaries, and citation URLs. Check for those fields before displaying them.

## Configure Remote Tools

Without `provider_tools:`, the agent uses its default tools. Pass a tool list to choose them explicitly, from the tools the table above lists for each provider.

On Vertex AI and the Gemini API, the `allowed_tools` filter uses structured entries:

```ruby
tools = {
  mcp: {
    name: "microsoft_learn",
    url: "https://learn.microsoft.com/api/mcp",
    allowed_tools: [{ tools: ["microsoft_docs_search"], mode: "auto" }]
  }
}
```

Pass this Hash as `provider_tools: tools`. Allowed remote tools run without approval pauses; approval options raise an error. Use [chat tools](../tools/provider-tools.md) for interactive approvals or local Ruby tools.

## Cancel and Recover

```ruby
job.cancel
job.cancelled?
```

Only the provider's response confirms cancellation. Some providers accept the request and stop the task shortly after, so `job.cancelled?` stays `false` until a later `refresh` reports it. Cancelling execution does not delete the provider's stored task data.

The blocking `RubyLLM.research` helper attempts a bounded cancellation if waiting times out, is interrupted, or fails before returning a handle. `RubyLLM::ResearchJob::Error` and `RubyLLM::ResearchJob::InterruptedError` retain the job. Check `error.job` to see where the task stands. `failed?` and `cancelled?` mean it has stopped. If it is still `pending?`, the provider has not confirmed that it stopped: `error.job.cancellation_error` records a cancellation request that failed, and a job without one accepted the request and is still stopping. Use the saved ID to retrieve the task again.

Each provider retains research task data according to its service policy. See the documentation for [Vertex AI](https://docs.cloud.google.com/gemini-enterprise-agent-platform/agents/use-deep-research), the [Gemini API](https://aistudio.google.com/docs/deep-research), and [Perplexity](https://docs.perplexity.ai/docs/agent-api/background-mode) for current retention, access requirements, and provider-specific agent options.

## Next Steps

* [Agentic Workflows](agentic-workflows.md): combine research with your own agents.
* [Provider Tools](../tools/provider-tools.md): search the web from an ordinary chat.
* [Citations](../core-features/citations.md): read the sources behind an answer.
