---
layout: default
title: Memory
seo:
  title: Agent Memory in Ruby
nav_order: 2
description: Give agents short-term memory through the transcript and long-term memory your app owns, recalled by meaning.
---

# {{ page.title }}

{{ page.description }}
{: .fs-6 .fw-300 }

After reading this guide, you will know:

* Why the transcript already is your agent's short-term memory.
* How to compact long conversations without losing what the user sees.
* How to store long-term memories as rows with embeddings.
* How to let the agent save its own memories with a tool.
* How to recall memories by meaning, as a tool or as instructions.

## Short-Term Memory Is the Transcript

A chat includes its message history in each request. With [`acts_as_chat`]({% link _advanced/rails-persistence.md %}), that history is stored in your database and available when the agent is loaded again.

When the transcript grows past what you want to send, turn on [compaction]({% link _core_features/chat-request-control.md %}#compacting-long-conversations): `with_compaction` summarizes the old turns, keeps the recent ones verbatim, and sends the model the summary in their place, while `chat.messages` keeps the full history. A persisted chat stores the summary as a message, so it is written once and every later request, in any process, reuses it. For your own rules, such as a summary kept in a column of its own, replace the transcript the model sees with [transcript replacement]({% link _getting_started/chat.md %}#replacing-the-models-transcript).

## A Memories Table

Long-term memory, the kind that survives across conversations, is your application's data: rows with embeddings, exactly like [RAG]({% link _advanced/rag.md %}) but written by the agent instead of imported from documents.

```ruby
# Gemfile
gem "neighbor"

class CreateMemories < ActiveRecord::Migration[7.1]
  def change
    create_table :memories do |t|
      t.references :user, null: false
      t.text :content, null: false
      t.vector :embedding, limit: 1536 # OpenAI embedding size
      t.timestamps
    end

    add_index :memories, :embedding, using: :hnsw, opclass: :vector_l2_ops
  end
end

class Memory < ApplicationRecord
  belongs_to :user
  has_neighbors :embedding

  before_save :generate_embedding, if: :content_changed?

  private

  def generate_embedding
    self.embedding = RubyLLM.embed(content).vector
  end
end
```

## Remembering

Give the agent a tool and let it decide what is worth keeping. The instructions carry the policy; the tool carries the mechanism:

```ruby
class Remember < RubyLLM::Tool
  description "Saves a lasting fact about the user for future conversations"
  parameter :fact, description: "One self-contained sentence worth remembering"

  def initialize(user)
    @user = user
  end

  def execute(fact:)
    @user.memories.find_or_create_by!(content: fact)
    "Remembered."
  end
end
```

`find_or_create_by!` reuses an existing memory when a [resumed job]({% link _advanced/durable-agents.md %}) runs again. If several jobs can write the same memory concurrently, enforce uniqueness in the database too.

## Recalling

Recall works two ways, and they compose. As a tool, the agent searches its memories when it decides it needs them:

```ruby
class Recall < RubyLLM::Tool
  description "Searches lasting memories about the user"
  parameter :query, description: "What to look for"

  def initialize(user)
    @user = user
  end

  def execute(query:)
    embedding = RubyLLM.embed(query).vector
    memories = @user.memories.nearest_neighbors(:embedding, embedding, distance: "euclidean").limit(5)
    memories.map(&:content).join("\n")
  end
end
```

As instructions, the freshest memories ride along on every request, no tool round-trip needed:

```ruby
class Assistant < RubyLLM::Agent
  inputs :user

  tools { [Remember.new(user), Recall.new(user)] }

  instructions do
    memories = user.memories.order(updated_at: :desc).limit(10).pluck(:content)
    "You are #{user.name}'s assistant.\n\nWhat you remember:\n#{memories.join("\n")}"
  end
end
```

A few recent memories in the instructions cover the common case cheaply; the `Recall` tool covers the long tail by meaning. Forgetting is `memory.destroy`.

## Managing Memories

Memories are your application records. Scope access through `user.memories`, let users review or delete them through ordinary Rails actions, and apply your retention policy in the database.

## Next Steps

* [Retrieval-Augmented Generation (RAG)]({% link _advanced/rag.md %}) - The same embeddings pattern over imported documents.
* [Agents]({% link _getting_started/agents.md %}) - The runtime inputs and instructions used above.
* [Chat]({% link _getting_started/chat.md %}) - Transcript replacement for compaction.
* [Embeddings]({% link _getting_started/embeddings.md %}) - Turning text into vectors.
