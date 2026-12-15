# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  def render_with_compaction(model:, provider:, protocol: nil, **options)
    RubyLLM.chat(model: model, provider: provider, protocol: protocol)
           .with_compaction(**options)
           .ask_later('Hello')
           .render
  end

  describe '#with_compaction' do
    it 'returns self and remembers the options' do
      chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)

      expect(chat.with_compaction(at: 50_000)).to be(chat)
      expect(chat.compaction).to eq(at: 50_000)
    end

    it 'enables the provider default when given no options' do
      chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_compaction

      expect(chat.compaction).to eq({})
    end

    it 'disables compaction with false' do
      chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_compaction(at: 50_000)

      expect(chat.with_compaction(false).compaction).to be(false)
    end

    it 'rejects nil' do
      expect { RubyLLM.chat.with_compaction(nil) }
        .to raise_error(ArgumentError, /accepts true, false, or compaction options/)
    end

    it 'treats true like a bare call' do
      expect(RubyLLM.chat.with_compaction(true).compaction).to eq({})
    end

    it 'names the portable options when given one it does not have' do
      chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)

      expect { chat.with_compaction(compact_threshold: 50_000) }
        .to raise_error(ArgumentError, /:at, :instructions, :pause_after, :model.*:compact_threshold/m)
    end

    it 'sends nothing when compaction is off' do
      payload = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).ask_later('Hello').render

      expect(payload).not_to have_key(:context_management)
    end
  end

  describe 'provider mapping' do
    it 'maps to a context_management edit on Anthropic' do
      payload = render_with_compaction(model: model_for(:anthropic), provider: :anthropic, at: 50_000)

      expect(payload[:context_management]).to eq(
        edits: [{ type: 'compact_20260112', trigger: { type: 'input_tokens', value: 50_000 } }]
      )
    end

    it 'leaves the Anthropic trigger to the API when no threshold is given' do
      payload = render_with_compaction(model: model_for(:anthropic), provider: :anthropic)

      expect(payload.dig(:context_management, :edits)).to eq([{ type: 'compact_20260112' }])
    end

    it 'carries instructions and pause_after into the Anthropic edit' do
      payload = render_with_compaction(model: model_for(:anthropic), provider: :anthropic,
                                       at: 50_000, instructions: 'Keep every decision.', pause_after: true)

      expect(payload.dig(:context_management, :edits, 0)).to include(
        instructions: 'Keep every decision.',
        pause_after_compaction: true
      )
    end

    it 'maps to a compact_threshold entry on the OpenAI Responses API' do
      payload = render_with_compaction(model: model_for(:openai), provider: :openai, protocol: :responses, at: 200_000)

      expect(payload[:context_management]).to eq([{ type: 'compaction', compact_threshold: 200_000 }])
    end

    it 'omits the OpenAI threshold when no threshold is given' do
      payload = render_with_compaction(model: model_for(:openai), provider: :openai, protocol: :responses)

      expect(payload[:context_management]).to eq([{ type: 'compaction' }])
    end

    it 'maps to a compact_threshold entry on Azure Responses' do
      payload = render_with_compaction(model: model_for(:azure, :thinking), provider: :azure, protocol: :responses,
                                       at: 200_000)

      expect(payload[:context_management]).to eq([{ type: 'compaction', compact_threshold: 200_000 }])
    end

    it 'sends nothing on Anthropic dialects that ignore context_management' do
      payload = render_with_compaction(model: model_for(:minimax), provider: :minimax, at: 50_000)

      expect(payload).not_to have_key(:context_management)
    end

    it 'sends nothing on OpenRouter, where RubyLLM writes the summary' do
      payload = render_with_compaction(model: model_for(:openrouter), provider: :openrouter)

      expect(payload).not_to have_key(:plugins)
    end

    it 'sends nothing to OpenAI when the summary has instructions OpenAI cannot take' do
      payload = render_with_compaction(model: model_for(:openai), provider: :openai, protocol: :responses,
                                       at: 200_000, instructions: 'Keep every decision.')

      expect(payload).not_to have_key(:context_management)
    end

    it 'sends nothing to Anthropic when another model writes the summary' do
      payload = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
                       .with_compaction(at: 50_000, model: model_for(:openai))
                       .ask_later('Hello')
                       .render

      expect(payload).not_to have_key(:context_management)
    end

    it 'drops compaction for providers that manage context themselves' do
      payload = render_with_compaction(model: model_for(:gemini), provider: :gemini, at: 50_000)

      expect(payload.to_s).not_to include('compact')
    end

    it 'drops compaction on Responses services that do not serve the parameter' do
      payload = render_with_compaction(model: model_for(:xai), provider: :xai,
                                       protocol: :responses, at: 50_000)

      expect(payload).not_to have_key(:context_management)
    end

    it 'drops compaction on Chat Completions' do
      payload = render_with_compaction(model: model_for(:openai), provider: :openai,
                                       protocol: :chat_completions, at: 50_000)

      expect(payload).not_to have_key(:context_management)
    end

    it 'lets provider options override the mapped value' do
      payload = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
                       .with_compaction(at: 50_000)
                       .with_provider_options(context_management: { edits: [] })
                       .ask_later('Hello')
                       .render

      expect(payload.dig(:context_management, :edits)).to eq([])
    end
  end

  describe "anthropic #{model_for(:anthropic, :compaction)}", :live do
    # Compaction only runs on a conversation big enough to cross the
    # threshold, so the filler is generated rather than checked in.
    let(:notes) { 'The quick brown fox jumps over the lazy dog. ' * 9000 }

    it 'compacts a long conversation and bills the summarization pass' do
      chat = RubyLLM.chat(model: model_for(:anthropic, :compaction), provider: :anthropic).with_compaction(at: 50_000)

      response = chat.ask("Here are my notes:\n#{notes}\nIn one sentence, which animal jumps in my notes?")

      compaction = response.server_tool_calls.find { |call| call.type == 'compaction' }
      expect(compaction).not_to be_nil
      expect(compaction.result).to be_a(String)
      expect(compaction.result).not_to be_empty
      expect(response.content).to include('fox')
      expect(response.raw_content.first['type']).to eq('compaction')
      expect(response.tokens.input).to be > 50_000
      expect(response.raw.body.dig('usage', 'input_tokens')).to be < response.tokens.input
    end
  end

  # Anthropic compacts on its own unless model: is given; naming the chat's
  # own model has RubyLLM write the summary, in place.
  {
    anthropic: [{}, { model: model_for(:anthropic) }], gemini: [{}, {}], bedrock: [{}, {}],
    openai: [{ protocol: :chat_completions }, {}]
  }.each do |slug, (options, compaction)|
    describe "summaries RubyLLM writes on #{model_for(slug)} (#{slug})", :live do
      it 'summarizes the earlier turns in place after an answer and answers from the summary' do
        chat = RubyLLM.chat(model: model_for(slug), provider: slug, **options).with_compaction(at: 20, **compaction)
        chat.add_message(role: :user, content: 'The project codename is Thimble. We write it in Ruby.')
        chat.add_message(role: :assistant, content: 'Noted: Thimble, written in Ruby.')

        chat.ask('Which database should a small Ruby web app start with? Answer in one sentence.')
        summary = chat.messages.last

        expect(summary.compaction?).to be(true)
        expect(summary.content).to include('Thimble')
        expect(summary.tokens.input).to be_positive

        answer = chat.ask('What is the project codename? Answer with one word.')

        expect(answer.content).to include('Thimble')
        expect(chat.messages.count(&:compaction?)).to eq(1)
      end
    end
  end

  describe 'request headers' do
    let(:anthropic) { RubyLLM::Protocols::Anthropic.new(RubyLLM::Providers::Anthropic.new(RubyLLM.config)) }

    it 'asks Anthropic for the compaction beta' do
      headers = anthropic.send(:apply_compaction_headers, {}, { at: 50_000 })

      expect(headers['anthropic-beta']).to eq('compact-2026-01-12')
    end

    it 'keeps betas another feature already asked for' do
      headers = anthropic.send(:apply_compaction_headers, { 'anthropic-beta' => 'mcp-client-2025-11-20' }, {})

      expect(headers['anthropic-beta']).to eq('mcp-client-2025-11-20,compact-2026-01-12')
    end

    it 'asks for the beta once when it is already there' do
      headers = anthropic.send(:apply_compaction_headers, { 'anthropic-beta' => 'compact-2026-01-12' }, {})

      expect(headers['anthropic-beta']).to eq('compact-2026-01-12')
    end

    it 'leaves headers alone for protocols with no compaction beta' do
      openai = RubyLLM::Protocols::Responses.new(RubyLLM::Providers::OpenAI.new(RubyLLM.config))

      expect(openai.send(:apply_compaction_headers, { 'x-test' => '1' }, {})).to eq('x-test' => '1')
    end
  end
end
