# Retrieval-Augmented Generation (RAG)

<p class="fs-6 fw-300">Retrieve relevant context from your own documents, then answer with that context</p>

After reading this guide, you will know:

* How RAG fits as one step in a larger workflow.
* How to store document embeddings with `neighbor` and pgvector.
* How to generate embeddings automatically when a document changes.
* How to expose semantic search to an agent as a retrieval tool.
* How to build an answering agent that cites its sources.

RAG is often just one step in a larger [workflow](agentic-workflows.md): retrieve relevant context, then answer with that context. You embed your documents once, search them by similarity at query time, and feed the closest matches to the model as grounding. For the mechanics of turning text into vectors, see [Embeddings](../getting-started/embeddings.md).

This guide runs retrieval in your own database. To let the provider index and search your documents instead, put them in a [vector store](../tools/vector-stores.md) and enable its `file_search` tool.

## Setup

```ruby
# Gemfile
gem "neighbor"
gem "ruby_llm"
```

```bash
bin/rails generate neighbor:vector
bin/rails db:migrate
```

```ruby
class CreateDocuments < ActiveRecord::Migration[7.1]
  def change
    create_table :documents do |t|
      t.text :content
      t.string :title
      t.vector :embedding, limit: 1536 # OpenAI embedding size
      t.timestamps
    end

    add_index :documents, :embedding, using: :hnsw, opclass: :vector_l2_ops
  end
end
```

## Document Model with Embeddings

```ruby
class Document < ApplicationRecord
  has_neighbors :embedding

  before_save :generate_embedding, if: :content_changed?

  private

  def generate_embedding
    self.embedding = RubyLLM.embed(content).vector
  end
end
```

For a short scanned document, combine the model with OCR:

```ruby
text = RubyLLM.ocr("refund-policy.pdf").markdown
Document.create!(title: "Refund policy", content: text)
```

The callback generates its embedding. Configure the OCR provider as described in [Document OCR](../getting-started/ocr.md). Split long documents into passages before embedding them so each result contains focused context.

## Retrieval Tool

```ruby
class DocumentSearch < RubyLLM::Tool
  description "Searches knowledge base for relevant information"
  parameter :query, description: "Search query"

  def execute(query:)
    embedding = RubyLLM.embed(query).vector

    documents = Document.nearest_neighbors(
      :embedding,
      embedding,
      distance: "euclidean"
    ).limit(3)

    RubyLLM::SearchResults.new(
      *documents.map do |doc|
        { title: doc.title, source_id: doc.to_global_id.to_s, text: doc.content.truncate(500) }
      end
    )
  end
end
```

Return `RubyLLM::SearchResults` rather than a joined string and the model can cite each document it used. See [Citing Tool Results](../core-features/citations.md#citing-tool-results-rag).

## Answering Agent

```ruby
class SupportWithDocsAgent < RubyLLM::Agent
  tools DocumentSearch
  instructions "Search for context before answering. Cite sources."
end

agent = SupportWithDocsAgent.new
agent.ask("What is our refund policy?").content
```

To improve retrieval ordering, fetch a larger candidate set and rerank it before building `SearchResults`. [Reranking](../getting-started/rerank.md#retrieval-end-to-end) shows the complete database-to-results example.

## Next Steps

* [Embeddings](../getting-started/embeddings.md) - Turn text into vectors for similarity search.
* [Vector Stores](../tools/vector-stores.md) - Let the provider index and search your documents.
* [Memory](memory.md) - The same pattern over memories the agent writes itself.
* [Agentic Workflows](agentic-workflows.md) - Compose retrieval into larger orchestrations.
* [Tools](../getting-started/tools.md) - Build the retrieval tool and other capabilities.
* [Agents](../getting-started/agents.md) - Define the answering agent class.
