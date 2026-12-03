# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  def answer
    RubyLLM::Message.new(role: :assistant, content: 'done', input_tokens: 1, output_tokens: 1)
  end

  def unsupported(parameter)
    RubyLLM::UnsupportedParameterError.new("Unsupported parameter: #{parameter}", parameter:)
  end

  describe 'UnsupportedParameterError from OpenAI, with bodies it returned' do
    def openai_error(message, param, code)
      { error: { message:, type: 'invalid_request_error', param:, code: } }
    end

    {
      chat_completions: {
        url: 'https://api.openai.com/v1/chat/completions',
        rejected: [
          ["Unsupported value: 'temperature' does not support 0.5 with this model. Only the default (1) value is " \
           'supported.', 'temperature', 'unsupported_value', :temperature],
          ["Unsupported parameter: 'top_p' is not supported with this model.", 'top_p', 'unsupported_parameter',
           'top_p'],
          ["Unsupported value: 'reasoning_effort' does not support 'xhigh' with this model. Supported values are: " \
           "'minimal', 'low', 'medium', and 'high'.", 'reasoning_effort', 'unsupported_value', :thinking],
          ["Unknown parameter: 'not_a_parameter'.", 'not_a_parameter', 'unknown_parameter', 'not_a_parameter']
        ]
      },
      responses: {
        url: 'https://api.openai.com/v1/responses',
        rejected: [
          ["Unsupported parameter: 'temperature' is not supported with this model.", 'temperature', nil, :temperature],
          ["Unsupported parameter: 'top_p' is not supported with this model.", 'top_p', nil, 'top_p'],
          ['logprobs are not supported with reasoning models.', 'top_logprobs', 'unsupported_parameter',
           'top_logprobs'],
          ["Unsupported value: 'xhigh' is not supported with the 'gpt-5-nano' model. Supported values are: " \
           "'minimal', 'low', 'medium', and 'high'.", 'reasoning.effort', 'unsupported_value', :thinking],
          ["Unknown parameter: 'stop'.", 'stop', 'unknown_parameter', 'stop']
        ]
      }
    }.each do |protocol, wire|
      context "with #{protocol}" do
        let(:chat) { RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol:) }

        wire[:rejected].each do |message, param, code, parameter|
          it "raises with #{parameter.inspect} for #{param} (code #{code.inspect})" do
            stub_request(:post, wire[:url]).to_return_json(status: 400, body: openai_error(message, param, code))

            expect { chat.ask('Hi') }.to raise_error(RubyLLM::UnsupportedParameterError) { |error|
              expect(error.parameter).to eq(parameter)
              expect(error).to be_a(RubyLLM::BadRequestError)
            }
          end
        end

        it 'raises a plain BadRequestError for other invalid requests' do
          stub_request(:post, wire[:url]).to_return_json(
            status: 400, body: openai_error('Invalid value.', 'messages', 'invalid_value')
          )

          expect { chat.ask('Hi') }.to raise_error(RubyLLM::BadRequestError) { |error|
            expect(error).not_to be_a(RubyLLM::UnsupportedParameterError)
          }
        end

        it 'raises a plain BadRequestError for an error with a parameter, no code, and other words' do
          stub_request(:post, wire[:url]).to_return_json(
            status: 400, body: openai_error('Temperature is out of range.', 'temperature', nil)
          )

          expect { chat.ask('Hi') }.to raise_error(RubyLLM::BadRequestError) { |error|
            expect(error).not_to be_a(RubyLLM::UnsupportedParameterError)
          }
        end
      end
    end

    it 'retries the Responses API without the temperature it rejected' do
      url = 'https://api.openai.com/v1/responses'
      answer = { id: 'resp_1', status: 'completed', model: model_for(:openai),
                 output: [{ type: 'message', role: 'assistant',
                            content: [{ type: 'output_text', text: 'done' }] }],
                 usage: { input_tokens: 1, output_tokens: 1 } }
      stub_request(:post, url).with(body: hash_including('temperature' => 0.2)).to_return_json(
        status: 400,
        body: openai_error("Unsupported parameter: 'temperature' is not supported with this model.", 'temperature', nil)
      )
      stub_request(:post, url).with { |request| !JSON.parse(request.body).key?('temperature') }
                              .to_return_json(body: answer)
      chat = RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol: :responses)
                    .with_temperature(0.2).with_fallbacks(drop_unsupported: true)

      expect(chat.ask('Hi').content).to eq('done')
    end

    it 'retries the Responses API without only the reasoning effort it rejected' do
      url = 'https://api.openai.com/v1/responses'
      answer = { id: 'resp_1', status: 'completed', model: model_for(:openai),
                 output: [{ type: 'message', role: 'assistant',
                            content: [{ type: 'output_text', text: 'done' }] }],
                 usage: { input_tokens: 1, output_tokens: 1 } }
      requests = []
      stub_request(:post, url).to_return do |request|
        body = JSON.parse(request.body)
        requests << body
        next { status: 200, headers: { 'Content-Type' => 'application/json' }, body: answer.to_json } unless
          body.dig('reasoning', 'effort')

        { status: 400, headers: { 'Content-Type' => 'application/json' },
          body: openai_error("Unsupported value: 'xhigh' is not supported with this model.", 'reasoning.effort',
                             'unsupported_value').to_json }
      end
      chat = RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol: :responses)
                    .with_provider_options(reasoning: { effort: 'xhigh', summary: 'auto' })
                    .with_fallbacks(drop_unsupported: true)

      expect(chat.ask('Hi').content).to eq('done')
      expect(requests.last['reasoning']).to eq('summary' => 'auto')
    end

    it 'retries Chat Completions without a reasoning effort set as a provider option' do
      url = 'https://api.openai.com/v1/chat/completions'
      answer = { id: 'chatcmpl-1', model: model_for(:openai), usage: { prompt_tokens: 1, completion_tokens: 1 },
                 choices: [{ index: 0, message: { role: 'assistant', content: 'done' }, finish_reason: 'stop' }] }
      stub_request(:post, url).with(body: hash_including('reasoning_effort' => 'xhigh')).to_return_json(
        status: 400, body: openai_error("Unsupported value: 'reasoning_effort' does not support 'xhigh' with this " \
                                        'model.', 'reasoning_effort', 'unsupported_value')
      )
      stub_request(:post, url).with { |request| !JSON.parse(request.body).key?('reasoning_effort') }
                              .to_return_json(body: answer)
      chat = RubyLLM.chat(model: model_for(:openai), provider: :openai, protocol: :chat_completions)
                    .with_provider_options(reasoning_effort: 'xhigh').with_fallbacks(drop_unsupported: true)

      expect(chat.ask('Hi').content).to eq('done')
      expect(chat.provider_options).to eq(reasoning_effort: 'xhigh')
    end
  end

  describe 'UnsupportedParameterError from Anthropic, with bodies it returned' do
    def url = 'https://api.anthropic.com/v1/messages'

    def anthropic_error(message)
      { status: 400, headers: { 'Content-Type' => 'application/json' },
        body: { type: 'error', error: { type: 'invalid_request_error', message: } }.to_json }
    end

    def anthropic_answer
      { status: 200, headers: { 'Content-Type' => 'application/json' },
        body: { id: 'msg_1', type: 'message', role: 'assistant', model: model_for(:anthropic),
                content: [{ type: 'text', text: 'done' }], stop_reason: 'end_turn',
                usage: { input_tokens: 1, output_tokens: 1 } }.to_json }
    end

    let(:chat) { RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic) }

    {
      "service_tier: Input should be 'auto' or 'standard_only'" => 'service_tier',
      'top_k: Input should be greater than or equal to 0' => 'top_k',
      'metadata.user_id: String should have at most 256 characters' => 'metadata.user_id',
      'temperature: Input should be less than or equal to 1' => :temperature,
      'thinking.budget_tokens: Input should be greater than or equal to 1024' => :thinking,
      "output_config.effort: Input should be 'low', 'medium' or 'high'" => :thinking
    }.each do |message, parameter|
      it "raises with #{parameter.inspect} for #{message.split(':').first}" do
        stub_request(:post, url).to_return(anthropic_error(message))

        expect { chat.ask('Hi') }.to raise_error(RubyLLM::UnsupportedParameterError) { |error|
          expect(error.parameter).to eq(parameter)
          expect(error.message).to eq(message)
        }
      end
    end

    [
      'messages.0.content: Field required',
      'max_tokens: 100000 > 64000, which is the maximum allowed number of output tokens for claude-haiku-4-5',
      'model: Field required',
      'system.0.text: Field required',
      'tools.0.custom.input_schema: JSON schema is invalid',
      'tool_choice.type: Field required',
      'output_config.format.schema: JSON schema is invalid',
      '`temperature` and `top_p` cannot both be specified for this model. Please use only one.',
      'Unexpected role "tool". Allowed roles are "user" or "assistant".'
    ].each do |message|
      it "raises a plain BadRequestError for #{message.split(':').first}" do
        stub_request(:post, url).to_return(anthropic_error(message))

        expect { chat.ask('Hi') }.to raise_error(RubyLLM::BadRequestError) { |error|
          expect(error).not_to be_a(RubyLLM::UnsupportedParameterError)
        }
      end
    end

    it 'retries without the provider option it rejected' do
      stub_request(:post, url).with { |request| JSON.parse(request.body).key?('service_tier') }
                              .to_return(anthropic_error("service_tier: Input should be 'auto' or 'standard_only'"))
      stub_request(:post, url).with { |request| !JSON.parse(request.body).key?('service_tier') }
                              .to_return(anthropic_answer)
      chat.with_provider_options(service_tier: 'priority').with_fallbacks(drop_unsupported: true)

      expect(chat.ask('Hi').content).to eq('done')
      expect(chat.provider_options).to eq(service_tier: 'priority')
    end

    it 'retries without the temperature it rejected' do
      stub_request(:post, url).with(body: hash_including('temperature' => 1.5))
                              .to_return(anthropic_error('temperature: Input should be less than or equal to 1'))
      stub_request(:post, url).with { |request| !JSON.parse(request.body).key?('temperature') }
                              .to_return(anthropic_answer)
      chat.with_temperature(1.5).with_fallbacks(drop_unsupported: true)

      expect(chat.ask('Hi').content).to eq('done')
    end

    def rejected_temperature = anthropic_error('temperature: Input should be less than or equal to 1')

    def reply_to_temperature(requests, rejected:)
      stub_request(:post, url).to_return do |request|
        body = JSON.parse(request.body)
        requests << body
        rejected.call(body) ? rejected_temperature : anthropic_answer
      end
    end

    it 'retries without a temperature set as a provider option' do
      requests = []
      reply_to_temperature(requests, rejected: ->(body) { body.key?('temperature') })
      chat.with_provider_options(temperature: 1.5).with_fallbacks(drop_unsupported: true)

      expect(chat.ask('Hi').content).to eq('done')
      expect(requests.map { |body| body['temperature'] }).to eq([1.5, nil])
      expect(chat.provider_options).to eq(temperature: 1.5)
    end

    it 'retries without both the temperature setting and the provider option' do
      requests = []
      reply_to_temperature(requests, rejected: ->(body) { body.key?('temperature') })
      chat.with_temperature(0.5).with_provider_options(temperature: 1.5).with_fallbacks(drop_unsupported: true)

      expect(chat.ask('Hi').content).to eq('done')
      expect(requests.size).to eq(2)
      expect(requests.last).not_to have_key('temperature')
      expect([chat.temperature, chat.provider_options]).to eq([0.5, { temperature: 1.5 }])
    end

    it 'retries without only the metadata entry it rejected' do
      stub_request(:post, url).with(body: hash_including('metadata' => hash_including('user_id')))
                              .to_return(anthropic_error('metadata.user_id: String should have at most 256 characters'))
      retried = stub_request(:post, url).with(body: hash_including('metadata' => { 'tag' => 'a' }))
                                        .to_return(anthropic_answer)
      chat.with_provider_options(metadata: { user_id: 'u' * 300, tag: 'a' }).with_fallbacks(drop_unsupported: true)

      expect(chat.ask('Hi').content).to eq('done')
      expect(retried).to have_been_requested
    end

    it 'retries without effort set as a provider option' do
      stub_request(:post, url).with { |request| JSON.parse(request.body).key?('output_config') }
                              .to_return(anthropic_error("output_config.effort: Input should be 'low' or 'high'"))
      stub_request(:post, url).with { |request| !JSON.parse(request.body).key?('output_config') }
                              .to_return(anthropic_answer)
      chat.with_provider_options(output_config: { effort: 'max' }).with_fallbacks(drop_unsupported: true)

      expect(chat.ask('Hi').content).to eq('done')
    end

    it 'raises when the request is rejected again without the provider option' do
      requests = []
      reply_to_temperature(requests, rejected: ->(_body) { true })
      chat.with_provider_options(temperature: 1.5).with_fallbacks(drop_unsupported: true)

      expect { chat.ask('Hi') }.to raise_error(RubyLLM::UnsupportedParameterError)
      expect(requests.size).to eq(2)
      expect(chat.provider_options).to eq(temperature: 1.5)
    end

    it 'reports the same messages from Claude on Bedrock' do
      context = RubyLLM.context do |config|
        config.bedrock_api_key = 'key'
        config.bedrock_secret_key = 'secret'
        config.bedrock_region = 'eu-central-1'
        config.max_retries = 0
      end
      model = 'eu.anthropic.claude-haiku-4-5-20251001-v1:0'
      stub_request(:post, "https://bedrock-runtime.eu-central-1.amazonaws.com/model/#{model}/invoke")
        .to_return(status: 400, headers: { 'Content-Type' => 'application/json',
                                           'X-Amzn-ErrorType' => 'ValidationException' },
                   body: { message: 'temperature: Input should be less than or equal to 1' }.to_json)
      bedrock = context.chat(model:, provider: :bedrock, assume_model_exists: true)

      expect { bedrock.ask('Hi') }.to raise_error(RubyLLM::UnsupportedParameterError) { |error|
        expect(error.parameter).to eq(:temperature)
      }
    end
  end

  describe 'with_fallbacks(drop_unsupported: true)' do
    let(:chat) { described_class.new(model: model_for(:openai)) }
    let(:sent) { [] }

    def respond_with(*outcomes)
      allow(chat.provider).to receive(:complete) do |_messages, **options|
        sent << options
        outcome = outcomes.shift
        outcome.is_a?(Exception) ? raise(outcome) : outcome
      end
    end

    it 'retries the same model once without the parameter, and reports it through after_fallback' do
      fallbacks = []
      chat.with_temperature(0.2).with_fallbacks(drop_unsupported: true).after_fallback { |f| fallbacks << f }
      respond_with(unsupported(:temperature), answer)

      expect(chat.ask('Hi').content).to eq('done')

      expect(sent.map { |options| options[:temperature] }).to eq([0.2, nil])
      expect(fallbacks.size).to eq(1)
      expect(fallbacks.first.dropped_parameter).to eq(:temperature)
      expect(fallbacks.first.to).to eq(fallbacks.first.from)
      expect(fallbacks.first).to be_succeeded
      expect(chat.temperature).to eq(0.2)
    end

    it 'drops thinking, the output cap, and citations' do
      chat.with_thinking(effort: :high).with_max_output_tokens(100).with_citations
          .with_fallbacks(drop_unsupported: true)
      respond_with(unsupported(:thinking), answer, unsupported(:max_output_tokens), answer,
                   unsupported(:citations), answer)

      3.times { chat.ask('Hi') }

      expect(sent[1][:thinking]).to be_nil
      expect(sent[3][:max_output_tokens]).to be_nil
      expect(sent[5][:citations]).to be(false)
      expect(chat.thinking).to be_truthy
      expect(chat.max_output_tokens).to eq(100)
    end

    it 'drops a provider option the provider names' do
      chat.with_provider_options(top_p: 0.5, seed: 1).with_fallbacks(drop_unsupported: true)
      respond_with(unsupported('top_p'), answer)

      chat.ask('Hi')

      expect(sent.last[:provider_options]).to eq(seed: 1)
      expect(chat.provider_options).to eq(top_p: 0.5, seed: 1)
    end

    def unsupported_field(parameter, field)
      unsupported(parameter).tap { |error| error.request_field = field }
    end

    it 'drops only the nested provider option the provider names' do
      chat.with_provider_options(metadata: { user_id: 'u1', tag: 'a' }).with_fallbacks(drop_unsupported: true)
      respond_with(unsupported_field('metadata', 'metadata.user_id'), answer)

      chat.ask('Hi')

      expect(sent.last[:provider_options]).to eq(metadata: { tag: 'a' })
      expect(chat.provider_options).to eq(metadata: { user_id: 'u1', tag: 'a' })
    end

    it 'drops a nested provider option that holds nil' do
      chat.with_provider_options(metadata: { user_id: nil, tag: 'a' }).with_fallbacks(drop_unsupported: true)
      respond_with(unsupported_field('metadata', 'metadata.user_id'), answer)

      chat.ask('Hi')

      expect(sent.last[:provider_options]).to eq(metadata: { tag: 'a' })
      expect(chat.provider_options).to eq(metadata: { user_id: nil, tag: 'a' })
    end

    it 'drops the whole provider option when nothing is left in it' do
      chat.with_provider_options(metadata: { user_id: 'u1' }, seed: 1).with_fallbacks(drop_unsupported: true)
      respond_with(unsupported_field('metadata', 'metadata.user_id'), answer)

      chat.ask('Hi')

      expect(sent.last[:provider_options]).to eq(seed: 1)
    end

    it 'drops the whole provider option when the path goes through a list' do
      chat.with_provider_options(stop: ['END'], seed: 1).with_fallbacks(drop_unsupported: true)
      respond_with(unsupported_field('stop', 'stop.0'), answer)

      chat.ask('Hi')

      expect(sent.last[:provider_options]).to eq(seed: 1)
    end

    it 'keeps a provider option that does not hold the rejected nested key' do
      chat.with_provider_options(metadata: { tag: 'a' }).with_fallbacks(drop_unsupported: true)
      respond_with(unsupported_field('metadata', 'metadata.user_id'), answer)

      expect { chat.ask('Hi') }.to raise_error(RubyLLM::UnsupportedParameterError)
      expect(sent.size).to eq(1)
    end

    it 'drops each parameter the model rejects in turn, and puts every one back' do
      chat.with_temperature(0.2).with_max_output_tokens(100).with_provider_options(top_p: 0.5, seed: 1)
          .with_fallbacks(drop_unsupported: true)
      respond_with(unsupported(:temperature), unsupported(:max_output_tokens), unsupported('top_p'),
                   unsupported('seed'), answer)

      expect(chat.ask('Hi').content).to eq('done')

      expect(sent.map { |options| options.values_at(:temperature, :max_output_tokens) })
        .to eq([[0.2, 100], [nil, 100], [nil, nil], [nil, nil], [nil, nil]])
      expect(sent.map { |options| options[:provider_options] })
        .to eq([{ top_p: 0.5, seed: 1 }, { top_p: 0.5, seed: 1 }, { top_p: 0.5, seed: 1 }, { seed: 1 }, {}])
      expect([chat.temperature, chat.max_output_tokens, chat.provider_options])
        .to eq([0.2, 100, { top_p: 0.5, seed: 1 }])
    end

    it 'raises when the model rejects a parameter it already left out' do
      chat.with_temperature(0.2).with_fallbacks(drop_unsupported: true)
      respond_with(unsupported(:temperature), unsupported(:temperature), answer)

      expect { chat.ask('Hi') }.to raise_error(RubyLLM::UnsupportedParameterError)
      expect(sent.size).to eq(2)
      expect(chat.temperature).to eq(0.2)
    end

    it 'takes the option from an Agent macro, without fallback models' do
      agent = Class.new(RubyLLM::Agent) do
        temperature 0.2
        fallbacks drop_unsupported: true
      end.new
      outcomes = [unsupported(:temperature), answer]
      allow(agent.chat.provider).to receive(:complete) do |_messages, **options|
        sent << options
        outcome = outcomes.shift
        outcome.is_a?(Exception) ? raise(outcome) : outcome
      end

      expect(agent.ask('Hi').content).to eq('done')
      expect(sent.map { |options| options[:temperature] }).to eq([0.2, nil])
    end

    it 'raises without the option, so nothing is dropped silently' do
      chat.with_temperature(0.2)
      respond_with(unsupported(:temperature), answer)

      expect { chat.ask('Hi') }.to raise_error(RubyLLM::UnsupportedParameterError)
      expect(sent.size).to eq(1)
    end

    it 'raises when the parameter is nothing the chat set' do
      chat.with_fallbacks(drop_unsupported: true)
      respond_with(unsupported('logprobs'), answer)

      expect { chat.ask('Hi') }.to raise_error(RubyLLM::UnsupportedParameterError)
      expect(sent.size).to eq(1)
    end
  end

  describe 'with_fallbacks(*models, drop_unsupported: true)' do
    def url = 'https://api.openai.com/v1/chat/completions'
    def primary = model_for(:openai)
    def second = model_for(:openai, :alternate_chat)
    def third = model_for(:openai, :temperature)

    let(:requests) { [] }
    let(:fallbacks) { [] }
    let(:chat) do
      RubyLLM.chat(model: primary, provider: :openai, protocol: :chat_completions)
             .with_temperature(0.2)
             .with_fallbacks(second, third, drop_unsupported: true)
             .before_fallback { |fallback| fallbacks << fallback }
    end

    def rejected_temperature
      { status: 400, headers: { 'Content-Type' => 'application/json' },
        body: { error: { message: "Unsupported value: 'temperature' does not support 0.2 with this model.",
                         type: 'invalid_request_error', param: 'temperature', code: 'unsupported_value' } }.to_json }
    end

    def overloaded
      { status: 503, headers: { 'Content-Type' => 'application/json' },
        body: { error: { message: 'The server is overloaded.', type: 'server_error' } }.to_json }
    end

    def completion(model, message, stream:)
      body = { id: 'chatcmpl-1', model:, usage: { prompt_tokens: 3, completion_tokens: 2, total_tokens: 5 },
               choices: [{ index: 0, (stream ? :delta : :message) => message,
                           finish_reason: message[:tool_calls] ? 'tool_calls' : 'stop' }] }
      return { status: 200, headers: { 'Content-Type' => 'application/json' }, body: body.to_json } unless stream

      { status: 200, headers: { 'Content-Type' => 'text/event-stream' },
        body: "data: #{body.to_json}\n\ndata: [DONE]\n\n" }
    end

    def reply_with(*outcomes)
      stub_request(:post, url).to_return do |request|
        body = JSON.parse(request.body)
        requests << body
        outcome = outcomes.shift
        next send(outcome) if outcome.is_a?(Symbol)

        completion(body['model'], outcome, stream: body['stream'] == true)
      end
    end

    def sent
      requests.map { |body| [body['model'], body['temperature']] }
    end

    def done = { role: 'assistant', content: 'done' }

    it 'tries each model as written, then without what it rejected, before the next model' do
      reply_with(:rejected_temperature, :overloaded, :rejected_temperature, :overloaded,
                 :rejected_temperature, done)

      reply = chat.ask('Hi')

      expect(reply.content).to eq('done')
      expect(sent).to eq([[primary, 0.2], [primary, nil], [second, 0.2], [second, nil], [third, 0.2], [third, nil]])
      expect(fallbacks.map { |fallback| [fallback.from.id, fallback.to.id, fallback.dropped_parameter] }).to eq(
        [[primary, primary, :temperature], [primary, second, nil], [second, second, :temperature],
         [second, third, nil], [third, third, :temperature]]
      )
      expect(fallbacks.map(&:id)).to eq([primary, second, second, third, third])
      expect(fallbacks.map(&:attempt)).to eq([1, 2, 3, 4, 5])
      expect([reply.model, chat.model.id, chat.temperature]).to eq([third, primary, 0.2])
    end

    it 'records usage for every attempt, with the model each one ran on' do
      reply_with(:rejected_temperature, :overloaded, :rejected_temperature, done)

      reply = chat.ask('Hi')

      expect(reply.ruby_llm_usage_entries.map { |entry| [entry.model, entry.status] }).to eq(
        [[primary, :failed], [primary, :failed], [second, :failed], [second, :succeeded]]
      )
      expect(chat.usage_entries).to eq(reply.ruby_llm_usage_entries)
      expect(reply.tokens).to have_attributes(input: 3, output: 2)
      expect(reply.cost.total).to be_positive
      expect(reply.cost.total).to eq(reply.ruby_llm_usage_entries.last.cost.total)
    end

    it 'reports every attempt as a chat event with the model and settings it sent' do
      events = []
      instrumenter = Object.new
      instrumenter.define_singleton_method(:instrument) do |name, payload, &block|
        block&.call
      ensure
        events << payload.dup if name == 'chat.ruby_llm'
      end
      previous = RubyLLM.config.instrumenter
      RubyLLM.config.instrumenter = instrumenter
      reply_with(:rejected_temperature, :overloaded, done)

      chat.ask('Hi')

      expect(events.map { |event| event.values_at(:model, :temperature) })
        .to eq([[primary, 0.2], [primary, nil], [second, 0.2]])
    ensure
      RubyLLM.config.instrumenter = previous
    end

    it 'does the same while streaming' do
      reply_with(:rejected_temperature, :overloaded, :rejected_temperature, done)
      chunks = []

      reply = chat.ask('Hi') { |chunk| chunks << chunk.content }

      expect(reply.content).to eq('done')
      expect(chunks.compact.join).to eq('done')
      expect(sent).to eq([[primary, 0.2], [primary, nil], [second, 0.2], [second, nil]])
      expect(fallbacks).to all(be_streaming)
      expect(fallbacks.map(&:chunks_yielded?)).to all(be(false))
    end

    it 'starts every round of a tool loop from the request as written' do
      tool = Class.new(RubyLLM::Tool) do
        description 'Says hello'
        def name = 'greet'
        def execute = 'hello'
      end
      tool_call = { role: 'assistant', content: nil,
                    tool_calls: [{ id: 'call_1', type: 'function', function: { name: 'greet', arguments: '{}' } }] }
      reply_with(:rejected_temperature, tool_call, :rejected_temperature, :overloaded, done)

      reply = chat.with_tools(tool).ask('Hi')

      expect(reply.content).to eq('done')
      expect(sent).to eq([[primary, 0.2], [primary, nil], [primary, 0.2], [primary, nil], [second, 0.2]])
      expect(chat.messages.map(&:role)).to eq(%i[user assistant tool assistant])
    end

    it 'leaves a parameter the next model takes in its request' do
      reply_with(:rejected_temperature, :overloaded, done)

      chat.ask('Hi')

      expect(sent).to eq([[primary, 0.2], [primary, nil], [second, 0.2]])
      expect(fallbacks.last).to have_attributes(dropped_parameter: nil, error: be_a(RubyLLM::ServiceUnavailableError))
    end
  end
end
