# frozen_string_literal: true

require 'spec_helper'
require 'ruby_llm/test_helper'

RSpec.describe RubyLLM::TestHelper do
  include described_class

  around do |example|
    keys = RubyLLM.config.anthropic_api_key
    RubyLLM.config.anthropic_api_key = nil
    example.run
  ensure
    RubyLLM.config.anthropic_api_key = keys
  end

  def chat
    @chat ||= RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
  end

  it 'answers from the script, with no provider and no key' do
    stub_replies 'Hello there'

    expect(chat.ask('Hi').content).to eq('Hello there')
  end

  # Azure needs its endpoint before a request can even be built.
  { azure: { azure_api_base: 'https://rubyllm.services.ai.azure.com' }, bedrock: {} }.each do |provider, settings|
    it "answers on #{provider}, which checks its own credentials" do
      settings.each { |key, value| RubyLLM.config.public_send(:"#{key}=", value) }
      stub_replies 'Hello'
      chat = RubyLLM.chat(model: model_for(provider), provider:, assume_model_exists: true)

      expect(chat.ask('Hi').content).to eq('Hello')
    end
  end

  it 'leaves other operations their connection' do
    stub_replies 'Hello'

    expect(RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).provider.connection).not_to be_nil
  end

  it 'names the model on the reply and on each chunk' do
    stub_replies 'Hello there'
    models = []

    reply = chat.ask('Hi') { |chunk| models << chunk.model_id }

    expect(reply.model_id).to eq(chat.model.id)
    expect(models.uniq).to eq([chat.model.id])
  end

  it 'streams word by word' do
    stub_replies 'Hello there friend'
    chunks = []

    chat.ask('Hi') { |chunk| chunks << chunk.content }

    expect(chunks).to eq(['Hello ', 'there ', 'friend'])
    expect(chat.messages.last.content).to eq('Hello there friend')
  end

  it 'reports the cost on the reply and in the chat' do
    stub_replies 'Hello', cost: 0.25

    expect(chat.ask('Hi').cost.total).to eq(0.25)
    expect(chat.cost.total).to eq(0.25)
  end

  it 'answers in order and repeats the last reply' do
    stub_replies 'One', 'Two'

    expect(Array.new(3) { chat.ask('Hi').content }).to eq(%w[One Two Two])
  end

  it 'lets a stream be cancelled, keeping what it showed' do
    stub_replies 'one two three four five six seven eight', interval: 0.05
    seen = Queue.new
    Thread.new do
      seen.pop
      chat.cancel
    end

    expect { chat.ask('Hi') { |chunk| seen << true if chunk.content } }.to raise_error(RubyLLM::CancelledError)

    reply = chat.messages.last
    expect(reply).to be_cancelled
    expect(reply.content).not_to include('eight')
  end

  it 'scripts a tool call that the loop runs' do
    weather = Class.new(RubyLLM::Tool) do
      description 'Looks up the weather'
      define_singleton_method(:tool_name) { 'weather' }
      parameter :city
      define_method(:execute) { |city:| "Sunny in #{city}" }
    end
    stub_replies tool_call(:weather, city: 'Berlin'), 'It is sunny.'

    reply = chat.with_tools(weather).ask('Weather?')

    expect(reply.content).to eq('It is sunny.')
    expect(chat.messages.find(&:tool_result?).content).to eq('Sunny in Berlin')
  end

  it 'fails a request with a scripted exception' do
    stub_replies RubyLLM::ServerError.new('The provider is down')

    expect { chat.ask('Hi') }.to raise_error(RubyLLM::ServerError, 'The provider is down')
  end

  it 'goes back to the real provider once cleared' do
    stub_replies 'Hello'
    RubyLLM::TestHelper::Script.clear

    expect { RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic) }.to raise_error(RubyLLM::ConfigurationError)
  end

  it 'keeps the script through the rest of a Minitest teardown, such as a browser reset, then clears it' do
    active_during_reset = nil
    system_test = Class.new do
      define_method(:after_teardown) { active_during_reset = RubyLLM::TestHelper::Script.active? }
    end
    test = Class.new(system_test) { include RubyLLM::TestHelper }.new
    test.stub_replies 'Hello'

    test.after_teardown

    expect(active_during_reset).to be(true)
    expect(RubyLLM::TestHelper::Script).not_to be_active
  end

  it 'clears the script after each example through its RSpec hook' do
    expect(RubyLLM::TestHelper::Script).not_to be_active
  end

  describe 'operation stubs' do
    let(:fixture) { File.expand_path('../fixtures', __dir__) }

    it 'embeds one text or each text of an array' do
      stub_embed [0.1, 0.2], [[0.3], [0.4]]

      expect(RubyLLM.embed('Ruby').vector).to eq([0.1, 0.2])
      expect(RubyLLM.embed(%w[Ruby Rails]).vectors).to eq([[0.3], [0.4]])
    end

    it 'refuses vectors that do not match the texts' do
      stub_embed [[0.1], [0.2]]

      expect { RubyLLM.embed(%w[Ruby Rails Hanami]) }
        .to raise_error(ArgumentError, 'stub_embed has 2 vectors for 3 texts')
    end

    it 'gives a single vector to every text of an array' do
      stub_embed [0.1, 0.2]

      expect(RubyLLM.embed(%w[Ruby Rails]).vectors).to eq([[0.1, 0.2], [0.1, 0.2]])
    end

    it 'paints images from files' do
      stub_paint "#{fixture}/ruby.png"

      image = RubyLLM.paint('A ruby')

      expect(image.mime_type).to eq('image/png')
      expect(image.to_blob).to eq(File.binread("#{fixture}/ruby.png"))
      expect(RubyLLM.paint('Two rubies', count: 2).size).to eq(2)
      expect(RubyLLM.paint('One ruby', count: 1)).to be_a(RubyLLM::Image)
    end

    it 'paints an image from an IO' do
      stub_paint StringIO.new(File.binread("#{fixture}/ruby.png"))

      expect(RubyLLM.paint('A ruby').to_blob).to eq(File.binread("#{fixture}/ruby.png"))
    end

    it 'paints several images for one request from an array' do
      stub_paint ["#{fixture}/ruby.png", "#{fixture}/ruby.png"]

      expect(RubyLLM.paint('Rubies')).to all(be_a(RubyLLM::Image))
      expect(RubyLLM.paint('Rubies', count: 2).size).to eq(2)
    end

    it 'refuses an array of images that does not match the count asked for' do
      stub_paint ["#{fixture}/ruby.png", "#{fixture}/ruby.png"]

      expect { RubyLLM.paint('Rubies', count: 3) }
        .to raise_error(ArgumentError, 'stub_paint has 2 images for count: 3')
    end

    it 'animates a video that is ready at once and can be found again' do
      stub_animate "#{fixture}/ruby.mp4"

      expect(RubyLLM.animate('A ruby').to_blob).to eq(File.binread("#{fixture}/ruby.mp4"))

      job = RubyLLM.animate_later('A ruby')
      expect(job).to be_succeeded
      expect(RubyLLM::VideoJob.find(job.id, model: job.model)).to be(job)
    end

    it 'speaks a recording, streaming it as one chunk' do
      stub_speak "#{fixture}/ruby.mp3"
      chunks = []

      speech = RubyLLM.speak('Hello', voice: 'nova') { |chunk| chunks << chunk.data }

      expect(speech.to_blob).to eq(File.binread("#{fixture}/ruby.mp3"))
      expect(speech.voice).to eq('nova')
      expect(chunks).to eq([speech.data])
    end

    it 'speaks and transcribes without a block' do
      stub_speak "#{fixture}/ruby.mp3"
      stub_transcribe 'Move the launch'

      expect(RubyLLM.speak('Hello').format).to eq('mp3')
      expect(RubyLLM.transcribe("#{fixture}/ruby.wav").text).to eq('Move the launch')
    end

    it 'transcribes text, streaming it word by word' do
      stub_transcribe 'Move the launch'
      deltas = []

      transcription = RubyLLM.transcribe("#{fixture}/ruby.wav") { |chunk| deltas << chunk.delta if chunk.delta? }

      expect(transcription.text).to eq('Move the launch')
      expect(deltas).to eq(['Move ', 'the ', 'launch'])
    end

    it 'reads pages with OCR' do
      stub_ocr ['# One', '# Two']

      ocr = RubyLLM.ocr("#{fixture}/sample.pdf")

      expect(ocr.pages.map(&:markdown)).to eq(['# One', '# Two'])
      expect(ocr.markdown).to eq("# One\n\n# Two")
    end

    it 'moderates every input with the scripted verdict' do
      stub_moderate false, 'harassment', true

      expect(RubyLLM.moderate('Hi')).not_to be_flagged
      flagged = RubyLLM.moderate(%w[One Two])
      expect(flagged.results.map(&:categories)).to eq([['harassment'], ['harassment']])
      expect(flagged.results).to all(be_flagged)
      expect(RubyLLM.moderate('Hi').results.first.categories).to eq([])
    end

    it 'ranks documents by their scores and keeps the top ones' do
      stub_rerank [0.1, 0.9, 0.4]

      model = model_for(:cohere, :rerank)

      rerank = RubyLLM.rerank('ruby', %w[Paris Ruby Rails], model:, provider: :cohere, top_n: 2)

      expect(rerank.results.map(&:document)).to eq(%w[Ruby Rails])
      expect(rerank.results.map(&:index)).to eq([1, 2])
    end

    it 'refuses scores that do not match the documents' do
      stub_rerank [0.1]

      expect { RubyLLM.rerank('ruby', %w[Paris Ruby], model: model_for(:cohere, :rerank), provider: :cohere) }
        .to raise_error(ArgumentError, /1 scores for 2 documents/)
    end

    describe 'judgments' do
      let(:questions) do
        {
          urgent: { type: :probability, instructions: 'Is it urgent?' },
          department: { type: :choice, options: { billing: 'Payments', other: 'Everything else' } },
          frustration: { type: :score, levels: %w[Calm Annoyed Angry] }
        }
      end

      it 'answers each question with its type' do
        stub_judge urgent: 0.9, department: 'other', frustration: 2

        judgment = RubyLLM.judge('My card was charged twice', questions:)

        expect(judgment.urgent.probability).to eq(0.9)
        expect(judgment.department.choice).to eq(:other)
        expect(judgment.frustration.score).to eq(2)
        expect(judgment.department.probabilities).to eq(billing: 0.0, other: 1.0)
        expect(judgment.frustration.probabilities).to eq(0 => 0.0, 1 => 0.0, 2 => 1.0)
      end

      it 'answers the questions a stub leaves out' do
        stub_judge({})

        judgment = RubyLLM.judge('Hi', questions:)

        expect([judgment.urgent.probability, judgment.department.choice, judgment.frustration.score])
          .to eq([0.0, :billing, 0])
      end

      it 'refuses answers the judge cannot give' do
        stub_judge mood: 0.5, department: :sales, frustration: 7

        expect { RubyLLM.judge('Hi', questions:) }.to raise_error(ArgumentError, /doesn't ask: mood/)
      end

      it 'refuses an option or a level the question lacks' do
        stub_judge({ department: :sales }, { frustration: 7 })

        expect { RubyLLM.judge('Hi', questions:) }.to raise_error(ArgumentError, /not an option of department/)
        expect { RubyLLM.judge('Hi', questions:) }.to raise_error(ArgumentError, /no level 7/)
      end
    end

    it 'finishes research at once' do
      stub_research 'Three competitors launched.'

      message = RubyLLM.research('Who launched?', provider: :vertexai, agent: 'deep-research-preview-04-2026')

      expect(message.content).to eq('Three competitors launched.')
    end

    it 'fails an operation with a scripted exception' do
      stub_embed RubyLLM::RateLimitError.new('Slow down')

      expect { RubyLLM.embed('Ruby') }.to raise_error(RubyLLM::RateLimitError, 'Slow down')
    end

    it 'needs at least one result' do
      expect { stub_ocr }.to raise_error(ArgumentError, /at least one result/)
    end
  end

  describe 'operations nothing stubs' do
    before do
      stub_replies 'Hello'
      stub_request(:any, /.*/).to_return(status: 400, body: '{"error":{"message":"Rejected"}}',
                                         headers: { 'Content-Type' => 'application/json' })
    end

    it 'sends them to their provider and still lists them' do
      expect { RubyLLM.embed('Ruby') }.to raise_error(RubyLLM::BadRequestError)

      expect(WebMock).to have_requested(:post, %r{/embeddings})
      expect(llm_requests.map(&:operation)).to eq([:embed])
    end

    it 'looks up jobs they did not start with their provider' do
      expect { RubyLLM::VideoJob.find('video_elsewhere', model: RubyLLM.config.default_video_model) }
        .to raise_error(RubyLLM::BadRequestError)
      expect { RubyLLM::ResearchJob.find('research_elsewhere', provider: :vertexai) }
        .to raise_error(ArgumentError, /vertexai_location/)
    end

    it 'keeps no requests once the test that made them ends' do
      RubyLLM.config.openai_api_key = 'test'
      RubyLLM::TestHelper::Script.clear

      expect { RubyLLM.embed('Ruby') }.to raise_error(RubyLLM::BadRequestError)
      expect(llm_requests).to be_empty
    end

    it 'keeps requests from the start of a Minitest test' do
      RubyLLM.config.openai_api_key = 'test'
      RubyLLM::TestHelper::Script.clear
      minitest = Class.new { define_method(:before_setup) { nil } }
      test = Class.new(minitest) { include RubyLLM::TestHelper }.new

      test.before_setup

      expect { RubyLLM.embed('Ruby') }.to raise_error(RubyLLM::BadRequestError)
      expect(test.llm_requests.map(&:operation)).to eq([:embed])
    end
  end

  it 'lets downloads through when the test does not prevent stray requests' do
    connection = RubyLLM::Transport::Connection.basic do |faraday|
      faraday.adapter(:test) { |stubs| stubs.get('/logo') { [200, {}, 'png'] } }
    end

    expect(connection.get('https://example.com/logo').body).to eq('png')
  end

  it 'keeps the requests of an example that stubs nothing' do
    RubyLLM.config.openai_api_key = 'test'
    stub_request(:post, %r{/embeddings}).to_return(status: 400, body: '{"error":{"message":"Rejected"}}',
                                                   headers: { 'Content-Type' => 'application/json' })

    expect { RubyLLM.embed('Ruby') }.to raise_error(RubyLLM::BadRequestError)
    expect(llm_requests.map(&:operation)).to eq([:embed])
  end

  describe 'requests' do
    it 'lists every request with its operation, model, input, and options' do
      stub_replies 'Hello'
      stub_embed [0.1]

      chat.with_temperature(0.2).ask('Hi')
      RubyLLM.embed('Ruby', dimensions: 1)

      chat_request, embed_request = llm_requests
      expect([chat_request.operation, chat_request.provider, chat_request.model])
        .to eq([:chat, 'anthropic', chat.model.id])
      expect(chat_request.input.last.content).to eq('Hi')
      expect(chat_request.options[:temperature]).to eq(0.2)
      expect(embed_request).to have_attributes(operation: :embed, model: 'text-embedding-3-small', input: 'Ruby')
      expect(embed_request.options).to include(dimensions: 1)
      expect(embed_request.options).not_to include(:model, :before_request)
    end

    it 'records the IO it was given rather than a copy' do
      stub_transcribe 'Hello'
      audio = StringIO.new(File.binread("#{File.expand_path('../fixtures', __dir__)}/ruby.mp3"))

      RubyLLM.transcribe(audio)

      expect(llm_requests.last.input).to be(audio)
    end

    it 'keeps what was requested when the caller changes its values afterwards' do
      stub_rerank [0.1, 0.9]
      query = +'ruby'
      documents = %w[Paris Ruby]

      RubyLLM.rerank(query, documents, model: model_for(:cohere, :rerank), provider: :cohere)
      query.replace('python')
      documents << 'Rails'

      expect(llm_requests.last).to have_attributes(input: 'ruby', options: include(documents: %w[Paris Ruby]))
    end

    it 'finds a matching request and returns it' do
      stub_embed [0.1]
      RubyLLM.embed('Ruby is fun', dimensions: 1)

      request = assert_llm_requested(:embed, input: /Ruby/, provider: :openai, dimensions: ->(size) { size == 1 })

      expect(request.input).to eq('Ruby is fun')
      expect(assert_llm_requested(:embed, input: 'Ruby is fun')).to be(request)
    end

    it 'matches Symbol options as Symbols' do
      stub_speak File.expand_path('../fixtures/ruby.mp3', __dir__)
      RubyLLM.speak('Hello', voice: :nova)

      expect(assert_llm_requested(:speak, voice: :nova).options[:voice]).to eq(:nova)
      expect { assert_llm_requested(:speak, voice: 'nova') }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
    end

    it 'fails when no request matches' do
      stub_embed [0.1]
      RubyLLM.embed('Ruby')

      expect { assert_llm_requested(:embed, input: 'Python') }
        .to raise_error(RSpec::Expectations::ExpectationNotMetError, /embed request matching/)
      expect { assert_llm_requested(:paint) }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
    end

    it 'counts the requests of a block or of one operation' do
      stub_embed [0.1]
      stub_ocr 'Text'
      RubyLLM.embed('Before')

      assert_llm_requests(1) { RubyLLM.ocr('ruby.pdf') }
      assert_llm_requests 1, only: :embed
      assert_llm_requests 2, only: %i[embed ocr]
      assert_no_llm_requests { 'nothing' }
      expect { assert_no_llm_requests(only: :ocr) }
        .to raise_error(RSpec::Expectations::ExpectationNotMetError, /Expected 0 ocr requests, got 1/)
    end

    it 'fails through Minitest when the test has its assertions' do
      failures = []
      test = Class.new do
        include RubyLLM::TestHelper

        define_method(:assert) { |passed, message| failures << message unless passed }
      end.new

      test.assert_llm_requests 1

      expect(failures).to eq(['Expected 1 requests, got 0: []'])
    end
  end

  describe 'stray requests' do
    before { prevent_stray_requests }

    it 'fails an operation nothing stubs, past rescue clauses, naming its stub' do
      rescued = false

      expect do
        RubyLLM.embed('Ruby')
      rescue StandardError
        rescued = true
      end.to raise_error(RubyLLM::TestHelper::StrayRequestError, /embed would call OpenAI .* stub_embed/)
      expect(rescued).to be(false)
      expect(llm_requests.map(&:operation)).to eq([:embed])
    end

    it 'still answers what is stubbed' do
      stub_replies 'Hello'

      expect(chat.ask('Hi').content).to eq('Hello')
    end

    it 'fails downloads and other requests outside a provider connection' do
      connection = RubyLLM::Transport::Connection.basic do |faraday|
        faraday.adapter(:test) { |stubs| stubs.get('/logo') { [200, {}, 'png'] } }
      end

      expect { RubyLLM::Transport::Connection.download('https://example.com/logo.png') }
        .to raise_error(RubyLLM::TestHelper::StrayRequestError, %r{GET https://example.com/logo.png would})
      expect { RubyLLM::Transport::Connection.download('https://user:secret@example.com/logo.png?signature=secret') }
        .to raise_error(RubyLLM::TestHelper::StrayRequestError) { |error| expect(error.message).not_to include('secret') }
      expect { connection.get('https://example.com/logo') }.to raise_error(RubyLLM::TestHelper::StrayRequestError)
    end

    it 'fails a request the stubs do not cover, such as an upload' do
      expect { RubyLLM.upload(File.expand_path('../fixtures/ruby.txt', __dir__), provider: :openai) }
        .to raise_error(RubyLLM::TestHelper::StrayRequestError, /POST .*files would reach OpenAI/)
    end

    it 'leaves the query out of a provider request it fails' do
      connection = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).provider.connection

      expect { connection.get('v1/videos/1?api-version=preview') }
        .to raise_error(RubyLLM::TestHelper::StrayRequestError, %r{\AGET v1/videos/1 would reach Anthropic})
    end

    it 'removes credentials from the host only, however many @ they hold' do
      connection = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).provider.connection

      expect { connection.get('https://example.com//a@b') }
        .to raise_error(RubyLLM::TestHelper::StrayRequestError, %r{\AGET https://example.com//a@b would})
      expect { connection.get('v1//a@b') }
        .to raise_error(RubyLLM::TestHelper::StrayRequestError, %r{\AGET v1//a@b would})
      expect { connection.get('https://user:pass@word@example.com/x') }
        .to raise_error(RubyLLM::TestHelper::StrayRequestError, %r{\AGET https://example.com/x would})
    end
  end

  it 'clears the guard and the requests after each example' do
    expect(RubyLLM::TestHelper::Script).not_to be_strays_prevented
    expect(llm_requests).to be_empty
  end
end
