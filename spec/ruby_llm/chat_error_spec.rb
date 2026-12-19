# frozen_string_literal: true

require 'spec_helper'

RSpec::Matchers.define :look_like_json do
  match do |actual|
    actual.strip.start_with?('{', '[')
  end

  failure_message do |actual|
    "expected '#{actual}' to look like JSON"
  end

  failure_message_when_negated do |actual|
    "expected '#{actual}' not to look like JSON"
  end
end

RSpec.describe RubyLLM::Chat, :live do
  describe 'error handling' do
    each_model(CHAT_MODELS) do |provider, model|
      context "with #{provider}/#{model}" do
        let(:chat) { RubyLLM.chat(model: model, provider: provider) }

        before do
          # Sabotage the API key after initialization
          RubyLLM::Provider.providers.each do |slug, provider_class|
            # OAuth providers have no API key to invalidate.
            next if provider_class.local? || !provider_class.configuration_options.include?(:"#{slug}_api_key")

            RubyLLM.config.public_send("#{slug}_api_key=", 'invalid-key')
          end
        end

        it 'raises appropriate auth error' do
          skip('Ollama does not require an API key') if provider == :ollama
          RubyLLM.config.gpustack_api_key = 'invalid-key' if provider == :gpustack
          skip('Vertex AI uses OAuth, not API keys') if provider == :vertexai
          expect { chat.ask('Hello') }.to raise_error do |error|
            expect(error).to be_a(RubyLLM::UnauthorizedError)
            expect(error.class.ancestors).to include(RubyLLM::Error)
            expect(error.response).to be_present
            expect(error.message).to be_present
            # Error should be human readable
            expect(error.message).not_to look_like_json
            # Should be properly capitalized readable text
            expect(error.message).to match(/^[A-Za-z]/)
          end
        end
      end
    end
  end

  describe 'real error scenarios' do
    each_model(CHAT_MODELS) do |provider, model|
      context "#{provider}/#{model}" do # rubocop:disable RSpec/ContextWording
        let(:chat) { RubyLLM.chat(model: model, provider: provider) }

        it 'handles context length exceeded errors' do
          skip('Ollama truncates conversation history to fit its context window') if provider == :ollama
          skip('xAI models do not reliably error on context length exceeded') if provider == :xai
          if provider == :gemini
            skip('Gemini checks the Tier 1 tokens-per-minute quota first, so overflowing the window answers 429')
          end
          if provider == :mistral
            skip('Mistral currently returns generic 429 rate_limited instead of deterministic context-length errors')
          end
          if provider == :azure && model == 'Kimi-K2.5'
            skip('Azure/Kimi-K2.5 context-length exceeded test is too slow for regular runs')
          end

          if provider == :gpustack
            RubyLLM.config.request_timeout = 30
            chat.with_max_output_tokens(1)
            chat.add_message(role: :user, content: 'context ' * 10_000)
          else
            # Configure Psych to allow large input (JRuby's ext provider SnakeYAML has a low limit by default)
            Psych::Parser.code_point_limit = 20_000_000 if Psych::Parser.respond_to?(:code_point_limit=)

            # Create a huge conversation (matching <MASSIVE_TEXT> in spec_helper)
            massive_text = 'a' * 1_000_000

            # Create enough copies to overflow the model's context window
            turns = { openrouter: 3, hetzner: 3, minimax: 10, meta: 10 }.fetch(provider, 5)
            turns.times do
              chat.add_message(role: :user, content: massive_text)
              chat.add_message(role: :assistant, content: massive_text)
            end
          end

          # Azure answers with a token rate limit, Ollama Cloud with a 500, and
          # Perplexity with "invalid request", none of which names the cause.
          unnamed = %i[azure ollama_cloud perplexity].include?(provider)
          error_class = unnamed ? RubyLLM::Error : RubyLLM::ContextLengthExceededError
          expect { chat.ask('Hi') }.to raise_error(error_class) do |e|
            # Basic error format checks
            expect(e.message).not_to look_like_json
            expect(e.message).to match(/^[A-Za-z]/)
          end
        end
      end
    end
  end

  describe 'responses without a completion message' do
    let(:chat) { RubyLLM.chat(model: model_for(:deepseek), provider: :deepseek) }

    it 'raises a RubyLLM::Error instead of an obscure NoMethodError' do
      stub_request(:post, 'https://api.deepseek.com/chat/completions').to_return(
        status: 200,
        body: { choices: [] }.to_json,
        headers: { 'Content-Type' => 'application/json' }
      )

      expect { chat.ask('Hello') }.to raise_error(RubyLLM::Error, 'Provider returned no completion message') do |e|
        expect(e.response).to be_present
      end
    end

    it 'surfaces the finish_reason when the provider gives one' do
      stub_request(:post, 'https://api.deepseek.com/chat/completions').to_return(
        status: 200,
        body: { choices: [{ finish_reason: 'content_filter' }] }.to_json,
        headers: { 'Content-Type' => 'application/json' }
      )

      expect { chat.ask('Hello') }.to raise_error(
        RubyLLM::Error, 'Provider returned no completion message (finish_reason: content_filter)'
      )
    end
  end

  describe '#add_message with nil' do
    it 'raises ArgumentError instead of an obscure NoMethodError' do
      chat = RubyLLM.chat

      expect { chat.add_message(nil) }.to raise_error(ArgumentError, 'Message cannot be nil')
    end
  end
end
