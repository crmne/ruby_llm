# Vector Stores

<p class="fs-6 fw-300">Create a document index on the provider, fill it with your files, and let the model search it with file search</p>

After reading this guide, you will know:

* How to create a vector store and add documents to it.
* How to wait for the provider to index them.
* How to search a store from a chat with the `file_search` tool.
* How to find, list, and delete stores later.
* What providers bill for stored and searched documents.

## Search Your Own Documents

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

Pass the store itself to `file_search:`. RubyLLM keeps only its ID in the chat's tool options. Several stores search together:

```ruby
chat.with_provider_tools(file_search: [handbook, policies])
```

Add the provider's own search settings with `stores:`:

```ruby
chat.with_provider_tools(file_search: { stores: [store], max_num_results: 5 })
```

Each service has its own name for the same thing:

| Provider | Calls it | Searched by |
| --- | --- | --- |
| OpenAI and Azure | Vector store | Responses API `file_search` |
| Gemini | File search store | `file_search` |
| xAI | Collection | Responses API `file_search` |
| Mistral | Library | Conversations API `document_library` |

A Mistral chat searches its libraries through the Conversations API, so create it with `protocol: :conversations`. See [Provider Tools](provider-tools.md) for the protocols each provider uses.

A vector store is not a [file store](../core-features/file-stores.md). A file store is a set of files your agent lists, reads, and edits through RubyLLM's own tools, stored in memory, a folder, or Active Storage. A vector store lives on the provider, and only the provider's search tool reads it.

## Adding Documents

`add` takes what [`RubyLLM.upload`](../core-features/files.md) takes: a path, an IO object, or an attachment. It uploads the file, adds it to the store, and returns a `RubyLLM::VectorStore::Document`:

```ruby
document = store.add("refunds.md", attributes: { team: "billing", year: 2026 })

document.id        # => "file-..."
document.filename  # => "refunds.md"
document.status    # => :processing
```

`attributes:` stores key-value pairs with the document, which the provider's search can filter on. Pass the filter in the provider's own syntax with the tool options. Gemini accepts strings, numbers, and lists of strings. xAI accepts only fields the collection declares when it is created. Azure does not keep attributes.

A Rails app adds an Active Storage attachment the same way:

```ruby
store.add(document.file)
```

## Waiting for Indexing

Providers index documents after they are added, so a document searches only once its `status` is `:ready`. `wait` blocks until every document in the store is indexed:

```ruby
store.wait                  # polls every 2 seconds for up to 10 minutes
store.wait(timeout: 120)
```

`wait` raises `RubyLLM::Error` when a document fails to index, naming it and the provider's reason when the provider gives one. `wait` checks the store as it finds it, so finish adding documents before you wait. Check documents yourself with `documents`:

```ruby
store.documents.select(&:failed?).map(&:error)
```

Gemini indexes during `add`, which returns once the document is ready.

## Keeping a Store

Stores outlive the process that created them. Save the ID and the provider, and find the store again later:

```ruby
knowledge_base.update!(store_id: store.id, store_provider: store.provider)

store = RubyLLM::VectorStore.find(knowledge_base.store_id, provider: knowledge_base.store_provider)
```

A Rails app needs no other table: the store keeps its own documents, and `documents` lists them. List every store on an account with `all`:

```ruby
RubyLLM::VectorStore.all(provider: :gemini).map(&:name)
```

Remove one document, or delete the store:

```ruby
store.remove(document)
store.delete
```

The store owns its documents. On OpenAI, Azure, and xAI, `remove` deletes the document's file from the provider too, and `delete` deletes the store and then every file it listed, including files added to it outside RubyLLM. Gemini and Mistral keep their own copy of each document, and RubyLLM deletes the upload it staged once Gemini has imported it. If a file cannot be deleted after its store is gone, `delete` still tries the others and raises an error naming the files left, so you can delete them yourself. Only use `remove` and `delete` on stores whose files you want gone.

Settings only one provider has go in `provider_options:`, such as an expiry on OpenAI or the declared fields of an xAI collection:

```ruby
RubyLLM::VectorStore.create("Scratch", provider: :openai,
                            provider_options: { expires_after: { anchor: "last_active_at", days: 7 } })
```

## Provider Setup

OpenAI, Azure, Gemini, and Mistral use the API key you already configured. xAI manages collections through its Management API, which needs a management key:

```ruby
RubyLLM.configure do |config|
  config.xai_api_key = ENV["XAI_API_KEY"]
  config.xai_management_api_key = ENV["XAI_MANAGEMENT_API_KEY"]
end
```

Vertex AI Search data stores sync from your own cloud storage and are set up in the Google Cloud console. Pass their IDs to `file_search` as described in [Provider Tools](provider-tools.md#search-your-documents). Bedrock knowledge bases are out of scope: RubyLLM neither manages nor searches them.

## Cost

Providers bill stores differently from model calls, and RubyLLM does not record these charges in the usage ledger:

* **OpenAI** bills storage per gigabyte per day after a free first gigabyte, and each `file_search` call. See [OpenAI pricing](https://developers.openai.com/api/docs/pricing).
* **Azure** bills through your Azure subscription.
* **Gemini** bills indexing as embedding tokens and stores for free. Retrieved passages count as input tokens of the chat. See [Gemini file search](https://ai.google.dev/gemini-api/docs/file-search).
* **xAI** bills collection storage per gigabyte per day and each search call. See [xAI pricing](https://docs.x.ai/developers/pricing).
* **Mistral** bills indexing per token and each library search. See [Mistral pricing](https://mistral.ai/pricing).

The chat that searches a store records its tokens, and the search calls the provider reports in `message.tokens.server_tool_use`, as [Cost and Usage Tracking](../core-features/cost-and-usage-tracking.md) describes.

## Next Steps

* [Provider Tools](provider-tools.md): enable the other tools the provider runs.
* [RAG](../advanced/rag.md): run retrieval yourself with embeddings and pgvector.
* [Files](../core-features/files.md): upload files to reuse them in chats and batches.
* [Citations](../core-features/citations.md): read the sources behind an answer.
