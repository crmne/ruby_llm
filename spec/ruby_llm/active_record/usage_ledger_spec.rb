# frozen_string_literal: true

require 'rails_helper'
require_relative '../../support/query_helpers'

RSpec.describe RubyLLM::ActiveRecord::Usage do
  include_context 'with configured RubyLLM'

  let(:owner) { Chat.create!(model: model_for(:anthropic)) }
  let(:audio) { File.expand_path('../../fixtures/ruby.wav', __dir__) }
  let(:transcription_model) { model_for(:gemini, :transcription) }
  let(:embedding_model) { model_for(:openai, :embedding) }
  let(:judgment_model) { model_for(:typesafe, :judgment) }

  def json_response(body, status: 200)
    { status:, body: body.to_json, headers: { 'Content-Type' => 'application/json' } }
  end

  def stub_embedding
    body = { model: embedding_model, data: [{ embedding: [0.1, 0.2] }], usage: { prompt_tokens: 3, total_tokens: 3 } }
    stub_request(:post, 'https://api.openai.com/v1/embeddings').to_return(json_response(body))
  end

  def stub_one_shot_operations
    stub_embedding
    stub_request(:post, 'https://api.openai.com/v1/images/generations')
      .to_return(json_response({ data: [{ b64_json: 'aGk=' }], usage: { input_tokens: 5, output_tokens: 7 } }))
    stub_request(:post, "https://generativelanguage.googleapis.com/v1beta/models/#{transcription_model}:generateContent")
      .to_return(json_response({ candidates: [{ content: { parts: [{ text: 'Ruby' }] }, finishReason: 'STOP' }],
                                 usageMetadata: { promptTokenCount: 40, candidatesTokenCount: 2 } }))
    stub_request(:post, 'https://api.typesafe.ai/v1/systemone')
      .to_return(json_response({ model: judgment_model, answers: { urgent: { type: 'noul', noul: 0.9 } },
                                 usage: { input_tokens: 11, output_tokens: 1 } }))
  end

  def embed(**)
    RubyLLM.embed('Ruby', model: embedding_model, provider: :openai, **)
  end

  def stub_chat_reply
    reply = { id: 'msg_1', type: 'message', role: 'assistant', model: model_for(:anthropic),
              content: [{ type: 'text', text: 'Hi' }], stop_reason: 'end_turn',
              usage: { input_tokens: 9, output_tokens: 2 } }
    stub_request(:post, 'https://api.anthropic.com/v1/messages').to_return(json_response(reply))
  end

  def rows_for(record)
    described_class.where(owner: record).order(:id)
  end

  it 'writes a row for each one-shot operation, attributed to its owner and to no chat' do
    stub_one_shot_operations

    embed(owner:)
    RubyLLM.paint('A paper boat', model: model_for(:openai, :image), provider: :openai, owner:)
    RubyLLM.transcribe(audio, model: transcription_model, provider: :gemini, owner:)
    RubyLLM.judge('Help', model: judgment_model, provider: :typesafe, assume_model_exists: true, owner:,
                          questions: { urgent: { type: :probability, instructions: 'Is this urgent?' } })

    rows = rows_for(owner)
    expect(rows.map(&:operation)).to eq(%w[embedding image transcription judgment])
    expect(rows.map(&:status)).to all(eq('succeeded'))
    expect(rows.map(&:chat_id)).to all(be_nil)
    expect(rows.map { |row| [row.input_tokens, row.output_tokens] }).to eq([[3, nil], [5, 7], [40, 2], [11, 1]])
    expect(rows.first).to have_attributes(provider: 'openai', model: embedding_model, owner:)
  end

  it 'attributes rows to the ambient owner, lets the keyword win, and writes unattributed rows' do
    stub_embedding
    other = Chat.create!(model: model_for(:anthropic))

    expect do
      RubyLLM.with_owner(owner) do
        embed
        embed(owner: other)
      end
      embed
    end.to change(described_class, :count).by(3)

    expect(rows_for(owner).count).to eq(1)
    expect(rows_for(other).count).to eq(1)
    expect(described_class.last).to have_attributes(owner_type: nil, owner_id: nil, chat_id: nil)
  end

  it 'records an attempt that failed after the provider may have billed it' do
    stub_request(:post, 'https://api.openai.com/v1/embeddings')
      .to_return(json_response({ error: { message: 'Boom' } }, status: 500))

    expect { embed(owner:) }.to raise_error(RubyLLM::ServerError)

    expect(rows_for(owner).map(&:status)).to eq(['failed'])
  end

  it 'records a blocked transcription with the tokens the provider billed' do
    stub_request(:post, "https://generativelanguage.googleapis.com/v1beta/models/#{transcription_model}:generateContent")
      .to_return(json_response({ promptFeedback: { blockReason: 'SAFETY' },
                                 usageMetadata: { promptTokenCount: 133, totalTokenCount: 133 } }))

    expect { RubyLLM.transcribe(audio, model: transcription_model, provider: :gemini, owner:) }
      .to raise_error(RubyLLM::ContentFilterError)

    expect(rows_for(owner).sole).to have_attributes(operation: 'transcription', status: 'failed', chat_id: nil,
                                                    input_tokens: 133)
  end

  it 'records the search units a rerank billed, with an unknown cost when no price is known' do
    stub_request(:post, 'https://api.cohere.com/v2/rerank')
      .to_return(json_response({ results: [{ index: 0, relevance_score: 0.9 }],
                                 meta: { billed_units: { search_units: 1 } } }))

    RubyLLM.rerank('Ruby', ['Ruby is a language'], model: 'rerank-v3.5', provider: :cohere, owner:)

    expect(rows_for(owner).sole).to have_attributes(operation: 'rerank', search_units: 1, search_units_cost: nil,
                                                    total_cost: nil)
  end

  it 'stores characters, audio seconds, and search units with their costs and reads them back' do
    model = RubyLLM::Model.new(id: 'unit-model', provider: 'cohere',
                               pricing: { characters: { standard: { input_per_million: 30.0 } },
                                          audio_seconds: { standard: { input_per_million: 100.0 } },
                                          search_units: { standard: { input_per_million: 2000.0 } } })
    tokens = RubyLLM::Tokens.new(characters: 1_000, audio_seconds: 1.5, search_units: 2)
    entry = RubyLLM::Accounting::Usage::Entry.new(operation: :rerank, provider: 'cohere', model: 'unit-model',
                                                  status: :succeeded, tokens:, owner:,
                                                  cost: RubyLLM::Cost.new(tokens:, model:))

    described_class.record(entry)
    row = rows_for(owner).sole

    expect(row).to have_attributes(characters: 1_000, audio_seconds: 1.5, search_units: 2)
    expect(row.characters_cost.to_f).to be_within(1e-10).of(0.03)
    expect(row.tokens).to have_attributes(characters: 1_000, audio_seconds: 1.5, search_units: 2)
    expect(row.cost.search_units).to be_within(1e-10).of(0.004)
    expect(row.cost.total).to be_within(1e-10).of(0.03415)
  end

  it 'reads back thinking billed inside output as priced' do
    model = RubyLLM::Model.new(id: 'output-model', provider: 'anthropic',
                               pricing: { text_tokens: { standard: { input_per_million: 1.0,
                                                                     output_per_million: 2.0 } } })
    tokens = RubyLLM::Tokens.new(input: 50, output: 1306, thinking: 1087)
    entry = RubyLLM::Accounting::Usage::Entry.new(operation: :chat, provider: 'anthropic', model: 'output-model',
                                                  status: :succeeded, tokens:, owner:,
                                                  cost: RubyLLM::Cost.new(tokens:, model:))

    described_class.record(entry)
    row = rows_for(owner).sole

    expect(row).to have_attributes(thinking_tokens: 1087, thinking_cost: nil)
    expect(row.cost).not_to be_missing(:thinking)
    expect(row.cost.total).to be_within(1e-10).of(0.002662)
  end

  it 'writes a row for a guardrail moderation, naming the guardrail and version it ran' do
    RubyLLM.config.bedrock_guardrail_id = 'test-guardrail'
    RubyLLM.config.bedrock_guardrail_version = '1'
    stub_request(:post, %r{/guardrail/test-guardrail/version/1/apply\z})
      .to_return(json_response({ action: 'NONE', assessments: [], usage: { contentPolicyUnits: 1 } }))

    result = RubyLLM.moderate('Review this.', provider: :bedrock, owner:)

    expect(result.raw['usage']).to eq('contentPolicyUnits' => 1)
    expect(rows_for(owner).sole).to have_attributes(operation: 'moderation', provider: 'bedrock',
                                                    model: 'test-guardrail:1', status: 'succeeded',
                                                    total_cost: nil)
  end

  it 'writes a row when a video or research job finishes, attributed to the owner at submission' do
    provider = instance_double(RubyLLM::Providers::Gemini, slug: 'gemini')
    video_protocol = instance_double(RubyLLM::Protocols::Gemini, config: RubyLLM.config, provider:)
    research_protocol = instance_double(RubyLLM::Protocols::VertexAI::Research, config: RubyLLM.config)
    allow(video_protocol).to receive(:refresh_video_job).and_return({ status: :completed })
    allow(research_protocol).to receive(:refresh_research_job)
      .and_return(status: :completed, tokens: RubyLLM::Tokens.new(input: 1200, output: 300, reported_cost: 0.42))
    video, research = RubyLLM.with_owner(owner) do
      [RubyLLM::VideoJob.new(id: 'operations/op-1', protocol: video_protocol, model: 'veo-3.1-fast-generate-preview'),
       RubyLLM::ResearchJob.new(id: 'job-1', provider: :vertexai, agent: 'agent-id', protocol: research_protocol,
                                status: :pending)]
    end

    video.refresh
    research.refresh

    expect(rows_for(owner).map { |row| [row.operation, row.model, row.status, row.total_cost&.to_f] })
      .to eq([['video', 'veo-3.1-fast-generate-preview', 'succeeded', nil],
              ['research', 'agent-id', 'succeeded', 0.42]])
  end

  it 'reads an entry back with its owner and workflow' do
    workflow = { workflow_id: 'wf', workflow_name: 'Nightly' }
    record = described_class.create!(operation: 'chat', provider: 'openai', model: model_for(:openai),
                                     status: 'succeeded', owner:, **workflow)

    expect(record.to_entry).to have_attributes(owner:, workflow:)
  end

  it 'loads a chat whose owner class is gone, with the owners that are left' do
    chat = Chat.create!(model: model_for(:openai))
    attributes = { provider: 'openai', model: model_for(:openai), operation: 'chat', status: 'succeeded' }
    reply = chat.messages.create!(role: :assistant, content: 'Hello')
    described_class.create!(**attributes, chat:, message: reply, owner_type: 'RenamedAccount', owner_id: 1)
    described_class.create!(**attributes, chat:, owner:)

    found = Chat.find(chat.id)

    expect(found.to_llm.usage_entries.map(&:owner)).to eq([nil, owner])
    expect(found.ruby_llm_usage_entries.map(&:owner)).to eq([nil, owner])
  end

  it 'raises what an owner that still exists raises while it loads' do
    record = described_class.create!(operation: 'chat', provider: 'openai', model: model_for(:openai),
                                     status: 'succeeded', owner:)
    allow(record).to receive(:owner).and_raise(NoMethodError)

    expect { record.to_entry }.to raise_error(NoMethodError)
  end

  it 'reads an owner whose subclass is gone as none' do
    record = described_class.create!(operation: 'chat', provider: 'openai', model: model_for(:openai),
                                     status: 'succeeded', owner:)
    allow(record).to receive(:owner).and_raise(ActiveRecord::SubclassNotFound)
    allow(ActiveRecord::Associations::Preloader).to receive(:new).and_raise(ActiveRecord::SubclassNotFound)

    expect(described_class.preload_owners([record])).to be_nil
    expect(record.to_entry.owner).to be_nil
  end

  it 'reads no owner from a table without the owner columns' do
    created = described_class.create!(operation: 'chat', provider: 'openai', model: model_for(:openai),
                                      status: 'succeeded', owner:)
    record = described_class.find(created.id)
    allow(described_class).to receive(:column_names).and_return(described_class.column_names - ['owner_id'])
    allow(record).to receive(:has_attribute?).and_call_original
    allow(record).to receive(:has_attribute?).with(:owner_id).and_return(false)

    expect(described_class.preload_owners([record])).to be_nil
    expect(record.association(:owner)).not_to be_loaded
    expect(record.to_entry.owner).to be_nil
  end

  it 'writes a persisted chat attempt once, linked to both its chat and owner' do
    stub_chat_reply
    chat = Chat.create!(model: model_for(:anthropic))

    expect { RubyLLM.with_owner(owner) { chat.ask('Hello') } }.to change(described_class, :count).by(1)

    expect(chat.reload.ruby_llm_usages.sole).to have_attributes(operation: 'chat', chat:, owner:,
                                                                message: chat.messages.last, input_tokens: 9)
  end

  it 'writes the attempts of a persisted chat with its own owner, linked to both' do
    stub_chat_reply
    chat = Chat.create!(model: model_for(:anthropic))

    expect(chat.with_owner(owner)).to be(chat)
    expect(chat.to_llm.owner).to eq(owner)
    expect { chat.ask('Hello') }.to change(described_class, :count).by(1)

    expect(chat.reload.ruby_llm_usages.sole).to have_attributes(operation: 'chat', chat:, owner:)
  end

  it 'keeps the owner of each turn when different people use the same chat' do
    stub_chat_reply
    chat = Chat.create!(model: model_for(:anthropic))
    other = Chat.create!(model: model_for(:anthropic))

    RubyLLM.with_owner(owner) { chat.ask('Hello') }
    RubyLLM.with_owner(other) { chat.reload.ask('Hello again') }
    chat.reload.ask('Goodbye')

    expect(chat.reload.ruby_llm_usages.map(&:owner)).to eq([owner, other, nil])
  end

  it 'keeps the owner of a failed chat attempt that produced no message' do
    stub_request(:post, 'https://api.anthropic.com/v1/messages')
      .to_return(json_response({ error: { type: 'api_error', message: 'Boom' } }, status: 500))
    chat = Chat.create!(model: model_for(:anthropic))

    expect { RubyLLM.with_owner(owner) { chat.ask('Hello') } }.to raise_error(RubyLLM::ServerError)

    expect(chat.reload.ruby_llm_usages.sole).to have_attributes(owner:, status: 'failed', message: nil)
  end

  it 'keeps the owner of a cancelled chat attempt with partial usage' do
    chat = Chat.create!(model: model_for(:anthropic))
    provider = chat.to_llm.provider
    allow(provider).to receive(:complete) do |_messages, usage_recorder:, **|
      tracker = RubyLLM::Accounting::Usage::Tracker.new(operation: :chat, provider:, model: chat.model.to_llm,
                                                        config: RubyLLM.config, on_finish: usage_recorder)
      entry = tracker.start
      tracker.observe_tokens(RubyLLM::Tokens.new(input: 9, output: 1))
      error = RubyLLM::CancelledError.new('Cancelled')
      tracker.fail_attempt(entry, error)
      raise error
    end

    expect { RubyLLM.with_owner(owner) { chat.ask('Hello') } }.to raise_error(RubyLLM::CancelledError)

    expect(chat.reload.ruby_llm_usages.sole).to have_attributes(owner:, status: 'cancelled', message: nil,
                                                                input_tokens: 9, output_tokens: 1)
  end

  it 'attributes the rows of a chat without a record to the owner' do
    stub_chat_reply

    RubyLLM.with_owner(owner) { RubyLLM.chat(model: model_for(:anthropic)).ask('Hello') }

    expect(rows_for(owner).sole).to have_attributes(operation: 'chat', chat_id: nil, output_tokens: 2)
  end

  it 'writes unattributed rows for an owner that is not a record' do
    stub_chat_reply
    stub_embedding
    chat = Chat.create!(model: model_for(:anthropic))

    RubyLLM.with_owner('user-42') do
      expect(chat.ask('Hello').content).to eq('Hi')
      embed
    end

    expect(described_class.order(:id).last(2).map { |row| [row.operation, row.owner_id] })
      .to eq([['chat', nil], ['embedding', nil]])
  end

  it 'records the workflow and step of chat and one-shot rows so a workflow can be summed' do
    stub_chat_reply
    stub_embedding
    chat = Chat.create!(model: model_for(:anthropic))

    RubyLLM.workflow('Support reply', id: "chat-#{chat.id}") do |workflow|
      workflow.step('Retrieve', id: 'step-1') { embed }
      workflow.step('Answer', id: 'step-2') { chat.ask('Hello') }
    end
    embed

    rows = described_class.where(workflow_id: "chat-#{chat.id}").order(:id)
    expect(rows.map { |row| [row.operation, row.chat_id, row.workflow_name, row.workflow_step_id] })
      .to eq([['embedding', nil, 'Support reply', 'step-1'], ['chat', chat.id, 'Support reply', 'step-2']])
    expect(rows.group(:workflow_step_name).sum(:input_tokens)).to eq('Retrieve' => 3, 'Answer' => 9)
    expect(described_class.order(:id).last).to have_attributes(workflow_id: nil, workflow_name: nil,
                                                               workflow_step_name: nil)
  end

  it 'records the workflow of a completion added out of band' do
    chat = Chat.create!(model: model_for(:anthropic))
    response = RubyLLM::Message.new(role: :assistant, content: 'Batch response', model_id: model_for(:anthropic),
                                    tokens: RubyLLM::Tokens.new(input: 4, output: 2))

    RubyLLM.workflow('Nightly summaries', id: 'nightly-1') do |workflow|
      workflow.step('Collect results') { chat.add_completion(response) }
    end

    expect(chat.reload.ruby_llm_usages.sole).to have_attributes(workflow_id: 'nightly-1',
                                                                workflow_step_name: 'Collect results')
  end

  it 'records the workflow a video or research job was submitted in when it finishes outside it' do
    provider = instance_double(RubyLLM::Providers::Gemini, slug: 'gemini')
    video_protocol = instance_double(RubyLLM::Protocols::Gemini, config: RubyLLM.config, provider:)
    research_protocol = instance_double(RubyLLM::Protocols::VertexAI::Research, config: RubyLLM.config)
    allow(video_protocol).to receive(:refresh_video_job).and_return({ status: :completed })
    allow(research_protocol).to receive(:refresh_research_job).and_return(status: :completed)
    jobs = RubyLLM.workflow('Launch', id: 'launch-1') do |workflow|
      workflow.step('Render') do
        [RubyLLM::VideoJob.new(id: 'operations/op-1', protocol: video_protocol, model: 'veo-3.1-fast-generate-preview'),
         RubyLLM::ResearchJob.new(id: 'job-1', provider: :vertexai, agent: 'agent-id', protocol: research_protocol,
                                  status: :pending)]
      end
    end

    jobs.each(&:refresh)

    rows = described_class.where(workflow_id: 'launch-1').order(:id)
    expect(rows.map { |row| [row.operation, row.workflow_step_name] })
      .to eq([%w[video Render], %w[research Render]])
  end

  it 'writes rows without a workflow to a ledger that has no workflow columns yet' do
    stub_embedding
    allow(described_class).to receive(:column_names)
      .and_return(described_class.column_names - described_class::WORKFLOW_COLUMNS.map(&:to_s))

    RubyLLM.workflow('Search', id: 'search-1') { embed(owner:) }

    expect(rows_for(owner).sole).to have_attributes(operation: 'embedding', workflow_id: nil)
  end

  it 'logs a failed chat row write and returns the reply' do
    stub_chat_reply
    chat = Chat.create!(model: model_for(:anthropic))
    allow(described_class).to receive(:new).and_raise(ActiveRecord::StatementInvalid, 'disk full')
    allow(RubyLLM.logger).to receive(:warn)

    expect(chat.ask('Hello').content).to eq('Hi')
    expect(chat.reload.messages.map(&:role)).to eq(%w[user assistant])
    expect(RubyLLM.logger).to have_received(:warn).with(/could not record chat usage.*disk full/)
  end

  it 'logs a failed write and returns the result of the operation' do
    stub_embedding
    allow(described_class).to receive(:create!).and_raise(ActiveRecord::StatementInvalid, 'disk full')
    allow(RubyLLM.logger).to receive(:warn)

    expect(embed(owner:).vectors).to eq([0.1, 0.2])
    expect(RubyLLM.logger).to have_received(:warn).with(/could not record embedding usage.*disk full/)
  end

  it 'keeps the caller transaction usable when a write fails' do
    stub_embedding
    allow(described_class).to receive(:create!).and_raise(ActiveRecord::StatementInvalid, 'constraint failed')
    allow(RubyLLM.logger).to receive(:warn)

    Chat.transaction do
      embed(owner:)
      Chat.create!(model: model_for(:anthropic))
    end

    expect(rows_for(owner)).to be_empty
  end

  context 'when a chat row cannot be linked to its message' do
    before do
      described_class.connection.execute(<<~SQL.squish)
        CREATE TRIGGER reject_usage_link BEFORE UPDATE OF message_id ON ruby_llm_usages
        BEGIN SELECT RAISE(ABORT, 'usage link rejected'); END
      SQL
      allow(RubyLLM.logger).to receive(:warn)
    end

    after { described_class.connection.execute('DROP TRIGGER reject_usage_link') }

    it 'logs the failed link and returns the reply' do
      stub_chat_reply
      chat = Chat.create!(model: model_for(:anthropic))

      expect(chat.ask('Hello').content).to eq('Hi')
      expect(chat.reload.messages.map { |message| [message.role, message.content] })
        .to eq([%w[user Hello], %w[assistant Hi]])
      expect(RubyLLM.logger).to have_received(:warn).with(/could not link usage to message.*usage link rejected/)
    end

    it 'keeps the row with its chat and counts it in the chat totals' do
      stub_chat_reply
      chat = Chat.create!(model: model_for(:anthropic))

      chat.ask('Hello')

      expect(chat.reload.ruby_llm_usages.sole).to have_attributes(status: 'succeeded', message: nil,
                                                                  input_tokens: 9, output_tokens: 2)
      expect(Chat.find(chat.id).tokens).to have_attributes(input: 9, output: 2)
    end

    it 'rolls the failed link back to a savepoint' do
      stub_chat_reply
      chat = Chat.create!(model: model_for(:anthropic))

      statements = QueryHelpers.matching(/SAVEPOINT/) { chat.ask('Hello') }

      expect(statements).to include(a_string_starting_with('ROLLBACK TO SAVEPOINT'))
    end

    it 'keeps the tool calls of the reply and finishes the tool loop' do
      stub_const('ClockTool', Class.new(RubyLLM::Tool) { def execute = 'noon' })
      tool_use = { id: 'msg_0', type: 'message', role: 'assistant', model: model_for(:anthropic),
                   content: [{ type: 'tool_use', id: 'toolu_1', name: 'clock', input: {} }],
                   stop_reason: 'tool_use', usage: { input_tokens: 7, output_tokens: 3 } }
      answer = tool_use.merge(content: [{ type: 'text', text: 'Hi' }], stop_reason: 'end_turn')
      stub_request(:post, 'https://api.anthropic.com/v1/messages')
        .to_return(json_response(tool_use), json_response(answer))
      chat = Chat.create!(model: model_for(:anthropic))

      expect(chat.with_tools(ClockTool).ask('What time is it?').content).to eq('Hi')
      expect(chat.reload.messages.map(&:role)).to eq(%w[user assistant tool assistant])
      expect(chat.messages.second.tool_calls.keys).to eq([chat.messages.third.parent_tool_call.id])
      expect(chat.ruby_llm_usages.map(&:message_id)).to eq([nil, nil])
    end

    it 'keeps the caller transaction usable' do
      stub_chat_reply
      chat = Chat.create!(model: model_for(:anthropic))

      later = Chat.transaction do
        chat.ask('Hello')
        Chat.create!(model: model_for(:anthropic))
      end

      expect(Chat.exists?(later.id)).to be(true)
      expect(chat.reload.messages.last.content).to eq('Hi')
    end
  end

  it 'returns the connection a thread borrowed to write its row' do
    entry = RubyLLM::Accounting::Usage::Entry.new(operation: :embedding, provider: :openai, model: embedding_model,
                                                  status: :succeeded, owner:)

    thread = Thread.new { described_class.record(entry) }.join

    expect(rows_for(owner).count).to eq(1)
    expect(ActiveRecord::Base.connection_pool.connections.map(&:owner)).not_to include(thread)
  end

  it 'skips attempts without a model, which the ledger cannot store' do
    entry = RubyLLM::Accounting::Usage::Entry.new(operation: :moderation, provider: :bedrock, model: nil,
                                                  status: :succeeded, owner:)

    expect { described_class.record(entry) }.not_to change(described_class, :count)
  end
end
