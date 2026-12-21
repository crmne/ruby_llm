# frozen_string_literal: true

require 'ruby_llm'
require_relative 'test_helper/request'
require_relative 'test_helper/stray_request_error'
require_relative 'test_helper/script'
require_relative 'test_helper/results'
require_relative 'test_helper/stubbed_provider'

module RubyLLM
  # Lets a test script what the model replies and what every other
  # operation returns, with no provider and no API key, and assert what was
  # requested. Stubbed results go through the real code around them, so
  # streaming, tools, persistence, cost, and #cancel all behave as they do
  # in production. Require it in your test helper, and include it like
  # ActiveJob::TestHelper:
  #
  #   require "ruby_llm/test_helper"
  #
  #   class SupportAgentTest < ActiveSupport::TestCase
  #     include RubyLLM::TestHelper
  #
  #     setup { prevent_stray_requests }
  #
  #     test "answers" do
  #       stub_replies "Hello there", cost: 0.01
  #
  #       reply = SupportAgent.new.ask("Hi")
  #
  #       assert_equal "Hello there", reply.content
  #       assert_llm_requests 1, only: :chat
  #     end
  #   end
  #
  # It also works in RSpec: <tt>config.include RubyLLM::TestHelper</tt>.
  # Each operation has a stub named after it: #stub_embed for RubyLLM.embed,
  # #stub_paint for RubyLLM.paint, and so on. Every stub takes results in
  # the order the requests should get them and repeats the last, and an
  # exception, such as RubyLLM::ServerError, fails the request.
  module TestHelper
    Provider.prepend(StubbedProvider)
    Transport::Connection.prepend(StrayGuard)
    Transport::Connection.singleton_class.prepend(StrayBasicGuard)

    def self.included(base) # :nodoc:
      return unless base.respond_to?(:after)

      base.before { Script.record_requests }
      base.after { Script.clear }
    end

    def before_setup # :nodoc:
      Script.record_requests
      super
    end

    def after_teardown # :nodoc:
      super
    ensure
      Script.clear
    end

    # Makes every chat answer with +replies+ until the test ends, in order,
    # repeating the last, instead of calling a provider. A String streams
    # word by word, #tool_call asks the conversation loop to run a tool, and
    # an exception such as RubyLLM::ServerError fails the request.
    # +cost:+ is what each reply reports, in dollars. +interval:+ is the
    # seconds between words, so a test can press Stop while a reply streams.
    #
    #   stub_replies "Hello there", cost: 0.01
    #   stub_replies tool_call(:weather, city: "Berlin"), "It is sunny."
    #   stub_replies "A long reply", interval: 0.1
    #
    def stub_replies(*replies, cost: nil, interval: nil)
      Script.stub(:chat, replies, { cost:, interval: })
    end

    # Returns a reply that calls the tool +name+ with +arguments+, for
    # #stub_replies.
    def tool_call(name, **arguments)
      ToolCall.new(id: "call_#{SecureRandom.hex(4)}", name: name.to_s, arguments:)
    end

    # Makes RubyLLM.embed return each of +vectors+ in turn, as an Embedding.
    # A vector of numbers answers every text of an array; an array of
    # vectors gives one to each text.
    #
    #   stub_embed [0.1, 0.2, 0.3]
    #   stub_embed [[0.1, 0.2], [0.3, 0.4]]
    #
    def stub_embed(*vectors)
      stub_operation(:embed, vectors)
    end

    # Makes RubyLLM.paint return an Image of each of +images+ in turn: a
    # path, Pathname, or IO, or an array of them for a request that makes
    # several.
    #
    #   stub_paint file_fixture("sunset.png")
    #
    def stub_paint(*images)
      stub_operation(:paint, images)
    end

    # Makes RubyLLM.animate and RubyLLM.animate_later finish at once with a
    # Video of each of +videos+ in turn, given as a path, Pathname, or IO.
    #
    #   stub_animate file_fixture("boat.mp4")
    #
    def stub_animate(*videos)
      stub_operation(:animate, videos)
    end

    # Makes RubyLLM.speak return a Speech of each of +recordings+ in turn,
    # given as a path, Pathname, or IO. A block receives the audio as one
    # SpeechChunk.
    #
    #   stub_speak file_fixture("welcome.mp3")
    #
    def stub_speak(*recordings)
      stub_operation(:speak, recordings)
    end

    # Makes RubyLLM.transcribe return a Transcription of each of +texts+ in
    # turn. A block receives the text word by word.
    #
    #   stub_transcribe "Let's move the launch to Tuesday."
    #
    def stub_transcribe(*texts)
      stub_operation(:transcribe, texts)
    end

    # Makes RubyLLM.ocr return an OCR of each of +documents+ in turn: the
    # Markdown of a page, or an array with the Markdown of each page.
    #
    #   stub_ocr "# Invoice\n\nTotal: 42 EUR"
    #   stub_ocr ["# Page one", "# Page two"]
    #
    def stub_ocr(*documents)
      stub_operation(:ocr, documents)
    end

    # Makes RubyLLM.moderate return a Moderation with each of +verdicts+ in
    # turn, for every input: +false+ for a clean input, +true+ for a
    # flagged one, or the names of the categories it is flagged for.
    #
    #   stub_moderate false
    #   stub_moderate "harassment"
    #   stub_moderate %w[violence self-harm]
    #
    def stub_moderate(*verdicts)
      stub_operation(:moderate, verdicts)
    end

    # Makes RubyLLM.rerank return a Rerank from each of +scores+ in turn:
    # one score for each document, in the order they were given. Results
    # come back most relevant first, and +top_n:+ applies.
    #
    #   stub_rerank [0.1, 0.9, 0.4]
    #
    def stub_rerank(*scores)
      stub_operation(:rerank, scores)
    end

    # Makes RubyLLM.judge and Judge subclasses return a Judgment from each
    # of +answers+ in turn, a Hash from question name to its answer: a
    # probability, an option of a choice, or the index of a score's level.
    # A question left out gets a probability of 0.0, the first option, or
    # the first level.
    #
    #   stub_judge urgent: 0.9, department: :billing, frustration: 2
    #
    def stub_judge(*answers)
      stub_operation(:judge, answers)
    end

    # Makes RubyLLM.research and RubyLLM.research_later finish at once with
    # each of +reports+ in turn as the job's Message.
    #
    #   stub_research "Three competitors launched in 2026."
    #
    def stub_research(*reports)
      stub_operation(:research, reports)
    end

    # Fails the test with StrayRequestError when a request would reach a
    # provider, because nothing stubs it. Call it in +setup+, or in an
    # RSpec +before+ hook, to keep a suite from calling real APIs; leave it
    # out of tests that replay recorded responses.
    #
    #   setup { prevent_stray_requests }
    #
    def prevent_stray_requests
      Script.prevent_strays
    end

    # Returns every Request this test made through one of the operations
    # that have a stub, stubbed or not, oldest first. The request assertions
    # look at the same list.
    #
    #   llm_requests.last.options[:schema]
    #
    def llm_requests
      Script.requests
    end

    # Asserts that +number+ requests were made, in the block when one is
    # given or in the test so far otherwise. +only:+ counts the requests of
    # one operation, or of an array of them.
    #
    #   assert_llm_requests 2
    #   assert_llm_requests(1, only: :embed) { Document.create!(body: "Ruby") }
    #
    def assert_llm_requests(number, only: nil, &)
      requests = requests_made(&)
      requests = requests.select { |request| Array(only).include?(request.operation) } if only
      kind = "#{Array(only).join(' or ')} " if only
      llm_assert requests.size == number,
                 "Expected #{number} #{kind}requests, got #{requests.size}: #{requests.inspect}"
    end

    # Asserts that no request was made, in the block when one is given.
    # Takes +only:+ like #assert_llm_requests.
    #
    #   assert_no_llm_requests { Document.create!(body: "") }
    #
    def assert_no_llm_requests(only: nil, &)
      assert_llm_requests(0, only:, &)
    end

    # Asserts that an +operation+ request matching +expected+ was made, in
    # the block when one is given, and returns it. Each expected value
    # matches +model+, +provider+, +input+, or an option of the same name
    # with <tt>===</tt>, so a Regexp, a class, or a lambda works too.
    #
    #   assert_llm_requested :embed, input: "Ruby", dimensions: 512
    #   assert_llm_requested :chat, model: /claude/, temperature: 0.2
    #   assert_llm_requested :paint, input: /sunset/, size: "1024x1024"
    #
    def assert_llm_requested(operation, **expected, &)
      requests = requests_made(&)
      match = requests.find { |request| request.matches?(operation, expected) }
      llm_assert match, "Expected a #{operation} request matching #{expected.inspect}, got: #{requests.inspect}"
      match
    end

    private

    def stub_operation(operation, results)
      raise ArgumentError, "Give stub_#{operation} at least one result" if results.empty?

      Script.stub(operation, results)
    end

    def requests_made
      return llm_requests unless block_given?

      before = llm_requests.size
      yield
      llm_requests.drop(before)
    end

    def llm_assert(passed, message)
      return assert(passed, message) if respond_to?(:assert)

      raise ::RSpec::Expectations::ExpectationNotMetError, message unless passed
    end
  end
end
