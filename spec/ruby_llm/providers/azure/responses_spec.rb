# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::Azure::Responses do
  def provider_for(api_base, protocol: nil)
    config = RubyLLM::Configuration.new.tap do |c|
      c.azure_api_base = api_base
      c.azure_api_key = 'azure-key'
      c.azure_protocol = protocol
    end

    RubyLLM::Providers::Azure.new(config)
  end

  describe '#completion_url' do
    it 'posts to the openai/v1 responses endpoint from a resource base' do
      protocol = described_class.new(provider_for('https://res.services.ai.azure.com'))

      expect(protocol.completion_url).to eq('https://res.services.ai.azure.com/openai/v1/responses')
    end

    it 'reuses an openai/v1 base as-is' do
      protocol = described_class.new(provider_for('https://res.openai.azure.com/openai/v1'))

      expect(protocol.completion_url).to eq('https://res.openai.azure.com/openai/v1/responses')
    end

    it 'derives the openai/v1 base from a deployment base' do
      protocol = described_class.new(provider_for('https://res.openai.azure.com/openai/deployments/gpt'))

      expect(protocol.completion_url).to eq('https://res.openai.azure.com/openai/v1/responses')
    end
  end

  describe '#render' do
    it 'keeps Foundry actions for inspection but leaves them out of the next Azure request' do
      model = instance_double(RubyLLM::Model, id: 'my-deployment')
      protocol = described_class.new(provider_for('https://res.services.ai.azure.com'), model)
      search = { 'type' => 'tool_search_call', 'id' => 'search_1' }
      tools = { 'type' => 'tool_search_output', 'id' => 'tools_1', 'tools' => [] }
      action = { 'type' => 'remote_function_call', 'name' => 'lookup', 'arguments' => '{}' }
      result = { 'type' => 'remote_function_call_output', 'output' => 'Done' }
      text = { 'type' => 'message', 'role' => 'assistant',
               'content' => [{ 'type' => 'output_text', 'text' => 'Done' }] }
      output = [search, tools, action, result, text].freeze
      message = protocol.send(:parse_completion_body, { 'model' => 'my-deployment', 'output' => output }, raw: nil)
      follow_up = RubyLLM::Message.new(role: :user, content: 'What did you find?')

      provider_tools = RubyLLM::Tools::ProviderTools.normalize([{ type: 'tool_search' }], {})
      payload = protocol.render([message, follow_up], tools: {}, temperature: nil, provider_tools:)

      expect(payload[:input]).to eq([search, tools, text, { role: 'user', content: 'What did you find?' }])
      expect(message.raw_content).to eq(output)
      expect(message.server_tool_calls.map(&:type)).to eq(output.first(4).map { |item| item['type'] })
    end

    it 'sends the deployment name in the model field' do
      model = instance_double(RubyLLM::Model, id: 'my-deployment')
      protocol = described_class.new(provider_for('https://res.services.ai.azure.com'), model)

      payload = protocol.render(
        [RubyLLM::Message.new(role: :user, content: 'Hello')], tools: {}, temperature: nil
      )

      expect(payload[:model]).to eq('my-deployment')
      expect(payload[:input]).to eq([{ role: 'user', content: 'Hello' }])
    end

    it 'runs stateless without asking for the encrypted reasoning Azure returns anyway' do
      model = instance_double(RubyLLM::Model, id: 'my-deployment')
      protocol = described_class.new(provider_for('https://res.services.ai.azure.com'), model)

      payload = protocol.render([RubyLLM::Message.new(role: :user, content: 'Hello')], tools: {}, temperature: nil)

      expect(payload[:store]).to be(false)
      expect(payload).not_to have_key(:include)
    end
  end

  describe 'web search' do
    it 'renders web search with domain filters' do
      model = instance_double(RubyLLM::Model, id: 'my-deployment')
      protocol = described_class.new(provider_for('https://res.services.ai.azure.com'), model)
      provider_tools = RubyLLM::Tools::ProviderTools.normalize(
        [], web_search: { filters: { allowed_domains: ['ruby-lang.org'] } }
      )

      payload = protocol.render(
        [RubyLLM::Message.new(role: :user, content: 'Find the Ruby release notes')],
        tools: {}, temperature: nil, provider_tools:
      )

      expect(payload[:tools]).to eq([{ type: 'web_search', filters: { allowed_domains: ['ruby-lang.org'] } }])
    end

    it 'keeps search actions and citations in the response' do
      protocol = described_class.new(provider_for('https://res.services.ai.azure.com'))
      search = {
        'type' => 'web_search_call', 'id' => 'search_1', 'status' => 'completed',
        'action' => { 'type' => 'search', 'query' => 'Ruby release notes' }
      }
      output = [search, {
        'type' => 'message', 'role' => 'assistant',
        'content' => [{
          'type' => 'output_text', 'text' => 'Ruby release notes',
          'annotations' => [{
            'type' => 'url_citation', 'url' => 'https://www.ruby-lang.org/en/news/',
            'title' => 'Ruby news', 'start_index' => 0, 'end_index' => 18
          }]
        }]
      }]

      message = protocol.send(:parse_completion_body, { 'model' => 'my-deployment', 'output' => output }, raw: nil)

      expect(message.content).to eq('Ruby release notes')
      expect(message.server_tool_calls.first.input).to eq(search['action'])
      expect(message.citations.first.url).to eq('https://www.ruby-lang.org/en/news/')
      expect(message.raw_content).to eq(output)
    end
  end

  describe 'protocol routing' do
    let(:provider) { provider_for('https://res.services.ai.azure.com') }

    it 'keeps chat completions as the default' do
      model = instance_double(RubyLLM::Model, id: 'grok-4-1-fast-non-reasoning')

      expect(RubyLLM::Providers::Azure.default_protocol).to eq(:chat_completions)
      expect(provider.send(:resolve_protocol, nil, model)).to eq(provider.protocols[:chat_completions])
    end

    it 'routes gpt-5.4+ and gpt-6+ deployment names to Responses' do
      %w[gpt-5.4 gpt-5.6-terra gpt-56 gpt-6-sol gpt-6-luna].each do |id|
        model = instance_double(RubyLLM::Model, id: id)

        expect(provider.send(:resolve_protocol, nil, model)).to eq(described_class)
      end
    end

    it 'honors an explicit protocol over the routing' do
      model = instance_double(RubyLLM::Model, id: 'gpt-5.6-terra')

      expect(provider.send(:resolve_protocol, :chat_completions, model)).to eq(provider.protocols[:chat_completions])
    end

    it 'honors the azure_protocol configuration option' do
      provider = provider_for('https://res.services.ai.azure.com', protocol: :responses)
      model = instance_double(RubyLLM::Model, id: 'grok-4-1-fast-non-reasoning')

      expect(provider.send(:resolve_protocol, nil, model)).to eq(described_class)
    end
  end

  describe 'a GPT-5.6 deployment', :live do
    include_context 'with configured RubyLLM'

    # rubocop:disable-next Lint/ConstantDefinitionInBlock,RSpec/LeakyConstantDeclaration
    class AzureWeather < RubyLLM::Tool
      description 'Gets current weather for a city'
      parameter :city, description: 'City name'

      def execute(city:)
        "Current weather in #{city}: 15C, wind 10 km/h"
      end
    end

    let(:chat) { RubyLLM.chat(model: 'gpt-5.6-luna', provider: :azure, assume_model_exists: true) }

    it 'routes to Responses without being asked' do
      response = chat.ask('Say OK and nothing else.')

      expect(response.content).to include('OK')
    end

    it 'calls tools, which this model generation rejects on Chat Completions' do
      response = chat.with_tools(AzureWeather).ask("What's the weather in Berlin? Use the tool.")

      expect(response.content).to include('15')
    end
  end
end
