# Files

<p class="fs-6 fw-300">Upload files once, reuse them in chats and batches, and download provider results.</p>

After reading this guide, you will know:

* How to upload a file and reuse it in a chat or batch.
* When RubyLLM uploads large chat attachments automatically.
* How to set expiration and download provider results.
* How to list and delete the files a provider stores.
* Which retention and download restrictions affect stored files.

Use `with:` to send a file with a question. Use `RubyLLM.upload` when you want to upload once and reuse the provider's file ID or URI across requests.

```ruby
file = RubyLLM.upload("report.pdf", provider: :anthropic)
chat = RubyLLM.chat(model: "<%= site.models.anthropic_current %>")
chat.ask "Summarize the financial risks.", with: file
```

RubyLLM can also upload large local attachments automatically when the provider supports stored file references in chat. See [Attachments](attachments.md) for sending files directly.

## Uploading

```ruby
file = RubyLLM.upload("batch.jsonl", purpose: "batch")

file.id         # => "file_..."
file.filename   # => "batch.jsonl"
file.byte_size  # => 1234
file.mime_type  # => "application/jsonl"
```

OpenAI, Azure, DeepSeek, Meta, and xAI do not report a MIME type for stored files. After an upload, `mime_type` is the content type RubyLLM sent. When you [find the file later](#finding-and-downloading), it is `nil`.

When `provider:` is omitted, RubyLLM uses the provider of `config.default_model`. Select another provider explicitly:

```ruby
file = RubyLLM.upload("document.pdf", provider: :anthropic)
```

You can pass a path, an IO object, or a `RubyLLM::Attachment`. For IO objects, pass `filename:` so the provider receives a useful name:

```ruby
io = StringIO.new(jsonl)
file = RubyLLM.upload(io, provider: :openai, purpose: "batch", filename: "batch.jsonl")
```

OpenAI, Meta, and Azure require `purpose:`. Use `"batch"` for batch inputs, `"user_data"` for OpenAI and Meta documents, and `"assistants"` for Azure documents. Providers with no such field, including Anthropic, Gemini, OpenRouter, Vertex AI, and Bedrock, raise `ArgumentError`.

Pass `content_type:` when the MIME type RubyLLM detects is not the one you want. Vertex AI and Bedrock store files in a bucket rather than behind a file id, so pass `uri:` to choose the object. Other providers pick their own storage and raise `ArgumentError` for `uri:`:

```ruby
RubyLLM.upload("batch.jsonl", provider: :vertexai, uri: "gs://my-bucket/in/batch.jsonl")
```

Provider-specific options go through `provider_options:` in the provider's own vocabulary: `visibility:` on Mistral, `display_name:` on Gemini, `storage_class:` on Bedrock, `cache_control:` on Vertex AI. RubyLLM sends them as given, so a key the provider does not recognize gets the provider's own error. They cannot replace the file itself.

## Expiration

Pass `expires_in:` with a number of seconds to have the provider delete the file automatically:

```ruby
file = RubyLLM.upload("batch.jsonl", purpose: "batch", expires_in: 24 * 60 * 60)

file.expires_at # => 2026-07-05 12:00:00 +0000
file.expired?   # => true from a minute before expires_at
```

OpenAI, Meta, and xAI accept 1 hour to 30 days, and Anthropic 1 hour to 90 days. Mistral rounds up to whole hours. Providers without a retention setting raise `ArgumentError`. Gemini files always expire after 48 hours.

## Using Files in Chat

Pass an uploaded file through `with:` to reuse it by provider-managed ID or URI:

```ruby
file = RubyLLM.upload("large-report.pdf", provider: :openai, purpose: "user_data")

chat = RubyLLM.chat(model: "<%= site.models.openai_current %>", provider: :openai)
chat.ask "Summarize the financial risks.", with: file
```

To let the model search many documents instead of reading one, add them to a [vector store](../tools/vector-stores.md).

## Large Chat Attachments

Automatic uploads are on by default. Set `config.auto_upload_large_files` to `false` to keep attachments inline:

```ruby
RubyLLM.configure do |config|
  config.auto_upload_large_files = false
end
```

Automatic uploads require a provider that supports stored attachments. Vertex AI and Bedrock also need a [configured storage bucket](../reference/configuration-providers.md#batch-processing). On Bedrock, only Amazon Nova models read attachments from S3, so other models receive them inline, where Bedrock applies the model's own limits. Uploading separately does not remove the model's input or context limits.

A chat uploads each file once and reuses the upload for later requests. In Rails, [persisted chats](../advanced/rails-persistence.md#attachments-and-structured-output) also reuse it after they are loaded again, in any process. If the provider deletes an upload, the request that fails over it uploads the file again and runs once more, unless part of the reply already streamed.

## Finding and Downloading

```ruby
file = RubyLLM::UploadedFile.find("file_123", provider: :openai)
RubyLLM.download(file.id, provider: :openai).save("report.pdf")
```

`download` returns a `RubyLLM::DownloadedFile`. Use `save` to write it to disk or `to_blob` to read its bytes. It is also a Ruby String, so you can pass it directly to a parser or process it with `each_line`.

File IDs are provider-owned, so persist the provider alongside any file id you store and pass it back explicitly when reading later.

## Listing and Deleting

Providers keep uploaded files until they expire or you delete them, and many count them against a storage quota. List what a provider stores with `RubyLLM::UploadedFile.all`:

```ruby
RubyLLM::UploadedFile.all(provider: :openai).each do |file|
  puts "#{file.id} #{file.filename} #{file.byte_size}"
end
```

`all` returns an Enumerator. RubyLLM fetches each page of results as you iterate, so `first(10)` makes only the requests those ten files need.

Delete a file by id, or call `delete` on the file itself:

```ruby
RubyLLM::UploadedFile.delete("file_123", provider: :openai)

file = RubyLLM.upload("notes.pdf", provider: :anthropic)
file.delete
```

Both raise the provider's error when the delete fails. To clean up, select the files first and delete them afterwards, since deleting while you iterate can shift the pages still to come:

```ruby
cutoff = Time.now - (7 * 24 * 60 * 60)
stale = RubyLLM::UploadedFile.all(provider: :anthropic).select { |file| file.created_at < cutoff }
stale.each(&:delete)
```

Vertex AI and Bedrock list the objects under a bucket prefix. Pass it as `uri:`, or leave it out to list the configured batch bucket:

```ruby
RubyLLM::UploadedFile.all(provider: :vertexai, uri: "gs://my-bucket/in/")
RubyLLM::UploadedFile.delete("gs://my-bucket/in/batch.jsonl", provider: :vertexai)
```

The batch bucket also holds the inputs and results of [batches](../advanced/batches.md), so collect a batch's results before you delete its files.

Cohere lists and deletes datasets, and ElevenLabs its media assets. Perplexity lists and deletes batch files, but not files an Agent run generated. Z.ai can only upload, so listing and deleting raise `RubyLLM::Error`.

In Rails, deleting a file also removes the [record of its upload](../advanced/rails-persistence.md#attachments-and-structured-output), so chats that attached it upload the file again the next time they need it.

## ElevenLabs Media Assets

Upload an image once and reuse it in image or video generation:

```ruby
logo = RubyLLM.upload "logo.png", provider: :elevenlabs

image = RubyLLM.paint(
  "Place this logo on a white coffee mug",
  with: logo,
  model: "<%= site.models.image_elevenlabs %>",
  provider: :elevenlabs,
  assume_model_exists: true
)

image.save "mug.png"
```

ElevenLabs media assets require the [Image & Video plan and permissions](../reference/configuration-providers.md#media-generation). They are separate from voice-agent knowledge base documents.

## Cohere Datasets

Upload CSV or JSONL data with a dataset type as its purpose:

```ruby
dataset = RubyLLM.upload(
  "documents.jsonl",
  provider: :cohere,
  purpose: "embed-input",
  provider_options: { name: "documents", keep_fields: ["document_id"] }
)

content = RubyLLM.download(dataset.id, provider: :cohere)
```

Cohere validates datasets asynchronously; downloading waits for validation. Uploaded datasets download as the original file by default. Generated datasets and uploads made with `keep_original_file: false` download as JSONL and require `gem "avro"`.

Datasets are separate from chat attachments and expire after 30 days. For [chat and embedding batches](../advanced/batches.md#batching-embeddings), `RubyLLM.batch` prepares the datasets for you.

## Downloading Generated Files

A conversation can return generated files as attachments:

```ruby
response = RubyLLM.chat(model: "<%= site.models.mistral_provider_tools %>",
                        provider: :mistral, protocol: :conversations)
                 .with_provider_tools(:code_execution)
                 .ask "Create a CSV of the first ten squares as a downloadable file."

file = response.attachments.first.source
RubyLLM.download(file.id, provider: file.provider).save(file.filename)
```

Keep the complete file ID and its provider when storing the reference. For generated images, [use `paint`](../getting-started/image-generation.md) to save the result directly.

## Download Restrictions

DeepSeek does not allow downloading uploaded images. Perplexity stores JSONL batch input with `purpose: "batch"` and accepts no other uploads. Its downloads cover batch files and files an Agent run generated, which use the ID `response_id/files/file_id`.

Downloads depend on the provider. Anthropic and OpenRouter only allow downloading files created server-side; uploaded files are not downloadable through their Files APIs.

## Next Steps

* [Attachments](attachments.md): send files with a message.
* [File Stores](file-stores.md): give a chat its own files.
* [Vector Stores](../tools/vector-stores.md): let the provider index and search your documents.
* [Batches](../advanced/batches.md): process many requests at a lower price.
