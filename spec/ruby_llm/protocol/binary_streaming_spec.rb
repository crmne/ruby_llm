# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocol::BinaryStreaming do
  let(:attempts) { [] }
  let(:audio) { "ID3#{'audio' * 20}".b }
  let(:responses) do
    [{ status: 503, content_type: 'text/plain', chunks: ['upstream connect error'] },
     { status: 200, content_type: 'audio/mpeg', chunks: [audio[0, 40], audio[40..]] }]
  end
  let(:context) do
    RubyLLM.context do |config|
      config.openai_api_key = 'test'
      config.faraday_adapter = adapter(expose_env)
      config.max_retries = responses.length - 1
      config.retry_interval = 0
      config.retry_interval_randomness = 0
    end
  end

  def speak(&)
    context.speak('Hello', model: model_for(:openai, :speech), provider: :openai, &)
  end

  def adapter(with_env)
    scripted_responses = responses
    requests = attempts

    Class.new(Faraday::Adapter) do
      define_method(:call) do |env|
        super(env)
        response = scripted_responses.fetch(requests.length)
        requests << env
        env.status = response.fetch(:status)
        env.response_headers = Faraday::Utils::Headers.new('content-type' => response.fetch(:content_type))
        bytes = 0
        response.fetch(:chunks).each do |chunk|
          bytes += chunk.bytesize
          env.request.on_data.call(chunk, bytes, with_env ? env : nil)
        end

        raise response[:error] if response[:error]

        save_response(env, response.fetch(:status), nil, { 'content-type' => response.fetch(:content_type) })
        @app.call(env)
      end
    end
  end

  [['without a response environment', false],
   ['with a response environment', true]].each do |mode, with_env|
    context "when streaming #{mode}" do
      let(:expose_env) { with_env }

      it 'returns only the audio of the attempt that succeeded' do
        chunks = []

        speech = speak do |chunk|
          chunks << chunk.data
        end

        expect(attempts.size).to eq(2)
        expect(speech.to_blob).to eq(audio)
        expect(chunks.join).to eq(audio)
      end
    end
  end

  [[true, [Faraday::TimeoutError, Faraday::ConnectionFailed, Faraday::SSLError, RuntimeError]],
   [false, [Faraday::TimeoutError]]].each do |with_env, exceptions|
    context "when a consumer raises #{with_env ? 'with' : 'without'} a response environment" do
      let(:expose_env) { with_env }
      let(:responses) { Array.new(2) { { status: 200, content_type: 'audio/mpeg', chunks: [audio] } } }

      exceptions.each do |exception|
        it "reraises the same #{exception} from the consumer without retrying" do
          original = exception.new('consumer failed')
          chunks = []

          expect do
            speak do |chunk|
              chunks << chunk.data
              raise original
            end
          end.to raise_error(exception) { |error| expect(error).to be(original) }

          expect(chunks).to eq([audio])
          expect(attempts.size).to eq(1)
        end
      end
    end
  end

  [['before', 0, 2], ['after', 1, 1]].each do |timing, chunk_count, expected_attempts|
    context "when the speech provider times out #{timing} delivering audio" do
      let(:expose_env) { true }
      let(:responses) do
        chunks = Array.new(chunk_count, audio)
        Array.new(2) do
          { status: 200, content_type: 'audio/mpeg', chunks:, error: Faraday::TimeoutError.new('provider timed out') }
        end
      end

      it 'translates the provider timeout and only retries before delivery' do
        delivered = []

        expect { speak { |chunk| delivered << chunk.data } }.to raise_error(RubyLLM::ConnectionError) do |error|
          expect(error.cause).to be(responses.fetch(expected_attempts - 1).fetch(:error))
        end

        expect(delivered).to eq(Array.new(chunk_count, audio))
        expect(attempts.size).to eq(expected_attempts)
      end
    end
  end

  context 'when an HTTP error arrives with a response environment' do
    let(:expose_env) { true }
    let(:responses) do
      [{ status: 401, content_type: 'application/json', chunks: ['{"error":{"message":"Incorrect key"}}'] }]
    end

    it "keeps the provider's error and does not yield its body as audio" do
      delivered = []

      expect { speak { |chunk| delivered << chunk.data } }
        .to raise_error(RubyLLM::UnauthorizedError) { |error| expect(error.provider_message).to eq('Incorrect key') }

      expect(delivered).to be_empty
    end
  end

  context 'when a failure arrives on Faraday 1' do
    let(:expose_env) { false }
    let(:responses) do
      [{ status: 401, content_type: 'application/json', chunks: ['{"error":{"message":"Incorrect key"}}'] }]
    end

    before { stub_const('Faraday::VERSION', '1.10.4') }

    it "keeps the provider's message" do
      expect { speak { |_chunk| nil } }
        .to raise_error(RubyLLM::UnauthorizedError) { |error| expect(error.provider_message).to eq('Incorrect key') }
    end
  end
end
