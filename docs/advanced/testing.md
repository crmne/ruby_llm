# Testing

<p class="fs-6 fw-300">Script what the model replies and what other operations return, so tests run your real code with no provider and no API key.</p>

After reading this guide, you will know:

* How to script a model's replies in a test.
* How to test tools, streaming, cost, and a Stop button.
* How to stub embeddings, images, transcriptions, and other operations.
* How to assert what your code asked for.
* How to keep a test suite from calling real providers.
* What the stub runs for real, and what it replaces.

## Scripting Replies

Require `ruby_llm/test_helper` in your test helper, include `RubyLLM::TestHelper` the way you include `ActiveJob::TestHelper`, and say what the model replies:

```ruby
require "ruby_llm/test_helper"

class SupportAgentTest < ActiveSupport::TestCase
  include RubyLLM::TestHelper

  test "answers" do
    stub_replies "Hello there", cost: 0.01

    reply = SupportAgent.new.ask("Hi")

    assert_equal "Hello there", reply.content
    assert_equal 0.01, reply.cost.total
  end
end
```

In RSpec, add `config.include RubyLLM::TestHelper`. The stub ends with the test.

Replies come in the order you give them, and the last one repeats:

```ruby
stub_replies "First", "Second"
```

## Testing Tools

`tool_call` scripts a reply that calls a tool. Your tool really runs, and the next reply answers it:

```ruby
stub_replies tool_call(:weather, city: "Berlin"), "It is sunny."

reply = chat.with_tools(Weather).ask("Weather in Berlin?")

assert_equal "It is sunny.", reply.content
```

## Testing Failures

An exception makes the request fail, so a test can check what your app does then:

```ruby
stub_replies RubyLLM::ServerError.new("The provider is down")

assert_raises(RubyLLM::ServerError) { chat.ask("Hi") }
```

## Testing Streaming and Stop

A reply streams word by word to any block. `interval:` sets the seconds between words, so a test has time to cancel:

```ruby
stub_replies "A reply long enough to stop halfway through", interval: 0.1

visit chat_path(chat)
click_on "Stop"

assert_no_text "halfway through"
```

The stub works across threads, so a system test's server and its background jobs see it too.

## Stubbing Other Operations

These operations each have a stub named after them, and each works the way `stub_replies` does: results come in order, the last one repeats, and an exception fails the request.

```ruby
stub_embed [0.12, -0.03, 0.88]
stub_paint file_fixture("sunset.png")
stub_animate file_fixture("boat.mp4")
stub_speak file_fixture("welcome.mp3")
stub_transcribe "Let's move the launch to Tuesday."
stub_ocr "# Invoice\n\nTotal: 42 EUR"
stub_moderate "harassment"
stub_rerank [0.1, 0.9, 0.4]
stub_judge urgent: 0.9, department: :billing, frustration: 2
stub_research "Three competitors launched this year."
```

Each operation returns the same object it returns in production: `RubyLLM.embed` an `Embedding`, `RubyLLM.paint` an `Image` you can `save`, `RubyLLM.judge` a `Judgment` with typed answers. Your code can't tell the difference:

```ruby
test "indexes a document" do
  stub_embed [0.12, -0.03, 0.88]

  document = Document.create!(body: "Ruby is a programmer's best friend")

  assert_equal [0.12, -0.03, 0.88], document.embedding
end
```

A vector embeds every text of an array; pass an array of vectors to give each text its own. Files for `stub_paint`, `stub_animate`, and `stub_speak` are paths, `Pathname`s, or IO objects, so Rails' `file_fixture` works. `stub_ocr` takes the Markdown of a page, or an array with one per page. `stub_moderate` takes `false` for a clean input, `true` for a flagged one, or the categories it's flagged for. `stub_rerank` takes one score per document, in the order you pass the documents, and returns them most relevant first. `stub_judge` takes the answers you care about, and fills in the rest with a probability of 0, the first option, or the first level.

`stub_transcribe` streams its text word by word to a block, and `stub_speak` sends its audio as one chunk. `stub_animate` and `stub_research` finish their job at once, so `RubyLLM.animate` and `RubyLLM.research` return without polling.

`RubyLLM.compose`, `RubyLLM.search`, `RubyLLM.fetch`, and `RubyLLM.tokenize` have no stub, and neither do uploads, downloads, batches, cached content, vector stores, or custom voices. Stub the method your code calls with your test framework, or replay a recorded response. [`prevent_stray_requests`](#preventing-real-requests) still fails a test in which one of them would reach a provider.

## Asserting Requests

`assert_llm_requested` checks that your code asked for something, the way `assert_enqueued_with` checks a job:

```ruby
test "searches with a short query embedding" do
  stub_embed [0.12, -0.03, 0.88]

  Document.search("ruby")

  assert_llm_requested :embed, input: "ruby", dimensions: 256
end
```

The first argument is the operation: `:chat`, `:embed`, `:paint`, `:animate`, `:speak`, `:transcribe`, `:ocr`, `:moderate`, `:rerank`, `:judge`, or `:research`. The keywords match the model, the provider, the input, or any option of the same name, with `===`, so a Regexp, a class, or a lambda works too:

```ruby
assert_llm_requested :chat, model: /claude/, temperature: 0.2
assert_llm_requested :paint, input: /sunset/, size: "1024x1024"
```

The model is the ID the provider was asked for, after RubyLLM resolved any alias. A chat's input is its messages, so check what a conversation said in `chat.messages`, and use the assertion for the model and the settings, such as `temperature:` or `thinking:`.

Count requests with `assert_llm_requests` and `assert_no_llm_requests`. With a block, they count the requests the block made. `only:` counts one operation, or an array of them:

```ruby
assert_llm_requests(1, only: :embed) { Document.create!(body: "Ruby") }
assert_no_llm_requests { Document.create!(body: "") }
```

`llm_requests` returns every request the test made through the operations above, stubbed or not, for anything the assertions don't cover. The assertions look at the same requests, so the operations without a stub, such as searches, uploads, and batches, don't appear in them:

```ruby
request = llm_requests.last
request.operation  # => :embed
request.input      # => "ruby"
request.options    # => { dimensions: 256, ... }
```

## Preventing Real Requests

`prevent_stray_requests` fails a test when a request would reach a provider because nothing stubs it. Call it in `setup` so no test calls a real API by accident:

```ruby
class ActiveSupport::TestCase
  include RubyLLM::TestHelper

  setup { prevent_stray_requests }
end
```

An unstubbed request then raises `RubyLLM::TestHelper::StrayRequestError` and names the stub to add. It also covers requests no stub answers, such as music, web searches and fetches, uploads, downloads, batches, vector stores, custom voices, model registry refreshes, and calls to MCP servers over HTTP. A stdio MCP server still starts, and file operations on Bedrock and Vertex AI (uploads, downloads, listing, deletes, and batch inputs) go to S3 and Cloud Storage through Amazon's and Google's own clients, which the guard doesn't see. A delete there removes a real object, so stub those calls or use them only in tests that need them. The error descends from `Exception`, so a `rescue RubyLLM::Error` in your application can't swallow it. Leave the guard out of tests that replay recorded responses, such as VCR cassettes.

## RSpec

Include the helper in your configuration, and the same methods work in examples. The assertions fail like any other expectation:

```ruby
RSpec.configure do |config|
  config.include RubyLLM::TestHelper
  config.before { prevent_stray_requests }
end

it "embeds new documents" do
  stub_embed [0.12, -0.03, 0.88]

  Document.create!(body: "Ruby")

  assert_llm_requested :embed, input: "Ruby"
  expect(llm_requests.size).to eq(1)
end
```

## What the Stub Replaces

The stubs answer in place of the provider, and everything else runs for real: the conversation loop, tools, persistence, cost, cancellation, broadcasting, instrumentation, and, for chats, the usage ledger.

Stubs, the guard, and recorded requests belong to the whole process, which is how a system test's server and jobs see them. Run tests in parallel with processes, as Rails does by default, not with threads. The stubs need no API key, and they don't check what the model would say, so they say nothing about how a real model answers. For that, use [evaluations](evaluations.md).
