# Instrumentation Events

<p class="fs-6 fw-300">Every event RubyLLM emits, when it fires, and the payload fields your subscribers can read.</p>

After reading this guide, you will know

* Which events RubyLLM emits during a request.
* Which payload fields your subscribers can read.
* How fast each chat call answered.

Subscribe to these events as shown in [Instrumentation and Observability](../advanced/instrumentation.md).

## Events

| Event | When | Key fields |
| --- | --- | --- |
| `workflow.ruby_llm` | Around one named `RubyLLM.workflow` block | `workflow_id`, `workflow_name` |
| `workflow_step.ruby_llm` | Around one named code region within a workflow | `workflow_step_id`, `workflow_step_name` |
| `evaluation.ruby_llm` | Around one evaluation run | `evaluation_id`, `evaluation_name`, `total`, `completed`, `started_at`, `report` |
| `evaluation_trial.ruby_llm` | Around one evaluation case and repetition | `evaluation_id`, `evaluation_name`, `total`, `case`, `repetition`, `completed`, `trial` |
| `request.ruby_llm` | Around one request through a provider's connection, including its retries | `provider`, `method`, `url`, and `status` unless the request raises |
| `usage.ruby_llm` | After every finished attempt of a tracked operation, including retries and cancellations | `operation`, `provider`, `model`, `status`, `tokens`, `cost`, `owner`, and the workflow fields |
| `batch.ruby_llm` | Around one batch submission | `provider`, `provider_class`, `requests`, and `batch_id` after submission |
| `agent.ruby_llm` | Around one run of a chat an agent configured | `agent_name`, `agent_description`, `chat`, `chat_id` |
| `chat.ruby_llm` | Around one chat completion | `chat`, `provider`, `provider_class`, `model`, `model_info`, `input_messages`, `messages_after`, `response`, `streaming`, `tokens`, `cost`, `response_tokens`, `time_to_first_chunk`, `output_tokens_per_second`, `agent_name` |
| `tool_call.ruby_llm` | Around one tool execution | `tool_name`, `tool_arguments`, `tool_call_id`, `result`, `agent_name` |
| `tool_calls_capped.ruby_llm` | When a response asks for more tool calls than `with_tool_options(calls:)` allows, once the calls past the cap have their error results | `chat`, `requested`, `allowed`, `capped`, `agent_name`, `chat_id` |
| `mcp_unreachable.ruby_llm` | When a chat finds an MCP server down, listing its tools or calling one, and goes on without it, at most once a minute per server, or once per the server's `Retry-After` | `server`, `error`, `status` |
| `code_execution.ruby_llm` | Around one [code execution](../advanced/code-execution.md) run | `tool_name`, `tool_call_id`, `language`, `sandbox`, `timeout`, `network`, `duration`, `exit_code`, `timed_out`, `blocked_hosts`, `files` |
| `embedding.ruby_llm` | Around one embedding request | `input`, `dimensions`, `embedding_dimensions`, `embedding_count`, `tokens`, `cost` |
| `image.ruby_llm` | Around one image generation | `prompt`, `size`, `count`, `tokens`, `cost` |
| `video.ruby_llm` | Around one blocking video generation, including the wait for the job | `model`, `prompt`, `job_id`, `result`, `response_model`, `provider_options`, `metadata` |
| `video_job.ruby_llm` | Around one video job submission | `prompt`, `job_id` |
| `research_job.ruby_llm` | Around one hosted research job submission | `provider`, `agent`, `prompt`, `job_id`, `status` |
| `moderation.ruby_llm` | Around one moderation request | `input`, `attachment_count`, `flagged`, `tokens`, `cost` |
| `ocr.ruby_llm` | Around one OCR request | `pages` |
| `rerank.ruby_llm` | Around one reranking request | `query`, `document_count`, `top_n`, `tokens`, `cost` |
| `search.ruby_llm` | Around one web search | `query`, `limit`, `domains`, `recency`, `tokens`, `cost` |
| `fetch.ruby_llm` | Around one page fetch | `url`, `tokens`, `cost` |
| `judgment.ruby_llm` | Around one judgment | `question_count`, `attachment_count`, `tokens`, `cost` |
| `speech.ruby_llm` | Around one speech generation | `input`, `voice`, `format`, `streaming`, `audio_bytes`, `tokens`, `cost` |
| `composition.ruby_llm` | Around one music or sound generation | `prompt`, `duration`, `format`, `streaming`, `audio_bytes`, `tokens`, `cost` |
| `transcription.ruby_llm` | Around one transcription | `language`, `temperature`, `streaming`, `tokens`, `cost` |
| `tokenization.ruby_llm` | Around one tokenization | `model`, `provider`, `result` |
| `compaction.ruby_llm` | Around one compaction of a chat's history, by the provider or by RubyLLM | The same fields as `chat.ruby_llm`, except `response_tokens`, `time_to_first_chunk`, and `output_tokens_per_second` |
| `models.refresh.ruby_llm` | Around one model registry refresh | `remote_only`, `model_count`, `failed_providers` |

The `embedding`, `image`, `judgment`, `moderation`, `ocr`, `rerank`, `search`, `fetch`, `speech`, `composition`, `transcription`, and `video_job` events also carry `provider`, `provider_class`, `model`, `model_info`, `provider_options`, and `metadata`. A search or fetch runs on no model, so its `model` is `nil` and its `response_model` names the provider resource. All of them except `video_job` add `result` and `response_model` when the call succeeds.

See [Progress and Monitoring](../advanced/evaluations.md#progress-and-monitoring) in the Evaluations guide for evaluation progress, run IDs, and report payloads.

## Agent Events

`agent.ruby_llm` wraps one run of a chat an [agent](../getting-started/agents.md) configured: a turn of `ask` or `complete`, or a single `step`, `generate`, or `run_tools`. It fires however you reach the chat: through the agent, the chat that `Agent.chat` returns, or a Rails chat record from `create`, `create!`, or `find`, including its `to_llm` chat. The model calls and tool executions of the run happen inside it, so their events come first.

A run opens one event, however many moves it takes. A turn that goes on to answer a steering message queued while it ran stays in the same event, and two `ask` calls on the same chat give two events. A subagent that runs inside a tool opens its own event, nested in its parent's.

| Field | Contents |
| --- | --- |
| `agent_name` | The agent's class name, or `nil` for an anonymous agent class |
| `agent_description` | The agent's `description`, present only when it has one |
| `chat` | The `RubyLLM::Chat` that runs, the same object as in `chat.ruby_llm` |
| `chat_id` | The ID of the Rails chat record, present only for a persisted chat |

The workflow fields are added as usual. `chat.ruby_llm`, `compaction.ruby_llm`, and `tool_call.ruby_llm` also carry `agent_name` when the chat belongs to a named agent class, so subscribers can attribute model calls and tools without tracking the enclosing event.

## Tool Call Cap Events

`tool_calls_capped.ruby_llm` fires once for each model response that asks for more calls to the chat's tools than [`with_tool_options(calls:)`](../tools/tool-execution.md#limiting-tool-calls) allows. It fires without a block, once every call past the cap has its error result. A response it already capped doesn't fire again when the turn continues.

| Field | Contents |
| --- | --- |
| `chat` | The `RubyLLM::Chat` that received the response |
| `provider`, `model` | The provider and model that wrote the response, a fallback's when one stood in |
| `requested` | How many calls to the chat's tools the response asked for |
| `allowed` | The cap: how many of them may run. A call within it that waits for approval hasn't run yet |
| `capped` | How many calls got the error result instead of running |
| `agent_name` | The agent's class name, present only when a named agent class configured the chat |
| `chat_id` | The ID of the Rails chat record, present only for a persisted chat |

## MCP Events

`mcp_unreachable.ruby_llm` fires when a chat finds an [MCP server down](../tools/mcp.md#when-a-server-is-down) and goes on without its tools. It never carries the error's message, since a connection error's message can name the server's host or URL and a server's answer can quote anything.

| Field | Contents |
| --- | --- |
| `server` | The server's name |
| `error` | The error's class name, such as `"RubyLLM::ConnectionError"` or `"RubyLLM::ServiceUnavailableError"` |
| `status` | The HTTP status the server answered, such as `503`, present only when it answered with one |

## Tokens and Cost

Operations that expose normalized usage (`chat`, `embedding`, `image`, `judgment`, `moderation`, `rerank`, `search`, `fetch`, `speech`, `composition`, and `transcription`) include `payload[:tokens]` and `payload[:cost]`. Both value objects are always present. Their individual fields are `nil` when the provider did not report usage or RubyLLM could not price it. Batch, OCR, and video events expose their operation-specific fields instead.

`chat.ruby_llm` also includes `response_tokens`, the usage for that model call before earlier fallback attempts are attached to the returned message. On failure it contains any usage recorded for that call. The `tokens` field keeps its response-level meaning.

## Performance

`chat.ruby_llm` reports how fast the model answered, for comparing models and providers or for alerting on slow responses:

```ruby
ActiveSupport::Notifications.subscribe("chat.ruby_llm") do |event|
  payload = event.payload
  Rails.logger.info(
    model: payload[:model],
    time_to_first_chunk: payload[:time_to_first_chunk],
    output_tokens_per_second: payload[:output_tokens_per_second]
  )
end
```

| Field | Contents |
| --- | --- |
| `time_to_first_chunk` | Seconds from when the chat hands the model call to its provider, which renders the request and runs your `before_request` callbacks before sending it, including the connection's retries, to the first streamed chunk that carries output: text, thinking, a tool call the model or the provider makes, or a file. Present only when a chunk with output arrived, so never on a call that doesn't stream |
| `output_tokens_per_second` | The output tokens that call produced, divided by the same call's seconds until the response finished. A call that resumes an unfinished response counts only the tokens it added. Present only when the provider reported output tokens |

Both figures are Floats measured for one model call, which is one `chat.ruby_llm` event. A fallback that stands in gets its own figures, and so does the retry after a model rejects a parameter with `drop_unsupported: true`, since each is a separate call with its own event. Your `before_message` and `after_message` callbacks run outside the measured time, including the `before_message` that announces a long response while it is still in progress. `output_tokens_per_second` covers the whole call, including the wait for the first chunk, so it compares streamed and buffered calls alike. The time your streaming block spends on each chunk counts too, so keep it short when you measure.

## Usage Events

`usage.ruby_llm` fires once for every finished physical attempt of a tracked operation. Tokenization is not tracked and emits no usage event. Jobs and batches report differently, so don't treat the event count as a request count:

*   A video or research job reports when a job object first sees it finished, so another object that loads the finished job reports it again.
*   A batch reports when its results are collected, under the workflow active then: one event per successful result, and one for a failed slot only when the provider billed it. A batch picked up with `Batch.find` without its chats or requests reports once per `Batch` object, so collecting it in two places reports it twice.

The payload contains `operation`, `provider`, `model`, `status`, `tokens`, and `cost`. The values use the same objects as the rest of RubyLLM; the internal usage record is not part of the public API. Both `tokens` and `cost` are always present. Their individual fields are `nil` when an attempt may have been billed and the provider supplied no defensible figure. When an operation has a resolved model, an attempt that cannot have been billed, such as one that never reached the provider, reports zero input and output tokens. Without a resolved model, those fields stay `nil`. `cost` uses the provider's reported amount when there is one. Otherwise token-priced operations calculate it from the tokens and registry pricing, and a hosted research job, billed per task, leaves it unknown.

`model` is `nil` for operations that do not select a model, so subscribers should accept a missing model. It can also hold the provider's own resource identifier rather than a registry model ID: the hosted agent's ID for a research job, or the guardrail's `id:version` for Bedrock moderation. See [Cost and Usage Tracking](../core-features/cost-and-usage-tracking.md) for status semantics and Rails persistence.

## Workflow Fields

Every event inside a [workflow](../advanced/instrumentation.md#workflows-and-steps) carries these fields when they apply. A `usage.ruby_llm` event reports the workflow its attempt started in, even when it finishes outside that block, such as a polled video job. An attempt that started outside any workflow reports the workflow it finishes in, if any. To attribute a batch collected later to its original workflow, [re-enter that workflow](../advanced/instrumentation.md#workflows-and-steps) when you collect it.

| Field | Present |
| --- | --- |
| `workflow_id`, `workflow_name` | Inside any workflow |
| `workflow_metadata` | When the workflow was given `metadata:` |
| `workflow_step_id`, `workflow_step_name` | Inside a step |
| `workflow_step_parent_id` | Inside a nested step |
| `workflow_parent_id` | Inside a workflow nested in another workflow |
| `workflow_parent_step_id` | Inside a workflow nested within a step of another workflow |

## Other Fields

| Field | Present |
| --- | --- |
| `metadata` | When a one-shot API was called with `metadata:` |
| `exception`, `exception_object` | When an instrumented block raises and the instrumenter is `ActiveSupport::Notifications` |

Non-Rails instrumenters control their own error payload behavior.

## Context Across Concurrent Tools

When a chat runs [tools concurrently](../tools/tool-execution.md#concurrent-tool-execution), each tool call runs in its own thread or fiber. An instrumenter that keeps its current span in thread or fiber state would lose it there, so a `tool_call.ruby_llm` event would start without its parent.

An instrumenter can carry that state across by also responding to two optional methods:

*   `capture_context` returns whatever identifies the current span. RubyLLM calls it in the chat's thread before it starts the tools.
*   `with_context(value) { ... }` makes that value current for the block. RubyLLM wraps each tool call with it, in both `:threads` and `:fibers` mode.

RubyLLM uses the instrumenter of the chat's own configuration, so this works for a [context](configuration-connection.md#contexts-isolated-configurations) with its own instrumenter too. An instrumenter that wraps another one passes both methods through, keeping the inner one's context:

```ruby
class TracingInstrumenter
  def initialize(inner)
    @inner = inner
  end

  def instrument(name, payload, &block)
    Tracing.span(name) do
      @inner.respond_to?(:instrument) ? @inner.instrument(name, payload, &block) : block&.call
    end
  end

  def capture_context
    [Tracing.current_span, @inner.respond_to?(:capture_context) && @inner.capture_context]
  end

  def with_context((span, inner))
    Tracing.with_span(span) do
      @inner.respond_to?(:with_context) ? @inner.with_context(inner) { yield } : yield
    end
  end
end

RubyLLM.configure do |config|
  config.instrumenter = TracingInstrumenter.new(config.instrumenter)
end
```

Both methods are optional. Without them, events from concurrent tools still arrive, with no parent from your instrumenter.

## Next Steps

* [Instrumentation](../advanced/instrumentation.md): subscribe to these events.
* [OpenTelemetry](../advanced/opentelemetry.md): send them to your tracing backend.
