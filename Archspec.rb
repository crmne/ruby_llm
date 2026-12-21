# frozen_string_literal: true

source 'lib/**/*.rb'
ignore 'lib/generators/ruby_llm/templates/**/*'

# Public entrypoint. This is the only place that should wire concrete providers
# into the top-level RubyLLM module.
component :entrypoint, in: 'lib/ruby_llm.rb'
component :runtime, in: %w[lib/ruby_llm.rb lib/ruby_llm/**/*.rb]

component(:runtime_tooling,
          in: %w[lib/ruby_llm/active_record/upgrade.rb lib/ruby_llm/provider_generator/**/*.rb],
          constants: %w[RubyLLM::ActiveRecord::Upgrade RubyLLM::ProviderGenerator])
  .must_be_empty(because: 'migration helpers and scaffolding belong under lib/generators')

runtime.cannot_reference_constants 'RubyLLM::Generators', 'Rails::Generators'

# User-facing objects and orchestration. These are nouns like Chat, Batch,
# UploadedFile, Embedding, Image, Message, Tool, and Content.
component :domain, in: %w[
  lib/ruby_llm/evaluation.rb
  lib/ruby_llm/evaluation/**/*.rb
  lib/ruby_llm/agent.rb
  lib/ruby_llm/attachment.rb
  lib/ruby_llm/batch.rb
  lib/ruby_llm/cached_content.rb
  lib/ruby_llm/chat.rb
  lib/ruby_llm/chat/**/*.rb
  lib/ruby_llm/chunk.rb
  lib/ruby_llm/citation.rb
  lib/ruby_llm/code_execution.rb
  lib/ruby_llm/code_execution/**/*.rb
  lib/ruby_llm/context.rb
  lib/ruby_llm/cost.rb
  lib/ruby_llm/embedding.rb
  lib/ruby_llm/embedding_request.rb
  lib/ruby_llm/image.rb
  lib/ruby_llm/judge.rb
  lib/ruby_llm/judge/**/*.rb
  lib/ruby_llm/judgment.rb
  lib/ruby_llm/mcp.rb
  lib/ruby_llm/mcp/**/*.rb
  lib/ruby_llm/probability.rb
  lib/ruby_llm/progress.rb
  lib/ruby_llm/queued_message.rb
  lib/ruby_llm/choice.rb
  lib/ruby_llm/score.rb
  lib/ruby_llm/fallback.rb
  lib/ruby_llm/downloaded_file.rb
  lib/ruby_llm/file_store.rb
  lib/ruby_llm/file_store/**/*.rb
  lib/ruby_llm/message.rb
  lib/ruby_llm/moderation.rb
  lib/ruby_llm/ocr.rb
  lib/ruby_llm/rerank.rb
  lib/ruby_llm/research_job.rb
  lib/ruby_llm/sandbox.rb
  lib/ruby_llm/sandbox/**/*.rb
  lib/ruby_llm/search_results.rb
  lib/ruby_llm/server_tool_call.rb
  lib/ruby_llm/skill.rb
  lib/ruby_llm/skill/**/*.rb
  lib/ruby_llm/speech.rb
  lib/ruby_llm/speech_chunk.rb
  lib/ruby_llm/stored_file.rb
  lib/ruby_llm/task.rb
  lib/ruby_llm/protocol/**/*.rb
  lib/ruby_llm/request_shape.rb
  lib/ruby_llm/request_shape/**/*.rb
  lib/ruby_llm/thinking.rb
  lib/ruby_llm/tokens.rb
  lib/ruby_llm/tokenization.rb
  lib/ruby_llm/tool.rb
  lib/ruby_llm/tool_call.rb
  lib/ruby_llm/tools/**/*.rb
  lib/ruby_llm/transcription.rb
  lib/ruby_llm/transcription_chunk.rb
  lib/ruby_llm/accounting/**/*.rb
  lib/ruby_llm/ui_stream.rb
  lib/ruby_llm/ui_stream/**/*.rb
  lib/ruby_llm/uploaded_file.rb
  lib/ruby_llm/vector_store.rb
  lib/ruby_llm/vector_store/**/*.rb
  lib/ruby_llm/video.rb
  lib/ruby_llm/video_job.rb
  lib/ruby_llm/web_source.rb
  lib/ruby_llm/workflow.rb
]

# Narrow views of two domain objects, so their surfaces can be related: the
# Agent is a declarative wrapper over Chat.
component :chat, constants: 'RubyLLM::Chat'
component :agent, constants: 'RubyLLM::Agent'
component :context, constants: 'RubyLLM::Context'

component(:unowned_runtime_helpers,
          in: %w[
            lib/ruby_llm/binary_streaming.rb
            lib/ruby_llm/tool_concurrency.rb
            lib/ruby_llm/wav_audio.rb
            lib/ruby_llm/aliases.rb
            lib/ruby_llm/connection.rb
            lib/ruby_llm/deprecator.rb
            lib/ruby_llm/error_middleware.rb
            lib/ruby_llm/inspectable.rb
            lib/ruby_llm/instrumentation.rb
            lib/ruby_llm/mime_type.rb
            lib/ruby_llm/model_registry.rb
            lib/ruby_llm/model_schema.rb
            lib/ruby_llm/provider_generator_cli.rb
            lib/ruby_llm/provider_scaffold.rb
            lib/ruby_llm/provider_tools.rb
            lib/ruby_llm/server_tools.rb
            lib/ruby_llm/stream_accumulator.rb
            lib/ruby_llm/streaming.rb
            lib/ruby_llm/usage.rb
            lib/ruby_llm/usage_middleware.rb
            lib/ruby_llm/utils.rb
            lib/ruby_llm/websocket_connection.rb
          ],
          constants: %w[
            RubyLLM::BinaryStreaming RubyLLM::ToolConcurrency RubyLLM::WavAudio
            RubyLLM::Streaming RubyLLM::StreamAccumulator
            RubyLLM::Aliases RubyLLM::ModelRegistry RubyLLM::ModelSchema
            RubyLLM::Connection RubyLLM::WebsocketConnection
            RubyLLM::ErrorMiddleware RubyLLM::UsageMiddleware
            RubyLLM::Deprecator RubyLLM::Inspectable RubyLLM::Instrumentation RubyLLM::Utils
            RubyLLM::MimeType RubyLLM::ProviderTools RubyLLM::Usage
            RubyLLM::ProviderGeneratorCLI RubyLLM::ProviderScaffold
          ])
  .must_be_empty(because: 'implementation helpers and subordinate results belong in focused directories')

# Shared implementation support. This layer may support model lookup, transport,
# errors, configuration, and instrumentation, but it should not grow product
# concepts that belong in the domain layer.
component :support, in: %w[
  lib/ruby_llm/configuration.rb
  lib/ruby_llm/transport/**/*.rb
  lib/ruby_llm/transcription/wav_audio.rb
  lib/ruby_llm/error.rb
  lib/ruby_llm/files/mime_type.rb
  lib/ruby_llm/model.rb
  lib/ruby_llm/model/**/*.rb
  lib/ruby_llm/models/**/*.rb
  lib/ruby_llm/models.rb
  lib/ruby_llm/support/**/*.rb
  lib/ruby_llm/version.rb
]

component :provider_contract,
          in: 'lib/ruby_llm/provider.rb',
          constants: 'RubyLLM::Provider'

component :protocol_contract,
          in: 'lib/ruby_llm/protocol.rb',
          constants: 'RubyLLM::Protocol'

# Protocols are wire-family implementations: Chat Completions, Responses,
# Anthropic, Gemini, Converse, and shared OpenAI wire mechanics.
component :protocols,
          in: 'lib/ruby_llm/protocols/**/*.rb',
          namespace: 'RubyLLM::Protocols'

component :file_protocols, in: %w[
  lib/ruby_llm/protocols/files.rb
  lib/ruby_llm/protocols/*/files.rb
]

# The wire-protocol family classes that speak chat (not their helper modules),
# so the shared chat contract can be enforced on them alone. Families that
# serve other operations, such as ElevenLabs audio and AWS InvokeModel
# embeddings, implement their own seams and are listed out. Add a new chat
# family here so the build holds it to the contract.
component :chat_protocol_families, in: %w[
  lib/ruby_llm/protocols/mistral/conversations.rb
  lib/ruby_llm/protocols/perplexity/router.rb
  lib/ruby_llm/protocols/anthropic.rb
  lib/ruby_llm/protocols/chat_completions.rb
  lib/ruby_llm/protocols/cohere.rb
  lib/ruby_llm/protocols/converse.rb
  lib/ruby_llm/protocols/gemini.rb
  lib/ruby_llm/protocols/interactions.rb
  lib/ruby_llm/protocols/responses.rb
]

# Concrete provider adapters: auth, API bases, provider-specific dialect modules,
# model catalogs, and provider-owned cloud plumbing.
component :providers,
          in: 'lib/ruby_llm/providers/**/*.rb',
          namespace: 'RubyLLM::Providers'

# Provider gem model catalogs are explicitly registered package data. They are
# read-only runtime fallbacks; the main registry owns refresh and wins conflicts.

component(:provider_file_protocols, in: 'lib/ruby_llm/providers/*/files.rb')
  .must_be_empty(because: 'file wire formats belong under RubyLLM::Protocols')
component(:provider_batch_prediction, in: 'lib/ruby_llm/providers/*/batch_prediction.rb')
  .must_be_empty(because: 'batch prediction wire formats belong under RubyLLM::Protocols')
component(:domain_file_protocol, constants: 'RubyLLM::UploadedFile::Protocol')
  .must_be_empty(because: 'protocol implementations do not belong inside domain objects')

# Capability overrides fill narrow feature gaps in upstream catalogs. Model
# metadata such as limits and pricing belongs to models.dev or provider model
# listings, never a parallel hand-maintained table.
component :provider_capabilities, in: 'lib/ruby_llm/providers/*/capabilities.rb'

component :rails_integration,
          in: %w[
            lib/ruby_llm/active_record/**/*.rb
            lib/ruby_llm/railtie.rb
          ],
          namespace: 'RubyLLM::ActiveRecord'

component :generators, in: 'lib/generators/**/*.rb'
component :tasks, in: 'lib/tasks/**/*.rake'

# OpenAI-specific shared wire mechanics, like the file-backed Batch API and the
# OpenAI Files API. Chat Completions and Responses can include this, but the
# shared transport should not pretend to be a generic RubyLLM protocol.
component :openai_protocol_plumbing,
          in: 'lib/ruby_llm/protocols/openai/**/*.rb',
          namespace: 'RubyLLM::Protocols::OpenAI'

# Most files reopen `module RubyLLM`, so component dependency rules are noisy.
# Public domain objects delegate through Provider. They should not know protocol
# families or concrete provider adapters directly.
domain.cannot_reference_constants 'RubyLLM::Protocols', 'RubyLLM::Providers'

# Base contracts must stay generic. Concrete providers are registered by the
# entrypoint, not referenced from the base classes.
provider_contract.cannot_reference_constants 'RubyLLM::Providers'
protocol_contract.cannot_reference_constants 'RubyLLM::Providers'

# The chat wire contract every protocol family implements. The Protocol base
# declares these abstract with define_method, invisible to static analysis, so
# must_implement is real here: a family that forgets a seam fails the build.
chat_protocol_families.must_implement :render_payload, :completion_url, :parse_completion_body, :finish_reasons

# Wire serialization is render_*, deserialization is parse_*. The non-idiomatic
# serialize_/to_wire_ forms have no place in a protocol.
protocols.method_names.matching(/\A(serialize|deserialize|to_wire|from_wire)_/)
         .forbidden(because: 'serialize with render_*, deserialize with parse_*')

# format_* and extract_* are the same two jobs under older names, in protocols
# and in the provider dialects that override them. The exceptions do neither
# job (they word an option list, resolve a speech format, or guess from a
# model id) or would collide with a parse_* of another meaning in the same
# class.
protocols.method_names.matching(/\A(format|extract)_/)
         .forbidden(except: %i[format_cache_option_keys format_for extract_tool_calls extract_citations],
                    because: 'serialize with render_*, deserialize with parse_*')
providers.method_names.matching(/\A(format|extract)_/)
         .forbidden(except: %i[format_cache_option_keys extract_capabilities],
                    because: 'serialize with render_*, deserialize with parse_*')

# Protocols render and parse provider wire formats. They may create domain
# objects, but should not reach into concrete provider adapters. A protocol
# that needs something only the provider knows, such as a signed request or
# an API base, asks its @provider for it rather than naming the class.
protocols.cannot_reference_constants 'RubyLLM::Providers'

# A wire format is a protocol, wherever it is spoken. Providers may subclass a
# protocol family to adjust endpoints or quirks, but subclassing the bare
# Protocol means defining a new wire format inside an adapter, which belongs
# under RubyLLM::Protocols instead.
providers.cannot_reference_constants 'RubyLLM::Protocol'
providers.cannot_call :batch_protocol, :files, receiver: :none,
                                               because: 'register every wire operation with protocol'

provider_contract.method_names(scope: :class)
                 .matching(/\A(?:batch|file)_protocols?\z/)
                 .forbidden(because: 'keep one protocol macro and one protocol registry')

file_protocols.must_implement :upload, :find, :download

# The plain-Ruby library must never reach into the Rails integration; this is
# what keeps `require "ruby_llm"` free of ActiveRecord. Support is a leaf layer
# that also must not know protocols or concrete providers.
domain.cannot_reference_constants 'RubyLLM::ActiveRecord'
support.cannot_reference_constants 'RubyLLM::ActiveRecord', 'RubyLLM::Protocols', 'RubyLLM::Providers'

# Conversion belongs to the Rails boundary. Plain Ruby objects may accept a
# record that responds to #to_llm, but they never define persistence
# conversion methods themselves.
domain.method_names.matching(/\A(to|from)_llm\z/)
      .forbidden(because: 'convert Active Record values inside the Rails integration')

# The Rails integration builds on the domain and support layers and delegates
# through the Provider contract, not wire protocols or concrete adapters.
rails_integration.cannot_reference_constants 'RubyLLM::Protocols', 'RubyLLM::Providers'

# The domain is plain Ruby; it must not call ActiveRecord persistence.
domain.cannot_call :save!, :update!, :create!, :destroy!, :transaction

# Generic Ruby naming idioms: no get_/set_ accessors, no is_ predicate prefix.
preset :ruby_conventions

# Capabilities are one query, supports?(:name), never a supports_*? predicate.
support.method_names.matching(/\Asupports_\w+\?\z/).forbidden(because: 'query capabilities with supports?(:name)')

# What a wire format can carry is a bare predicate, like Provider#files?.
protocol_contract.method_names.matching(/\Asupports_\w+\?\z/).forbidden(because: 'name the predicate after the thing')
protocols.method_names.matching(/\Asupports_\w+\?\z/).forbidden(because: 'name the predicate after the thing')
providers.method_names.matching(/\Asupports_\w+\?\z/).forbidden(because: 'name the predicate after the thing')

provider_capabilities.method_names
                     .matching(
                       /context_window|max_(?:output_)?tokens|pric|family|modalit|release_date|knowledge_cutoff/
                     )
                     .forbidden(because: 'keep model metadata in models.dev or provider model listings')
provider_capabilities.must_implement :augment, scope: :class

# The Agent is a declarative wrapper over Chat: every Chat#with_x setter has a
# matching bare class-level macro.
# temperature and max_output_tokens are generated by a define_method loop that
# static analysis cannot see.
chat.method_names.matching(/\Awith_(?<option>.+)/)
    .requires('%<option>s', on: agent, scope: :class, except: %i[with_temperature with_max_output_tokens])

entrypoint.method_names(scope: :class).matching(/\Arealtime\z/)
          .forbidden(because: 'RubyLLM 2.0 exposes individual audio operations, not a realtime session API')
context.method_names.matching(/\Arealtime\z/)
       .forbidden(because: 'contexts expose the same individual operations as RubyLLM')
chat.method_names.matching(/\A(?:with_storage|storage)\z/)
    .forbidden(because: 'chat requests use local history instead of provider-stored conversation state')
agent.method_names(scope: :class).matching(/\Astorage\z/)
     .forbidden(because: 'agents do not configure provider conversation storage')
agent.method_names.matching(/\A(?:with_storage|storage)\z/)
     .forbidden(because: 'agents expose the same conversation API as Chat')

# Provider and protocol vocabulary stays in providers and protocols. A domain
# object or the Rails integration never names a provider or a wire format in a
# method, and never carries a table of provider values (finish reasons, error
# phrases, strict-mode rules): protocols normalize on the way in and out.
PROVIDER_VOCABULARY = /openai|anthropic|gemini|bedrock|converse|cohere|mistral|vertex|azure|ollama|xai|deepseek|
                       perplexity|openrouter|gpustack|elevenlabs|deepgram|typesafe|system_one|noul|responses|chat_completions/xi
domain.method_names.matching(PROVIDER_VOCABULARY)
      .forbidden(because: 'provider and protocol vocabulary belongs in providers and protocols')
rails_integration.method_names.matching(PROVIDER_VOCABULARY)
                 .forbidden(because: 'provider and protocol vocabulary belongs in providers and protocols')

# Provider-specific knowledge lives with its provider. Outside providers,
# protocols, and the entrypoint that registers them, no code lists provider
# slugs: no table keyed by them, no case or comparison on them. A provider
# answers through a Provider class hook (open_telemetry_name,
# models_dev_provider_ids) instead. Slugs come from the entrypoint's
# registrations, so a new provider is covered as soon as it is registered.
component :provider_agnostic,
          in: 'lib/ruby_llm/**/*.rb',
          except: %w[lib/ruby_llm/providers/**/*.rb lib/ruby_llm/protocols/**/*.rb]

class ProviderSlugLiterals
  # Visits one file and records each literal collection naming a slug.
  class Finder < Prism::Visitor
    attr_reader :findings

    def initialize(slugs, except)
      super()
      @slugs = slugs
      @except = except
      @findings = []
    end

    def visit_constant_write_node(node)
      return if @except.include?(node.name)

      super
    end

    def visit_array_node(node)
      record(node, node.elements)
      super
    end

    def visit_hash_node(node)
      record(node, node.elements.flat_map { |pair| pair.respond_to?(:key) ? [pair.key, pair.value] : [] })
      super
    end

    def visit_when_node(node)
      record(node, node.conditions)
      super
    end

    def visit_call_node(node)
      record(node, [node.receiver, *node.arguments&.arguments]) if %i[== != eql? equal?].include?(node.name)
      super
    end

    private

    def record(node, values)
      named = values.filter_map { |value| value.unescaped if value.respond_to?(:unescaped) } & @slugs
      @findings << [node.location, named] if named.any?
    end
  end

  def initialize(source, except: [])
    @source = source
    @except = except
  end

  def id
    'providers.slug_literals'
  end

  def evaluate(graph)
    component = graph.components[@source]
    return [] unless component

    slugs = registered_slugs(File.join(graph.root, 'lib/ruby_llm.rb'))
    raise "#{id} found no Provider.register calls in lib/ruby_llm.rb" if slugs.empty?

    component.files.sort.flat_map { |path| diagnostics(path, slugs) }
  end

  private

  def registered_slugs(entrypoint)
    Registrations.new.tap { |finder| Prism.parse_file(entrypoint).value.accept(finder) }.slugs
  end

  # Collects the names passed to Provider.register, as a symbol or a string.
  class Registrations < Prism::Visitor
    attr_reader :slugs

    def initialize
      super
      @slugs = []
    end

    def visit_call_node(node)
      name = node.arguments&.arguments&.first
      if node.name == :register && node.receiver&.slice&.end_with?('Provider') && name.respond_to?(:unescaped)
        @slugs << name.unescaped
      end
      super
    end
  end

  def diagnostics(path, slugs)
    finder = Finder.new(slugs, @except)
    Prism.parse_file(path).value.accept(finder)
    finder.findings.map do |location, named|
      ArchSpec::Diagnostic.new(
        rule: id,
        message: "#{@source} lists provider slugs",
        location: ArchSpec::SourceLocation.point(path, location.start_line, location.start_column + 1),
        evidence: named.join(', ')
      )
    end
  end
end

# PROVIDER_PREFERENCE ranks first-party providers above the aggregators that
# resell their models. It orders providers against each other, so it waits for
# a design that lets each provider state its own rank.
rule ProviderSlugLiterals.new(:provider_agnostic, except: %i[PROVIDER_PREFERENCE]),
     because: 'provider-specific knowledge belongs in that provider, behind a Provider class hook'
