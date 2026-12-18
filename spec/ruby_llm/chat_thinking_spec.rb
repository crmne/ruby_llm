# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  describe '#with_thinking' do
    it 'uses the registered model controls without options' do
      payload = RubyLLM.chat(model: model_for(:openai, :reasoning_effort), provider: :openai)
                       .with_thinking
                       .render

      expect(payload.dig(:reasoning, :effort)).to eq('medium')
    end

    it 'uses the new model controls after switching models' do
      chat = RubyLLM.chat(model: model_for(:openai, :reasoning_effort), provider: :openai).with_thinking

      payload = chat.with_model(model_for(:anthropic), provider: :anthropic).render

      expect(payload[:thinking]).to eq(type: 'enabled', budget_tokens: 1024)
    end

    it 'uses a provider toggle before inventing a token budget' do
      payload = RubyLLM.chat(model: model_for(:gemini), provider: :gemini)
                       .with_thinking
                       .render

      expect(payload.dig(:generationConfig, :thinkingConfig, :thinkingBudget)).to eq(-1)
    end

    it 'uses a provider toggle before choosing an effort' do
      payload = RubyLLM.chat(model: model_for(:anthropic, :adaptive_thinking), provider: :anthropic)
                       .with_thinking
                       .render

      expect(payload[:thinking]).to eq(type: 'adaptive')
    end

    it 'turns a provider toggle into the smallest budget when the model needs one' do
      payload = RubyLLM.chat(model: model_for(:bedrock, :thinking), provider: :bedrock)
                       .with_thinking
                       .render

      expect(payload[:thinking]).to eq(type: 'enabled', budget_tokens: 1024)
    end

    it 'sends the registered off control with false' do
      payload = RubyLLM.chat(model: model_for(:openai, :reasoning_effort), provider: :openai)
                       .with_thinking(false)
                       .render

      expect(payload.dig(:reasoning, :effort)).to eq('none')
    end

    it 'maps false to a zero budget when the model uses one as its off control' do
      payload = RubyLLM.chat(model: model_for(:gemini), provider: :gemini)
                       .with_thinking(false)
                       .render

      expect(payload.dig(:generationConfig, :thinkingConfig, :thinkingBudget)).to eq(0)
    end

    it 'maps false to a provider toggle when the model exposes one' do
      payload = RubyLLM.chat(model: model_for(:bedrock), provider: :bedrock)
                       .with_thinking(false)
                       .render

      expect(payload[:additionalModelRequestFields]).to eq(reasoningConfig: { type: 'disabled' })
    end

    it 'does not add controls for an always-thinking model' do
      payload = RubyLLM.chat(model: model_for(:moonshot, :always_thinking), provider: :moonshot)
                       .with_thinking
                       .render

      expect(payload).not_to have_key(:thinking)
      expect(payload).not_to have_key(:reasoning_effort)
    end

    it 'raises when the registry has no controls for the model' do
      chat = RubyLLM.chat(model: 'private-reasoner', provider: :openai, assume_model_exists: true).with_thinking

      expect { chat.render }.to raise_error(ArgumentError, /does not know how to enable thinking/)
    end

    it 'raises when the registry has no off control for the model' do
      chat = RubyLLM.chat(model: model_for(:moonshot, :always_thinking), provider: :moonshot).with_thinking(false)

      expect { chat.render }.to raise_error(ArgumentError, /does not know how to disable thinking/)
    end

    it 'reads the request back when the registry has no controls for the model' do
      chat = RubyLLM.chat(model: 'private-reasoner', provider: :openai, assume_model_exists: true)

      expect(chat.with_thinking.thinking).to eq(enabled: true)
      expect(chat.with_thinking(false).thinking).to eq(enabled: false)
      expect { chat.render }.to raise_error(ArgumentError, /does not know how to disable thinking/)
    end

    it 'rejects nil instead of treating it as false' do
      expect { RubyLLM.chat.with_thinking(nil) }
        .to raise_error(ArgumentError, /accepts false or thinking options/)
      expect { RubyLLM.chat.with_thinking(effort: nil) }
        .to raise_error(ArgumentError, /options cannot be nil/)
    end

    it 'keeps explicit options independent of registry defaults' do
      chat = RubyLLM.chat(model: 'private-reasoner', provider: :openai, assume_model_exists: true)
                    .with_thinking(effort: :high)

      expect(chat.render.dig(:reasoning, :effort)).to eq('high')
    end

    it 'keeps encrypted reasoning for an assumed model with explicit thinking' do
      payload = RubyLLM.chat(model: 'private-reasoner', provider: :openai, assume_model_exists: true)
                       .with_thinking(effort: :high)
                       .render

      expect(payload[:include]).to eq(['reasoning.encrypted_content'])
    end

    it 'keeps encrypted reasoning for an unmapped Azure deployment with explicit thinking' do
      payload = RubyLLM.chat(model: 'private-reasoner', provider: :azure, protocol: :responses)
                       .with_thinking(effort: :high)
                       .render

      expect(payload[:include]).to eq(['reasoning.encrypted_content'])
    end

    it 'does not request encrypted reasoning for an assumed model without thinking' do
      payload = RubyLLM.chat(model: 'private-reasoner', provider: :openai, assume_model_exists: true).render

      expect(payload).not_to have_key(:include)
    end

    it 'does not request encrypted reasoning for a cataloged non-reasoning model with explicit thinking' do
      payload = RubyLLM.chat(model: 'gpt-4o-mini', provider: :openai, protocol: :responses)
                       .with_thinking(effort: :high)
                       .render

      expect(payload).not_to have_key(:include)
    end

    it 'does not request encrypted reasoning when an assumed model turns thinking off' do
      payload = RubyLLM.chat(model: 'private-reasoner', provider: :openai, assume_model_exists: true)
                       .with_thinking(effort: :none)
                       .render

      expect(payload).not_to have_key(:include)
    end

    it 'renders the display option inside the Anthropic thinking config' do
      payload = RubyLLM.chat(model: model_for(:anthropic, :adaptive_thinking), provider: :anthropic)
                       .with_thinking(effort: :high, display: :summarized)
                       .render

      expect(payload[:thinking]).to eq({ type: 'adaptive', display: 'summarized' })
      expect(payload.dig(:output_config, :effort)).to eq('high')
    end

    it 'renders display alone as adaptive thinking with the default effort' do
      payload = RubyLLM.chat(model: model_for(:anthropic, :adaptive_thinking), provider: :anthropic)
                       .with_thinking(display: :summarized)
                       .render

      expect(payload[:thinking]).to eq({ type: 'adaptive', display: 'summarized' })
      expect(payload[:output_config]).to be_nil
    end

    it 'passes provider-specific effort tiers through untouched' do
      payload = RubyLLM.chat(model: model_for(:openai, :reasoning_effort), provider: :openai)
                       .with_thinking(effort: :xhigh)
                       .render

      expect(payload.dig(:reasoning, :effort)).to eq('xhigh')
    end
  end

  describe 'thinking display', :live do
    context "with anthropic/#{model_for(:anthropic, :adaptive_thinking)}" do
      it 'returns readable thinking with display summarized' do
        chat = RubyLLM.chat(model: model_for(:anthropic, :adaptive_thinking), provider: :anthropic)
                      .with_thinking(effort: :xhigh, display: :summarized)

        response = chat.ask(
          'A farmer has chickens and rabbits, 35 heads and 94 legs. How many of each? Reason step by step.'
        )

        expect(response.content).to include('23').and include('12')
        expect(response.thinking&.text).to be_present
        expect(response.thinking&.signature).to be_present
      end
    end
  end

  context 'with extended thinking', :live do
    question = <<~QUESTION.strip
      If a magic mirror shows your future self, but only if you ask a question it cannot answer truthfully, what question do you ask to see your future, and what would the mirror reveal about the answer it gives?
    QUESTION

    def thinking_config_for(provider)
      case provider
      when :anthropic, :bedrock
        { budget: 1024 }
      when :gemini, :zai
        { effort: :low }
      when :hetzner, :mistral
        { effort: :high }
      when :gpustack, :ollama
        nil
      else
        { effort: :medium }
      end
    end

    def chat_with_thinking(model:, provider:)
      chat = RubyLLM.chat(model: model, provider: provider)
      config = thinking_config_for(provider)
      config ? chat.with_thinking(**config) : chat
    end

    def expect_response_payload(response)
      expect(response.content.presence || response.thinking&.text).to be_present
    end

    each_model(THINKING_MODELS) do |provider, model|
      it "#{provider}/#{model} returns thinking when available" do
        chat = chat_with_thinking(model: model, provider: provider)
        prompt = provider == :gpustack ? 'What is 5 + 3? Think briefly before answering.' : question

        response = chat.ask(prompt)

        expect_response_payload(response)
        if provider.in?(%i[openai azure])
          expect(response.tokens.thinking).to be_present
        else
          expect(response.thinking).to be_present
        end
      end

      it "#{provider}/#{model} streams thinking content when available" do
        chat = chat_with_thinking(model: model, provider: provider)
        prompt = provider == :gpustack ? 'What is 5 + 3? Think briefly before answering.' : question

        chunks = []
        response = chat.ask(prompt) do |chunk|
          chunks << chunk
        end

        expect_response_payload(response)
        expect(chunks).not_to be_empty
        expect(chunks.any?(&:thinking)).to be true if response.thinking
      end

      it "#{provider}/#{model} preserves thinking signatures between turns when provided" do
        chat = chat_with_thinking(model: model, provider: provider)

        first = chat.ask('What is 5 + 3?')
        signature = first.thinking&.signature

        second = chat.ask('Now multiply that by 2')
        expect_response_payload(second)

        if signature
          expect(second.thinking&.signature).to be_present

          if %i[anthropic bedrock gemini vertexai].include?(provider)
            stored_signatures = chat.messages.filter_map { |msg| msg.thinking&.signature }
            expect(stored_signatures).to include(signature)
          end
        end
      end
    end
  end

  describe 'Mistral hybrid reasoning', :live do
    let(:chat) { RubyLLM.chat(model: model_for(:mistral), provider: :mistral).with_thinking(effort: :high) }

    it 'separates thinking from final content' do
      response = chat.ask('What is 12 * 12? Answer with just the number.')

      expect(response.thinking&.text).to be_present
      expect(response.content).to be_present
      expect(response.content).not_to include(response.thinking.text)
    end

    it 'replays thinking chunks across turns' do
      chat.ask('What is 12 * 12? Answer with just the number.')

      response = chat.ask('Now add 10 to that. Answer with just the number.')

      expect(response.content).to be_present
      expect(response.thinking&.text).to be_present
    end

    it 'streams thinking separately from content' do
      thinking_parts = []
      content_parts = []

      response = chat.ask('What is 12 * 12? Answer with just the number.') do |chunk|
        thinking_parts << chunk.thinking.text if chunk.thinking&.text
        content_parts << chunk.content if chunk.content.present?
      end

      expect(thinking_parts.join).to eq(response.thinking&.text)
      expect(content_parts.join).to eq(response.content)
      expect(response.content).to be_present
    end
  end

  describe 'DeepSeek thinking control', :live do
    it 'disables thinking for effort none' do
      chat = RubyLLM.chat(model: model_for(:deepseek), provider: :deepseek).with_thinking(effort: :none)

      response = chat.ask('What is 2 + 2? Answer with just the number.')

      expect(response.content).to be_present
      expect(response.thinking).to be_nil
    end

    it 'returns reasoning content for effort high' do
      chat = RubyLLM.chat(model: model_for(:deepseek), provider: :deepseek).with_thinking(effort: :high)

      response = chat.ask('What is 2 + 2? Answer with just the number.')

      expect(response.content).to be_present
      expect(response.thinking&.text).to be_present
    end
  end

  describe 'Bedrock Nova 2 reasoning' do
    it 'renders reasoningConfig with the effort level' do
      payload = RubyLLM.chat(model: model_for(:bedrock), provider: :bedrock)
                       .with_thinking(effort: :medium)
                       .render

      expect(payload[:additionalModelRequestFields]).to eq(
        { reasoningConfig: { type: 'enabled', maxReasoningEffort: 'medium' } }
      )
    end

    it 'refuses a token budget instead of dropping it' do
      chat = RubyLLM.chat(model: model_for(:bedrock), provider: :bedrock).with_thinking(budget: 2048)

      expect { chat.render }.to raise_error(ArgumentError, /takes a reasoning effort, not a token budget/)
    end

    it 'keeps the Claude budget shape for Claude models' do
      payload = RubyLLM.chat(model: model_for(:bedrock, :thinking), provider: :bedrock, protocol: :converse)
                       .with_thinking(budget: 2048)
                       .render

      expect(payload[:additionalModelRequestFields]).to eq(
        { reasoning_config: { type: 'enabled', budget_tokens: 2048 } }
      )
    end

    it 'returns reasoning content blocks', :live do
      chat = RubyLLM.chat(model: model_for(:bedrock), provider: :bedrock).with_thinking(effort: :low)

      response = chat.ask('What is 15 * 23? Answer with just the number.')

      expect(response.content).to include('345')
      expect(response.thinking).to be_present
    end
  end

  describe 'OpenRouter reasoning_details round-trip' do
    class ReasoningWeather < RubyLLM::Tool # rubocop:disable Lint/ConstantDefinitionInBlock,RSpec/LeakyConstantDeclaration
      description 'Gets current weather for a city'
      parameter :city, description: 'City name (e.g., Berlin)'

      def execute(city:)
        "Current weather in #{city}: 15°C, cloudy"
      end
    end

    let(:chat) do
      RubyLLM.chat(model: model_for(:openrouter), provider: :openrouter)
             .with_thinking(budget: 2000)
             .with_tools(ReasoningWeather)
    end

    it 'renders stored reasoning_details verbatim' do
      details = [
        { 'type' => 'reasoning.text', 'text' => 'Thinking about it.', 'signature' => 'sig',
          'format' => 'anthropic-claude-v1', 'index' => 0 }
      ]
      chat = RubyLLM.chat(model: model_for(:openrouter), provider: :openrouter)
      chat.add_message(role: :user, content: 'Hi')
      chat.add_message(RubyLLM::Message.new(role: :assistant, content: 'Hello!', raw_reasoning: details))

      payload = chat.render

      expect(payload[:messages].last[:reasoning_details]).to eq(details)
    end

    it 'replays reasoning_details across tool calls and turns', :live do
      response = chat.ask('What is the weather in Berlin? Use the reasoning_weather tool.')

      expect(response.content).to be_present
      tool_call_message = chat.messages.find(&:tool_call?)
      expect(tool_call_message.raw_reasoning).to be_present
      expect(tool_call_message.raw_reasoning.first).to include('format', 'signature')

      second = chat.ask('Should I bring an umbrella? Answer briefly.')
      expect(second.content).to be_present
    end

    it 'accumulates reasoning_details while streaming tool calls', :live do
      response = chat.ask('What is the weather in Berlin? Use the reasoning_weather tool.') { |_chunk| } # rubocop:disable Lint/EmptyBlock

      expect(response.content).to be_present
      tool_call_message = chat.messages.find(&:tool_call?)
      expect(tool_call_message.raw_reasoning).to be_present
      expect(tool_call_message.raw_reasoning.any? { |detail| detail['signature'] }).to be true
    end
  end

  describe 'Gemini token accounting', :live do
    it 'correctly sums candidatesTokenCount and thoughtsTokenCount' do
      chat = RubyLLM.chat(model: model_for(:gemini), provider: :gemini)
      response = chat.ask('What is 2+2? Think step by step.')

      raw_body = response.raw.body
      candidates_tokens = raw_body.dig('usageMetadata', 'candidatesTokenCount') || 0
      thoughts_tokens = raw_body.dig('usageMetadata', 'thoughtsTokenCount') || 0

      expect(response.tokens.output).to eq(candidates_tokens + thoughts_tokens)
    end
  end
end
