# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat, :live do
  def total_input_tokens(message)
    message.tokens.input.to_i + message.tokens.cache_read.to_i + message.tokens.cache_write.to_i
  end

  def expect_token_usage(message)
    expect(total_input_tokens(message)).to be_positive
    expect(message.tokens.output).to be_positive
  end

  describe 'basic chat functionality' do
    each_model(CHAT_MODELS) do |provider, model|
      it "#{provider}/#{model} can have a basic conversation" do
        chat = basic_chat(model: model, provider: provider)
        response = chat.ask("What's 2 + 2?")

        expect(response.content).to include('4')
        expect(response.role).to eq(:assistant)
        expect_token_usage(response)
      end

      it "#{provider}/#{model} returns raw responses" do
        chat = RubyLLM.chat(model: model, provider: provider)
        response = chat.ask('What is the capital of France?')
        expect(response.raw).to be_present
        expect(response.raw.headers).to be_present
        expect(response.raw.body).to be_present
        expect(response.raw.status).to be_present
        expect(response.raw.status).to eq(200)
        expect(response.raw.env.request_body).to be_nil
        expect(a_request(:post, //).with { |request| request.body.include?('What is the capital of France?') })
          .to have_been_made.at_least_once
      end

      it "#{provider}/#{model} can handle multi-turn conversations" do
        chat = basic_chat(model: model, provider: provider)

        first = chat.ask('Who is the creator of the programming language Ruby?')
        expect(first.content).to include('Matz')

        followup = chat.ask('What year did he create Ruby?')
        expect(followup.content).to include('199')
      end

      it "#{provider}/#{model} successfully uses the system prompt" do
        chat = RubyLLM.chat(model: model, provider: provider)

        # Use a distinctive and unusual instruction that wouldn't happen naturally
        chat.with_instructions 'You must include the exact phrase "XKCD7392" somewhere in your response.'

        response = chat.ask('Tell me about the weather.')
        expect(response.content).to match(/XKCD7392/i)
      end

      it "#{provider}/#{model} replaces previous system messages by default" do
        if %i[xai zai].include?(provider)
          skip 'The model may repeat prior instruction artifacts from conversation history'
        end

        chat = basic_chat(model: model, provider: provider)

        # Use a distinctive and unusual instruction that wouldn't happen naturally
        chat.with_instructions 'You must include the exact phrase "XKCD7392" somewhere in your response.'

        response = chat.ask('Tell me about the weather.')
        expect(response.content).to match(/XKCD7392/i)

        # Test ability to follow multiple instructions with another unique marker
        chat.with_instructions 'You must include the exact phrase "PURPLE-ELEPHANT-42" somewhere in your response.'

        response = chat.ask('What are some good books?')
        expect(response.content).not_to match(/XKCD7392/i)
        expect(response.content).to match(/PURPLE\p{Pd}ELEPHANT\p{Pd}42/i)
      end
    end
  end

  describe 'change model on the fly' do
    CHAT_MODELS.first(3).combination(2).each do |first, second|
      next if [first[:provider], second[:provider]] == %i[azure bedrock]

      it "between #{first[:provider]}/#{first[:model]} and #{second[:provider]}/#{second[:model]}" do
        chat = RubyLLM.chat(model: first[:model], provider: first[:provider])
        response = chat.ask('Reply with exactly: FOUR')

        expect(response.content).to match(/four/i)
        expect(response.role).to eq(:assistant)
        expect_token_usage(response)

        chat.with_model(second[:model], provider: second[:provider])
        response = chat.ask('Reply with exactly: EIGHT')

        expect(response.content).to match(/eight/i)
        expect(response.role).to eq(:assistant)
        expect_token_usage(response)
      end
    end
  end

  describe '#tokens and #cost' do
    let(:model) do
      RubyLLM::Model.new(
        id: 'priced-model',
        name: 'Priced Model',
        provider: 'openai',
        pricing: {
          text_tokens: {
            standard: {
              input_per_million: 1.0,
              output_per_million: 2.0
            }
          }
        }
      )
    end

    it 'keeps manually added messages out of the conversation totals' do
      allow(RubyLLM.models).to receive(:find).and_call_original
      allow(RubyLLM.models).to receive(:find).with('priced-model').and_return(model)

      chat = RubyLLM.chat(model: RubyLLM.config.default_model)
      chat.add_message(role: :user, content: 'Hello')
      response = chat.add_message(role: :assistant, content: 'Hi', input_tokens: 1_000, output_tokens: 2_000,
                                  model: 'priced-model')

      expect(response.tokens.to_h).to eq(input_tokens: 1_000, output_tokens: 2_000)
      expect(response.cost.total).to eq(0.005)
      expect(chat.tokens.to_h).to be_empty
      expect(chat.cost.total).to be_nil
    end

    it 'returns empty value objects before the chat has usage' do
      chat = RubyLLM.chat(model: RubyLLM.config.default_model)

      expect(chat.tokens).to be_a(RubyLLM::Tokens)
      expect(chat.tokens.to_h).to be_empty
      expect(chat.cost).to be_a(RubyLLM::Cost)
      expect(chat.cost.total).to be_nil
    end

    it 'prices a response against a given model when its own model id cannot be resolved' do
      allow(RubyLLM.models).to receive(:find).and_call_original
      allow(RubyLLM.models).to receive(:find_configured).with('priced-model', provider: nil, config: anything)
                                                        .and_return(model)
      allow(RubyLLM.models).to receive(:find).with('provider-backend-version').and_raise(RubyLLM::ModelNotFoundError)

      chat = RubyLLM.chat(model: 'priced-model')
      response = chat.add_message(role: :assistant, content: 'Hi', input_tokens: 1_000, output_tokens: 2_000,
                                  model: 'provider-backend-version')

      expect(response.cost(model: chat.model).total).to eq(0.005)
    end
  end

  describe '#tool_results' do
    it 'links added messages so a call resolves its result messages' do
      chat = RubyLLM.chat(model: RubyLLM.config.default_model)
      call = chat.add_message(
        role: :assistant,
        content: '',
        tool_calls: { 'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'weather', arguments: {}) }
      )
      result = chat.add_message(role: :tool, content: 'sunny', tool_call_id: 'call_1')

      expect(call.tool_results).to eq([result])
    end
  end

  describe '#dup' do
    let(:weather) do
      Class.new(RubyLLM::Tool) do
        def self.name = 'Weather'
        description 'Looks up weather'
        requires_approval

        def execute(**) = 'sunny'
      end
    end
    let(:search) do
      Class.new(RubyLLM::Tool) do
        def self.name = 'Search'
        description 'Searches the web'

        def execute(**) = 'found'
      end
    end
    let(:chat) do
      RubyLLM.chat(model: RubyLLM.config.default_model).with_instructions('Be terse.').with_tools(weather)
    end

    def reply(content)
      RubyLLM::Message.new(role: :assistant, content:, input_tokens: 1, output_tokens: 1)
    end

    def weather_call
      RubyLLM::Message.new(
        role: :assistant,
        content: '',
        tool_calls: { 'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'weather', arguments: {}) }
      )
    end

    it 'gives the copy its own conversation' do
      chat.add_message(role: :user, content: 'Shared question')
      branch = chat.dup
      allow(branch.provider).to receive(:complete).and_return(reply('Branch answer'))

      branch.ask('Branch question')

      expect(chat.messages.map(&:content)).to eq(['Be terse.', 'Shared question'])
      expect(branch.messages.map(&:content))
        .to eq(['Be terse.', 'Shared question', 'Branch question', 'Branch answer'])
      expect(chat.usage_entries).to be_empty
      expect(branch.usage_entries.length).to eq(1)
    end

    it 'links the copied messages to the copy' do
      call = chat.add_message(weather_call)
      branch = chat.dup

      result = branch.add_message(role: :tool, content: 'sunny', tool_call_id: 'call_1')

      expect(branch.messages.last(2).first.tool_results).to eq([result])
      expect(call.tool_results).to be_empty
    end

    it 'gives the copy its own tools and options' do
      chat.with_headers('X-Trace' => 'original').with_provider_options(metadata: { run: 'original' })
      branch = chat.dup

      branch.with_tools(search).with_tool_options(calls: :one).with_temperature(0.9).with_provider_tools(:web_search)
      branch.headers['X-Trace'] = 'branch'
      branch.provider_options[:metadata][:run] = 'branch'

      expect(chat.tools.keys).to eq([:weather])
      expect(branch.tools.keys).to eq(%i[weather search])
      expect(chat.tool_options).to eq(choice: nil, calls: nil, concurrency: nil, workers: nil, rounds: nil, cost: nil,
                                      timeout: nil)
      expect(chat.temperature).to be_nil
      expect(chat.provider_tools).to be_empty
      expect(chat.headers).to eq('X-Trace' => 'original')
      expect(chat.provider_options).to eq(metadata: { run: 'original' })
    end

    it 'keeps the callbacks registered so far and registers new ones on the copy alone' do
      seen = []
      chat.after_message { |message| seen << [:shared, message.content] }
      branch = chat.dup
      branch.after_message { |message| seen << [:branch, message.content] }
      allow(chat.provider).to receive(:complete).and_return(reply('Original answer'), reply('Branch answer'))

      chat.ask('Original question')
      expect(seen).to eq([[:shared, 'Original answer']])

      branch.ask('Branch question')
      expect(seen.last(2)).to eq([[:shared, 'Branch answer'], [:branch, 'Branch answer']])
    end

    it 'leaves a cancellation and later approvals with the chat they were given to' do
      chat.add_message(weather_call)
      chat.cancel
      branch = chat.dup

      branch.approve('call_1')

      expect(branch).not_to be_cancelled
      expect(branch.pending_questions.select(&:approval?)).to be_empty
      expect(chat.pending_questions.select(&:approval?).map(&:id)).to eq(['call_1'])
    end

    it 'connects further MCP servers to the copy alone and shares the connected ones' do
      docs = RubyLLM.mcp(url: 'https://mcp.example.com/docs', name: 'docs')
      chat.with_mcp(docs)
      branch = chat.dup

      branch.with_mcp(RubyLLM.mcp(url: 'https://mcp.example.com/issues', name: 'issues'))

      expect(chat.mcp.map(&:name)).to eq(['docs'])
      expect(branch.mcp.map(&:name)).to eq(%w[docs issues])
      expect(branch.mcp.docs).to be(docs)
    end

    it 'binds skills and code execution to the copy' do
      seen = []
      sandbox = FakeSandbox.new do |run|
        seen << Dir.children(File.join(run[:directory], 'attachments'))
        FakeSandbox.result
      end
      chat = RubyLLM.context { |config| config.sandbox = sandbox }
                    .chat(model: RubyLLM.config.default_model).with_code_execution
      branch = chat.dup
      branch.with_skills(File.expand_path('../fixtures/skills/ticket-codes', __dir__))
      branch.add_message(role: :user, content: 'Data',
                         attachments: [RubyLLM::Attachment.new(StringIO.new('1,2'), filename: 'data.csv')])

      branch.tools[:run_code].call(language: 'ruby', code: 'x')
      chat.tools[:run_code].call(language: 'ruby', code: 'x')

      expect(seen).to eq([['data.csv'], []])
      expect(branch.tools[:load_skill].call(skill: 'ticket-codes')).to be_a(String)
      expect(chat.tools).not_to have_key(:load_skill)
    end

    it 'copies with clone as well' do
      branch = chat.clone

      branch.add_message(role: :user, content: 'Branch question')

      expect(chat.messages.map(&:content)).to eq(['Be terse.'])
    end
  end
end
