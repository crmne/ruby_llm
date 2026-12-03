---
layout: default
title: Generators and App Conventions
nav_order: 9
description: Scaffold chats, a chat UI, agents, tools, and schemas with RubyLLM's Rails generators and conventions.
---

# {{ page.title }}

{{ page.description }}
{: .fs-6 .fw-300 }

After reading this guide, you will know:

*   What the `ruby_llm:install` and `ruby_llm:chat_ui` generators create for you.
*   How RubyLLM's conventional app directory structure is organized.
*   How to generate agents, tools, schemas, MCP servers, skills, sandboxes, evaluations, and judges.
*   How to customize the agent behind the generated chat UI.
*   How to customize model names and set up ActiveStorage.

RubyLLM's generators write models, migrations, controllers, jobs, and views into your application. Start with persistence, then add the chat UI or generate individual agents, tools, and schemas as you need them.

## Quick Setup with Generator

Run the install generator:

```bash
bin/rails generate ruby_llm:install
```

The generator:

- Creates application migrations and models for Chat and Message
- Creates one migration for RubyLLM's eight supporting tables: models, tool calls, usages, queued messages, chat files, batches, MCP credentials, and provider files
- Adds the `acts_as_chat` and `acts_as_message` declarations
- Installs Active Storage, which `acts_as_message` uses for attachments
- Creates an initializer for provider configuration and the context budget
- Creates `app/agents/application_agent.rb`, the parent of your agents, pointed at your chat model

Like Rails' own generators, it prints the files it creates and the one command you need next. Run it, set your provider's API key in `config/initializers/ruby_llm.rb`, and load the model registry:

```bash
bin/rails db:migrate
bin/rails ruby_llm:load_models
```

You can now create a persisted chat with `Chat.create!` and send a message with `chat.ask`.

### Install Generator Options

The generator uses Rails-like syntax for custom model names:

```bash
# Default - creates the application Chat and Message models
bin/rails generate ruby_llm:install

bin/rails generate ruby_llm:install chat:Conversation message:ChatMessage
bin/rails generate ruby_llm:install chat:Discussion message:DiscussionMessage
```

The `name:ClassName` syntax follows Rails conventions - specify only what you want to customize.

The generated models are one line each:

```ruby
class Message < ApplicationRecord
  acts_as_message
end
```

`acts_as_message` declares the message's attachments and, when `config.broadcast_messages` is on, broadcasts the chat's messages with Turbo. `ruby_llm:chat_ui` turns that setting on in your RubyLLM initializer. See [Streaming with Hotwire/Turbo]({% link _advanced/rails-streaming.md %}).

## Adding a Chat UI

Run the chat UI generator after `ruby_llm:install`, then migrate:

```bash
bin/rails generate ruby_llm:chat_ui
bin/rails db:migrate
```

The generator creates:

- **Agent**: `ChatAgent`, which the controllers and job create and load chats through
- **Controllers**: Create chats, save messages and enqueue their replies, queue and withdraw messages sent during a reply, and record approval decisions
- **Views**: Render messages, their attachments, queued messages, and approval cards, and update them with Turbo Streams
- **Jobs**: Request AI responses in the background and continue the conversation after a decision or with queued messages
- **Routes**: RESTful routes for chats, messages, queued messages, and approvals

It also adds a `reply_error` column to your chats table, which is why you migrate. The UI runs on Hotwire's `turbo-rails` and `stimulus-rails`, which a plain `rails new` has; [Setting Up JavaScript]({% link _advanced/chat-ui.md %}#setting-up-javascript) covers other setups.

Start your server and visit `http://localhost:3000/chats`.

The UI generator also supports custom model names. The agent follows the chat model's name, here `ConversationAgent`:

```bash
bin/rails generate ruby_llm:chat_ui chat:Conversation message:ChatMessage
```

### Customizing the Agent

The chat UI talks to `ChatAgent` in `app/agents/chat_agent.rb`. The controllers and the job create chats with `ChatAgent.create!` and load them with `ChatAgent.find`, so whatever you add to it reaches the UI. Give it tools, instructions, an MCP server, files, or code execution, one line each, and every question its tools ask gets a card:

```ruby
class ChatAgent < ApplicationAgent
  instructions "You help the finance team with invoices."
  tools SendInvoiceTool
  mcp LinearMcp
  file_store
  code_execution sandbox: ReadOnlySandbox, escalate_to: [WorkspaceSandbox]
end
```

Generate the classes it names first, with `ruby_llm:tool SendInvoice`, `ruby_llm:mcp Linear URL`, and `ruby_llm:sandbox` for each sandbox. `file_store` gives the model tools to read, search, and edit the chat's files; with it, code reads a chat's attachments in `attachments/`, and what the code writes joins the chat's files.

[The Generated Chat UI]({% link _advanced/chat-ui.md %}) explains how the UI sends, streams, stops, and resumes replies, how it shows questions and attachments, and how to change its views.

## Upgrading an Existing Integration

When a release changes the Rails schema, it ships `ruby_llm:upgrade` for applications on the previous release. The generator covers only the changes since that release, so upgrade one release at a time. See [Upgrading]({% link _reference/upgrading.md %}) for the current steps.

An application on RubyLLM 1.16 first installs 2.0 and follows the [2.0 upgrade guide](https://github.com/crmne/ruby_llm/blob/v2.0.0/docs/_reference/upgrading.md).

## Conventional Directory Structure

RubyLLM's Rails generators establish a default app structure:

```text
app/
|-- agents/      agent classes
|-- tools/       tool classes
|-- schemas/     structured output schemas
|-- prompts/     ERB instructions, one folder per agent
|-- skills/      Agent Skills folders, one per skill
|-- sandboxes/   sandbox classes for code execution
|-- mcp/         MCP server classes
|-- evals/       evaluations and their datasets
`-- judges/      judge classes
```

Each generator puts what it creates in its folder, so your application has the folders it uses and no empty ones.

These are conventions, not hard requirements:

- Agents, tools, schemas, sandboxes, MCP servers, and judges can live anywhere in your app autoload paths.
- `with_skills` and the `skills` macro find skills in `app/skills` unless you add other roots.
- Evaluations find their dataset next to the class in `app/evals`.
- Prompt lookup convention: named agents automatically resolve `instructions.txt.erb` from the agent class name when the file exists.

For prompt lookup, RubyLLM uses class name conventions:

- `WorkAssistant` -> `app/prompts/work_assistant/instructions.txt.erb`
- `Admin::SupportAgent` -> `app/prompts/admin/support_agent/instructions.txt.erb`

See the [Agents guide]({% link _getting_started/agents.md %}#keeping-instructions-in-prompt-templates) for how agent instruction rendering works, or [Prompt Rendering]({% link _core_features/prompt-rendering.md %}) for direct `RubyLLM.render_prompt` usage.

## Generators

Alongside `ruby_llm:install` and `ruby_llm:chat_ui`, every building block has a generator that puts it where RubyLLM looks for it:

```bash
bin/rails generate ruby_llm:agent Support
bin/rails generate ruby_llm:tool Weather
bin/rails generate ruby_llm:schema Product
bin/rails generate ruby_llm:mcp Linear https://mcp.linear.app/mcp
bin/rails generate ruby_llm:skill invoices "Bills an order to a customer as a PDF."
bin/rails generate ruby_llm:sandbox Workspace
bin/rails generate ruby_llm:evaluation Support
bin/rails generate ruby_llm:judge Urgency
```

What each generator creates:

- `ruby_llm:agent`: `app/agents/support_agent.rb`, a subclass of `ApplicationAgent`, and `app/prompts/support_agent/instructions.txt.erb`. In an app without `ApplicationAgent`, the agent inherits from `RubyLLM::Agent` and names its chat model itself.
- `ruby_llm:tool`: `app/tools/weather_tool.rb` plus tool-specific chat UI partials under `app/views/messages/tool_calls` and `app/views/messages/tool_results`, described in [Tool Call and Tool Result Partials]({% link _advanced/chat-ui.md %}#tool-call-and-tool-result-partials). Offer it with `tools WeatherTool` in an agent or `with_tools(WeatherTool)` on a chat.
- `ruby_llm:schema`: `app/schemas/product_schema.rb`
- `ruby_llm:mcp`: `app/mcp/linear_mcp.rb`, a `LinearMcp` server connecting to the URL you give, or `LinearMCP` when your inflections make MCP an acronym. For a server that runs on your machine, pass `--command` instead: `bin/rails generate ruby_llm:mcp Files --command "npx -y @modelcontextprotocol/server-filesystem ."`. Connect it with `mcp LinearMcp` in an agent or `with_mcp(LinearMcp)` on a chat.
- `ruby_llm:skill`: `app/skills/invoices/SKILL.md` with the name and description. Names use lowercase letters, digits, and hyphens, as the Agent Skills format requires.
- `ruby_llm:sandbox`: `app/sandboxes/workspace_sandbox.rb`, an `MXC::Sandbox` with a two-minute timeout, `gem "mxc", ">= 0.4.1"` in your Gemfile when it is missing, so run `bundle install` after it, and `config.sandbox` in your initializer when you have no default sandbox yet. Turn code execution on with `code_execution` in an agent or `with_code_execution` on a chat.
- `ruby_llm:evaluation`: `app/evals/support_evaluation.rb` and its dataset, `support_evaluation.yml`, with one case to fill in. It runs `SupportAgent` when you have one.
- `ruby_llm:judge`: `app/judges/urgency_judge.rb`

`ruby_llm:chat_ui` and `ruby_llm:tool` accept `--ui scaffold` or `--ui tailwind`. The default, `--ui auto`, picks Tailwind when your app has it. An existing app follows [Upgrading]({% link _reference/upgrading.md %}) instead of running `ruby_llm:install`.

If your chat UI uses a custom message model, pass the same mapping you gave `ruby_llm:chat_ui` so the partials land where the UI looks for them:

```bash
bin/rails generate ruby_llm:tool Weather message:ChatMessage
```

## Setting Up Active Storage

`acts_as_message` stores attachments with Active Storage, and the install generator installs it. Without it, the message model boots without attachments and RubyLLM logs how to add them. An application that does not have it yet runs:

```bash
bin/rails active_storage:install
bin/rails db:migrate
```

The ActiveStorage attachments you pass to `with:` from your own models can use any name.

## Next Steps

*   [Persistence with acts_as]({% link _advanced/rails-persistence.md %}) - what the generated models do once they `acts_as_chat`.
*   [The Generated Chat UI]({% link _advanced/chat-ui.md %}) - how the generated chat UI works and how to change it.
*   [Streaming with Hotwire/Turbo]({% link _advanced/rails-streaming.md %}) - the streaming flow behind the generated chat UI.
*   [Agents]({% link _getting_started/agents.md %}) - build on the generated agent and prompt conventions.
*   [Advanced Rails Configuration]({% link _advanced/rails-advanced-config.md %}) - provider overrides and custom contexts for the generated app.
