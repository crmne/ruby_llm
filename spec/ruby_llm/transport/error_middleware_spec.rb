# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Transport::ErrorMiddleware do
  describe '#call' do
    it 'uses a parsed streaming error response when on_complete receives a consumed body' do
      parsed_response = Faraday::Env.from(
        status: 402,
        body: { 'error' => { 'message' => 'Your credit balance is too low' } }
      )
      completed_response = Faraday::Env.from(status: 400, body: '')
      completed_response[:streaming_error_response] = parsed_response

      app_response = instance_double(Faraday::Response)
      app = ->(_env) { app_response }
      provider = instance_double(RubyLLM::Provider)

      allow(app_response).to receive(:on_complete).and_yield(completed_response)
      allow(provider).to receive(:parse_error) do |response|
        response.body.dig('error', 'message') if response.body.is_a?(Hash)
      end

      middleware = described_class.new(app, provider: provider)

      expect do
        middleware.call(Faraday::Env.new)
      end.to raise_error(RubyLLM::PaymentRequiredError, 'Your credit balance is too low')
    end
  end

  describe '.parse_error with a non-string error body' do
    def provider_returning(message)
      instance_double(RubyLLM::Provider).tap do |provider|
        allow(provider).to receive(:parse_error).and_return(message)
      end
    end

    # bedrock-mantle answers a bad request with the whole error object, not
    # a string, and every 400 used to die classifying it.
    it 'classifies a non-string error body' do
      response = Faraday::Env.from(status: 400, body: {})
      error = { 'code' => 'validation_error', 'message' => 'Invalid input', 'type' => 'invalid_request_error' }

      expect do
        described_class.parse_error(provider: provider_returning(error), response: response)
      end.to raise_error(RubyLLM::BadRequestError)
    end

    it 'still spots a context length message inside a non-string error body' do
      response = Faraday::Env.from(status: 400, body: {})
      error = { 'message' => 'This request exceeds the maximum context length for the model' }

      expect do
        described_class.parse_error(provider: provider_returning(error), response: response)
      end.to raise_error(RubyLLM::ContextLengthExceededError)
    end

    it 'still spots a rate limit message inside a non-string error body' do
      response = Faraday::Env.from(status: 429, body: {})

      expect do
        described_class.parse_error(provider: provider_returning({ 'message' => 'rate limit reached' }),
                                    response: response)
      end.to raise_error(RubyLLM::RateLimitError)
    end
  end

  describe '.parse_error with a bad request' do
    it 'spots a rate limit reported as a bad request' do
      message = 'Your requests to gpt-6-luna for gpt-6-luna in germanywestcentral have exceeded token rate limit.'
      provider = instance_double(RubyLLM::Provider, parse_error: message)
      response = Faraday::Env.from(status: 400, body: {})

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::RateLimitError, message)
    end
  end

  describe 'retry delay normalization' do
    def middleware_for(provider, env)
      app_response = instance_double(Faraday::Response)
      allow(app_response).to receive(:on_complete).and_yield(env)
      described_class.new(->(_env) { app_response }, provider: provider)
    end

    def retry_info_body(delay)
      { 'error' => { 'code' => 429, 'details' => [{ 'retryDelay' => delay }] } }
    end

    def rate_limited_env(headers)
      Faraday::Env.from(
        status: 429,
        body: '{"error":{"message":"Rate limit exceeded"}}',
        response_headers: Faraday::Utils::Headers.new(headers)
      )
    end

    it 'copies the provider retry delay into Retry-After for the retry middleware' do
      provider = instance_double(RubyLLM::Provider, parse_error: 'Rate limit exceeded', retry_delay: 12.5)
      env = rate_limited_env({})

      expect { middleware_for(provider, env).call(Faraday::Env.new) }.to raise_error(RubyLLM::RateLimitError)
      expect(env[:response_headers]['Retry-After']).to eq('12.5')
    end

    it 'gives the provider the stored streaming error, whose body the response lacks' do
      provider = RubyLLM::Providers::Gemini.allocate
      env = rate_limited_env({})
      env[:body] = nil
      env[:streaming_error_response] = env.merge(body: retry_info_body('30s'))

      expect { middleware_for(provider, env).call(Faraday::Env.new) }.to raise_error(RubyLLM::RateLimitError)
      expect(env[:response_headers]['Retry-After']).to eq('30.0')
    end

    it 'reads a streaming error stored only once the response has ended' do
      provider = RubyLLM::Providers::Gemini.allocate
      env = rate_limited_env({})
      env[:body] = nil
      env[:request] = Faraday::RequestOptions.new(context: {
                                                    described_class::STREAM_FAILURE_KEY => lambda { |response|
                                                      response[:streaming_error_response] =
                                                        response.merge(body: retry_info_body('30s'))
                                                    }
                                                  })

      expect { middleware_for(provider, env).call(Faraday::Env.from(request: env[:request])) }
        .to raise_error(RubyLLM::RateLimitError)
      expect(env[:response_headers]['Retry-After']).to eq('30.0')
    end

    it 'applies the hint when the error is raised while the stream is read' do
      provider = RubyLLM::Providers::Gemini.allocate
      env = rate_limited_env({})
      env[:body] = nil
      app = lambda do |_env|
        env[:streaming_error_response] = env.merge(body: retry_info_body('30s'))
        raise RubyLLM::RateLimitError, 'Slow down'
      end

      expect { described_class.new(app, provider:).call(env) }.to raise_error(RubyLLM::RateLimitError)
      expect(env[:response_headers]['Retry-After']).to eq('30.0')
    end

    context 'when a rate limit arrives inside the stream, with no failed HTTP status' do
      let(:provider) { RubyLLM::Providers::Gemini.allocate }

      def raised_while_reading(status, body)
        response = Struct.new(:body, :status, :response_headers).new(body, status, nil)
        ->(_env) { raise RubyLLM::ServerError.new(response:, provider_message: 'Resource exhausted') }
      end

      it 'reads the hint from the raised error when the adapter gave no env' do
        env = Faraday::Env.new

        expect { described_class.new(raised_while_reading(500, retry_info_body('1s')), provider:).call(env) }
          .to raise_error(RubyLLM::ServerError)
        expect(env[:response_headers]['Retry-After']).to eq('1.0')
      end

      it 'reads the hint when the response had already answered 200' do
        env = Faraday::Env.from(status: 200, response_headers: Faraday::Utils::Headers.new)

        expect { described_class.new(raised_while_reading(500, retry_info_body('1s')), provider:).call(env) }
          .to raise_error(RubyLLM::ServerError)
        expect(env[:response_headers]['Retry-After']).to eq('1.0')
      end

      it 'reads the hint from any error classified as a rate limit' do
        response = Struct.new(:body, :status, :response_headers).new(
          { 'error' => { 'details' => [{ 'retryDelay' => '1s' }] } }, 429, nil
        )
        app = ->(_env) { raise RubyLLM::RateLimitError.new(response:, provider_message: 'Slow down') }
        env = Faraday::Env.from(status: 200, response_headers: Faraday::Utils::Headers.new)

        expect { described_class.new(app, provider:).call(env) }.to raise_error(RubyLLM::RateLimitError)
        expect(env[:response_headers]['Retry-After']).to eq('1.0')
      end

      it 'keeps a Retry-After the response sent' do
        headers = Faraday::Utils::Headers.new('Retry-After' => '5')
        env = Faraday::Env.from(status: 200, response_headers: headers)

        expect { described_class.new(raised_while_reading(500, retry_info_body('1s')), provider:).call(env) }
          .to raise_error(RubyLLM::ServerError)
        expect(env[:response_headers]['Retry-After']).to eq('5')
      end

      it 'leaves other stream errors to the usual backoff' do
        env = Faraday::Env.new
        body = { 'error' => { 'code' => 500, 'details' => [{ 'retryDelay' => '1s' }] } }

        expect { described_class.new(raised_while_reading(500, body), provider:).call(env) }
          .to raise_error(RubyLLM::ServerError)
        expect(env[:response_headers]).to be_nil
      end
    end

    it 'applies retry-after-ms when the error is raised while the stream is read' do
      env = rate_limited_env('retry-after-ms' => '1500')
      app = ->(_env) { raise RubyLLM::RateLimitError, 'Slow down' }

      expect { described_class.new(app, provider: nil).call(env) }.to raise_error(RubyLLM::RateLimitError)
      expect(env[:response_headers]['Retry-After']).to eq('1.5')
    end

    it 'keeps a Retry-After already sent by the provider' do
      provider = instance_double(RubyLLM::Provider, parse_error: 'Rate limit exceeded', retry_delay: 120.0)
      env = rate_limited_env('Retry-After' => 'Wed, 21 Oct 2099 07:28:00 GMT', 'retry-after-ms' => '1500')

      expect { middleware_for(provider, env).call(Faraday::Env.new) }.to raise_error(RubyLLM::RateLimitError)
      expect(env[:response_headers]['Retry-After']).to eq('Wed, 21 Oct 2099 07:28:00 GMT')
    end

    [429, 500, 503, 529].each do |status|
      it "normalizes millisecond retry delays for HTTP #{status} without a provider" do
        env = rate_limited_env('retry-after-ms' => '1500.5')
        env.status = status

        expect { middleware_for(nil, env).call(Faraday::Env.new) }.to raise_error(RubyLLM::Error)
        expect(env[:response_headers]['Retry-After']).to eq('1.5005')
      end
    end

    it 'preserves a zero millisecond delay ahead of provider reset hints' do
      provider = instance_double(RubyLLM::Provider, parse_error: 'Rate limit exceeded', retry_delay: 120.0)
      env = rate_limited_env('retry-after-ms' => '0')

      expect { middleware_for(provider, env).call(Faraday::Env.new) }.to raise_error(RubyLLM::RateLimitError)
      expect(env[:response_headers]['Retry-After']).to eq('0.0')
    end

    %w[invalid -1000 NaN Infinity 1e999].each do |value|
      it "falls back to provider timing when retry-after-ms is #{value}" do
        provider = instance_double(RubyLLM::Provider, parse_error: 'Rate limit exceeded', retry_delay: 12.5)
        env = rate_limited_env('retry-after-ms' => value)

        expect { middleware_for(provider, env).call(Faraday::Env.new) }.to raise_error(RubyLLM::RateLimitError)
        expect(env[:response_headers]['Retry-After']).to eq('12.5')
      end
    end

    it 'leaves responses without provider timing information alone' do
      provider = instance_double(RubyLLM::Provider, parse_error: 'Rate limit exceeded', retry_delay: nil)
      env = rate_limited_env({})

      expect { middleware_for(provider, env).call(Faraday::Env.new) }.to raise_error(RubyLLM::RateLimitError)
      expect(env[:response_headers]['Retry-After']).to be_nil
    end

    it 'handles rate limited responses without a provider' do
      env = rate_limited_env({})

      expect { middleware_for(nil, env).call(Faraday::Env.new) }.to raise_error(RubyLLM::RateLimitError)
      expect(env[:response_headers]['Retry-After']).to be_nil
    end
  end

  describe '.parse_error' do
    let(:provider) { instance_double(RubyLLM::Provider, parse_error: 'provider error') }

    it 'maps 502 to ServiceUnavailableError' do
      response = Struct.new(:status, :body).new(502, '{"error":{"message":"down"}}')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::ServiceUnavailableError)
    end

    it 'maps 503 to ServiceUnavailableError' do
      response = Struct.new(:status, :body).new(503, '{"error":{"message":"down"}}')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::ServiceUnavailableError)
    end

    it 'maps 504 to ServiceUnavailableError' do
      response = Struct.new(:status, :body).new(504, '{"error":{"message":"timeout"}}')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::ServiceUnavailableError)
    end

    it 'maps context-length-like 429 errors to ContextLengthExceededError' do
      response = Struct.new(:status, :body).new(429, '{"error":{"message":"Request too large for model"}}')
      provider = instance_double(RubyLLM::Provider, parse_error: 'Request too large for model')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::ContextLengthExceededError)
    end

    it 'keeps regular 429 errors as RateLimitError' do
      response = Struct.new(:status, :body).new(429, '{"error":{"message":"Rate limit exceeded"}}')
      provider = instance_double(RubyLLM::Provider, parse_error: 'Rate limit exceeded')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::RateLimitError)
    end

    it 'raises UnauthorizedError for a rejected key whatever status reports it' do
      {
        'API key not valid. Please pass a valid API key.' => 400,
        'Incorrect API key provided. You can obtain an API key from https://console.x.ai.' => 400,
        'The security token included in the request is invalid.' => 403
      }.each do |message, status|
        provider = instance_double(RubyLLM::Provider, parse_error: message)
        response = Struct.new(:status, :body).new(status, '{}')

        expect do
          described_class.parse_error(provider: provider, response: response)
        end.to raise_error(RubyLLM::UnauthorizedError, message)
      end
    end

    it 'keeps 429 errors about token quotas as RateLimitError' do
      messages = [
        'You exceeded your current quota, please check your plan and billing details. ' \
        "\n* Quota exceeded for metric: generativelanguage.googleapis.com/" \
        'generate_content_free_tier_input_token_count, ' \
        "limit: 250000, model: gemini-2.5-flash\nPlease retry in 39.844676573s.",
        'Quota exceeded for aiplatform.googleapis.com/online_prediction_input_tokens_per_minute_per_base_model ' \
        'with base model: anthropic-claude-haiku-4-5. Please submit a quota increase request.',
        'Too many tokens, please wait before trying again.'
      ]

      messages.each do |message|
        provider = instance_double(RubyLLM::Provider, parse_error: message)
        response = Struct.new(:status, :body).new(429, '{}')

        expect do
          described_class.parse_error(provider: provider, response: response)
        end.to raise_error(RubyLLM::RateLimitError, message)
      end
    end

    it 'maps a 429 with the insufficient_quota code to PaymentRequiredError' do
      message = 'You exceeded your current quota, please check your plan and billing details.'
      provider = instance_double(RubyLLM::Provider, parse_error: message, parse_error_code: 'insufficient_quota')
      response = Struct.new(:status, :body).new(429, '{}')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::PaymentRequiredError, message)
    end

    it 'keeps a quota 429 with another code as RateLimitError' do
      message = 'You exceeded your current quota, please check your plan and billing details.'
      provider = instance_double(RubyLLM::Provider, parse_error: message, parse_error_code: 'RESOURCE_EXHAUSTED')
      response = Struct.new(:status, :body).new(429, '{}')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::RateLimitError, message)
    end

    it 'maps a 429 for a spent spending cap to PaymentRequiredError, which is not retried' do
      msg = 'ResourceExhausted - token limit exceeded'
      provider = instance_double(RubyLLM::Provider, parse_error: msg)
      response = Struct.new(:status, :body).new(429, msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::PaymentRequiredError, msg)
    end

    it 'keeps other 429s about token limits retryable' do
      messages = ['token limit exceeded, please slow down', 'ResourceExhausted - token limit exceeded, slow down']

      messages.each do |msg|
        provider = instance_double(RubyLLM::Provider, parse_error: msg)
        response = Struct.new(:status, :body).new(429, '{}')

        expect do
          described_class.parse_error(provider: provider, response: response)
        end.to raise_error(RubyLLM::RateLimitError)
      end
    end

    it 'maps a 413 that calls the request too large to ContextLengthExceededError' do
      msg = 'failed to process LLM request: request was too large'
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: Faraday::Env.from(status: 413))
      end.to raise_error(RubyLLM::ContextLengthExceededError, msg)
    end

    it 'keeps any other 413 a plain error' do
      msg = 'File exceeds the maximum upload size.'
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: Faraday::Env.from(status: 413))
      end.to raise_error(an_instance_of(RubyLLM::Error), msg)
    end

    it 'maps context-length-like 400 errors to ContextLengthExceededError' do
      msg = "This model's maximum context length is 8192 tokens."
      response = Struct.new(:status, :body).new(400, %({"error":{"message":"#{msg}"}}))
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::ContextLengthExceededError)
    end

    it 'maps an exceeded available context size to ContextLengthExceededError' do
      msg = 'request (10015 tokens) exceeds the available context size (8192 tokens), try increasing it'
      response = Faraday::Env.from(status: 400)
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::ContextLengthExceededError, msg)
    end

    it "maps Moonshot's exceeded model token limit to ContextLengthExceededError" do
      msg = 'Invalid request: Your request exceeded model token limit: 262144 (requested: 1250059)'
      response = Faraday::Env.from(status: 400)
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::ContextLengthExceededError, msg)
    end

    it "maps Z.ai's prompt exceeds max length to ContextLengthExceededError" do
      msg = 'Prompt exceeds max length'
      response = Faraday::Env.from(status: 400)
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::ContextLengthExceededError, msg)
    end

    it 'keeps an invalid context-size setting as BadRequestError' do
      msg = 'Invalid context size: must be a positive integer'
      response = Faraday::Env.from(status: 400)
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::BadRequestError, msg)
    end

    [
      ["Bedrock's", 'Input is too long for requested model.'],
      ["vLLM's", 'The decoder prompt (length 40000) is longer than the maximum model length of 32768.']
    ].each do |source, msg|
      it "maps #{source} too-long 400 error to ContextLengthExceededError" do
        response = Struct.new(:status, :body).new(400, %({"message":"#{msg}"}))
        provider = instance_double(RubyLLM::Provider, parse_error: msg)

        expect do
          described_class.parse_error(provider: provider, response: response)
        end.to raise_error(RubyLLM::ContextLengthExceededError)
      end
    end

    it "maps Anthropic's 'prompt is too long' 400 error to ContextLengthExceededError" do
      msg = 'prompt is too long: 209025 tokens > 200000 maximum'
      response = Struct.new(:status, :body).new(400, %({"error":{"message":"#{msg}"}}))
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::ContextLengthExceededError)
    end

    it "maps Anthropic's 'input length and max_tokens exceed context limit' 400 error to ContextLengthExceededError" do
      msg = 'input length and max_tokens exceed context limit: 900000 + 128000 > 1000000'
      response = Struct.new(:status, :body).new(400, %({"error":{"message":"#{msg}"}}))
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::ContextLengthExceededError)
    end

    it 'maps a currently overloaded 400 to OverloadedError' do
      msg = 'Our servers are currently overloaded. Please try again later.'
      response = Struct.new(:status, :body).new(400, %({"error":{"message":"#{msg}"}}))
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::OverloadedError, msg)
    end

    it "maps 'the engine is currently overloaded' 400 errors to OverloadedError" do
      msg = 'The engine is currently overloaded, please try again later.'
      response = Struct.new(:status, :body).new(400, %({"error":{"message":"#{msg}"}}))
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::OverloadedError, msg)
    end

    it "maps Anthropic's credit balance 400 to PaymentRequiredError" do
      msg = 'Your credit balance is too low to access the Anthropic API. ' \
            'Please go to Plans & Billing to upgrade or purchase credits.'
      response = Struct.new(:status, :body).new(400, %({"error":{"message":"#{msg}"}}))
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::PaymentRequiredError, msg)
    end

    it 'keeps a 400 that only mentions overloaded as BadRequestError' do
      msg = 'Unknown parameter: overloaded'
      response = Struct.new(:status, :body).new(400, %({"error":{"message":"#{msg}"}}))
      provider = instance_double(RubyLLM::Provider, parse_error: msg)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::BadRequestError, msg)
    end

    it 'keeps regular 400 errors as BadRequestError' do
      response = Struct.new(:status, :body).new(400, '{"error":{"message":"Invalid model specified"}}')
      provider = instance_double(RubyLLM::Provider, parse_error: 'Invalid model specified')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::BadRequestError)
    end

    it 'leaves a successful response body to the JSON middleware' do
      response = Struct.new(:status, :body).new(200, '{"choices":[]}')
      provider = instance_double(RubyLLM::Provider, error_status: nil)
      allow(provider).to receive(:parse_error)

      expect(described_class.parse_error(provider: provider, response: response)).to be_nil
      expect(provider).not_to have_received(:parse_error)
    end

    it 'raises the base error for a status it does not map' do
      response = Struct.new(:status, :body).new(418, '{"error":{"message":"teapot"}}')
      provider = instance_double(RubyLLM::Provider, parse_error: 'teapot')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::Error, 'teapot')
    end

    it 'maps 402 to PaymentRequiredError' do
      response = Struct.new(:status, :body).new(402, '{}')
      provider = instance_double(RubyLLM::Provider, parse_error: 'out of credit')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::PaymentRequiredError)
    end

    it 'maps 403 to ForbiddenError' do
      response = Struct.new(:status, :body).new(403, '{}')
      provider = instance_double(RubyLLM::Provider, parse_error: 'nope')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::ForbiddenError)
    end

    [408, *520..524].each do |status|
      it "maps #{status} to ServiceUnavailableError" do
        response = Struct.new(:status, :body).new(status, '')

        expect { described_class.parse_error(provider: nil, response: response) }
          .to raise_error(RubyLLM::ServiceUnavailableError)
      end
    end

    it 'maps 529 to OverloadedError' do
      response = Struct.new(:status, :body).new(529, '{}')
      provider = instance_double(RubyLLM::Provider, parse_error: 'overloaded')

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::OverloadedError)
    end

    it 'treats an empty message as neither rate limited nor over the context window' do
      response = Struct.new(:status, :body).new(429, '{}')
      provider = instance_double(RubyLLM::Provider, parse_error: nil)

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(RubyLLM::RateLimitError)
    end

    it 'works without a provider to parse the body' do
      response = Struct.new(:status, :body).new(500, '{}')

      expect do
        described_class.parse_error(provider: nil, response: response)
      end.to raise_error(RubyLLM::ServerError)
    end
  end

  describe '#call with a hash-like response' do
    it 'reads a stored streaming error out of a hash-like response' do
      stored = Struct.new(:status, :body).new(403, '{"error":{"message":"denied"}}')
      response = { streaming_error_response: stored }
      response.define_singleton_method(:on_complete) do |&block|
        block.call(self)
        self
      end
      app = ->(_env) { response }
      provider = instance_double(RubyLLM::Provider, parse_error: 'denied')

      middleware = described_class.new(app, provider: provider)

      expect { middleware.call({}) }.to raise_error(RubyLLM::ForbiddenError, 'denied')
    end
  end

  describe '.parse_error with a provider-specific status' do
    let(:bedrock) do
      config = RubyLLM::Configuration.new
      config.bedrock_region = 'us-east-1'
      config.bedrock_api_key = 'key'
      config.bedrock_secret_key = 'secret'
      RubyLLM::Providers::Bedrock.new(config)
    end

    def bedrock_response(status, type, message)
      Faraday::Response.new(status:, body: { 'message' => message },
                            response_headers: { 'X-Amzn-ErrorType' => "#{type}:http://internal.amazon.com/coral/" })
    end

    it "maps Bedrock's 408 ModelTimeoutException to ServiceUnavailableError" do
      response = bedrock_response(408, 'ModelTimeoutException', 'Model has timed out in processing the request.')

      expect do
        described_class.parse_error(provider: bedrock, response: response)
      end.to raise_error(RubyLLM::ServiceUnavailableError) { |error|
        expect(error.error_code).to eq('ModelTimeoutException')
        expect(error.response.status).to eq(408)
      }
    end

    it "maps Bedrock's 424 ModelErrorException to ServerError" do
      response = bedrock_response(424, 'ModelErrorException', 'The model returned an error.')

      expect do
        described_class.parse_error(provider: bedrock, response: response)
      end.to raise_error(RubyLLM::ServerError) { |error|
        expect(error.error_code).to eq('ModelErrorException')
        expect(error.response.status).to eq(424)
      }
    end

    it 'maps them when a Bedrock protocol reports a failed stream' do
      protocol = bedrock.protocols[:converse].new(bedrock)
      response = bedrock_response(408, 'ModelTimeoutException', 'Model has timed out in processing the request.')

      expect do
        described_class.parse_error(provider: protocol, response: response)
      end.to raise_error(RubyLLM::ServiceUnavailableError)
    end

    it 'keeps the generic Error for the same status from other providers' do
      provider = instance_double(RubyLLM::Provider, parse_error: 'failed')
      response = Faraday::Env.from(status: 424, body: {})

      expect do
        described_class.parse_error(provider: provider, response: response)
      end.to raise_error(an_instance_of(RubyLLM::Error))
    end
  end
end
