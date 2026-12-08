# frozen_string_literal: true

require 'spec_helper'
require 'aws-eventstream'

RSpec.describe RubyLLM::Protocols::Converse::Streaming do
  let(:streaming) do
    Object.new.tap do |object|
      object.extend(RubyLLM::Protocol::Streaming)
      object.extend(RubyLLM::Protocols::Converse::Chat)
      object.extend(described_class)
      object.define_singleton_method(:config) { RubyLLM.config }
      object.instance_variable_set(:@model, instance_double(RubyLLM::Model, id: 'bedrock-test-model'))
      object.define_singleton_method(:escape_model_id) { |id| id.to_s.gsub('/', '%2F') }
      object.define_singleton_method(:parse_error) { |response| response.body['message'] }
    end
  end

  it 'rejects different content blocks that reuse a tool call ID' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new

    expect do
      2.times do |index|
        event = { 'contentBlockIndex' => index,
                  'start' => { 'toolUse' => { 'toolUseId' => 'call_1', 'name' => 'weather' } } }
        accumulator.add(streaming.send(:build_chunk, event))
      end
    end.to raise_error(RubyLLM::Error, /Duplicate tool call ID in one response/)
  end

  it 'matches interleaved tool arguments to their content blocks' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    2.times do |index|
      event = { 'contentBlockStart' => { 'contentBlockIndex' => index,
                                         'start' => { 'toolUse' => { 'toolUseId' => "call_#{index}",
                                                                     'name' => 'weather' } } } }
      accumulator.add(streaming.send(:build_chunk, event))
    end
    %w[Paris London].each_with_index do |city, index|
      event = { 'contentBlockDelta' => { 'contentBlockIndex' => index,
                                         'delta' => { 'toolUse' => { 'input' => JSON.generate(city:) } } } }
      accumulator.add(streaming.send(:build_chunk, event))
    end

    calls = accumulator.to_message(nil).tool_calls
    expect(calls.fetch('call_0').arguments).to eq('city' => 'Paris')
    expect(calls.fetch('call_1').arguments).to eq('city' => 'London')
  end

  it 'extracts thinking text from Bedrock Converse Stream reasoningContent deltas' do
    event = {
      'contentBlockDelta' => {
        'delta' => {
          'reasoningContent' => {
            'text' => 'thinking text'
          }
        }
      }
    }

    chunk = streaming.send(:build_chunk, event)

    expect(chunk.thinking.text).to eq('thinking text')
  end

  it 'appends streamed reasoning text to its block in place' do
    stream = RubyLLM::Protocols::Converse::ThinkingStream.new
    delta = ->(text) { { 'contentBlockIndex' => 0, 'delta' => { 'reasoningContent' => { 'text' => text } } } }
    read_text = -> { stream.raw_reasoning.dig('converse', 0, 'reasoningContent', 'reasoningText', 'text') }
    stream.add('contentBlockDelta' => delta.call('Let'))
    text = read_text.call
    stream.add('contentBlockDelta' => delta.call(' me think'))

    expect(read_text.call).to be(text).and eq('Let me think')
  end

  it 'extracts thinking signatures from Bedrock Converse Stream reasoningContent deltas' do
    event = {
      'contentBlockDelta' => {
        'delta' => {
          'reasoningContent' => {
            'signature' => 'thinking-signature'
          }
        }
      }
    }

    chunk = streaming.send(:build_chunk, event)

    expect(chunk.thinking.text).to eq('')
    expect(chunk.thinking.signature).to eq('thinking-signature')
  end

  describe 'citations' do
    let(:citation) do
      { 'title' => 'facts.txt', 'sourceContent' => [{ 'text' => 'Matz created Ruby in 1995' }],
        'location' => { 'documentChar' => { 'documentIndex' => 0, 'start' => 0, 'end' => 25 } } }
    end
    let(:events) do
      [{ 'contentBlockIndex' => 0, 'delta' => { 'citation' => citation } },
       { 'contentBlockIndex' => 0, 'delta' => { 'text' => 'Matz made ' } },
       { 'contentBlockIndex' => 0, 'delta' => { 'text' => 'Ruby.' } },
       { 'contentBlockIndex' => 0 },
       { 'contentBlockIndex' => 1, 'delta' => { 'text' => ' ' } },
       { 'contentBlockIndex' => 1 },
       { 'contentBlockIndex' => 2, 'delta' => { 'citation' => citation } },
       { 'contentBlockIndex' => 2, 'delta' => { 'text' => 'It dates from 1995.' } },
       { 'contentBlockIndex' => 2 },
       { 'stopReason' => 'end_turn' }]
    end

    it 'streams a citation once the text it supports is complete' do
      chunks = events.first(4).map { |event| streaming.send(:build_chunk, event) }

      expect(chunks.first(3).flat_map(&:citations)).to be_empty
      expect(chunks.last.citations.map(&:to_h)).to eq(
        [{ title: 'facts.txt', cited_text: 'Matz created Ruby in 1995', start_index: 0, end_index: 15,
           source_index: 0 }]
      )
    end

    it 'gives streamed citations the spans of the complete response' do
      complete = streaming.send(:parse_completion_body, {
                                  'stopReason' => 'end_turn', 'usage' => {},
                                  'output' => { 'message' => { 'content' => [
                                    { 'citationsContent' => { 'content' => [{ 'text' => 'Matz made Ruby.' }],
                                                              'citations' => [citation] } },
                                    { 'text' => ' ' },
                                    { 'citationsContent' => { 'content' => [{ 'text' => 'It dates from 1995.' }],
                                                              'citations' => [citation] } }
                                  ] } }
                                }, raw: nil)
      accumulator = RubyLLM::Protocol::StreamAccumulator.new
      events.each { |event| accumulator.add(streaming.send(:build_chunk, event)) }
      streamed = accumulator.to_message(nil)

      expect(streamed.citations.map(&:text)).to eq(['Matz made Ruby.', 'It dates from 1995.'])
      expect(streamed.citations.map(&:to_h)).to eq(complete.citations.map(&:to_h))
    end

    it 'streams the citations of a block left open when the message stops' do
      event = { 'contentBlockIndex' => 3, 'delta' => { 'citation' => {
        'location' => { 'web' => { 'url' => 'https://ruby-lang.org', 'domain' => 'ruby-lang.org' } }
      } } }

      pending = streaming.send(:build_chunk, event)
      stopped = streaming.send(:build_chunk, { 'stopReason' => 'end_turn' })

      expect(pending.citations).to be_empty
      expect(stopped.citations.map(&:to_h)).to eq([{ url: 'https://ruby-lang.org' }])
    end
  end

  it 'reports server tool starts without treating them as function calls' do
    start_event = {
      'contentBlockIndex' => 0,
      'start' => {
        'toolUse' => { 'name' => 'nova_grounding', 'toolUseId' => 'tooluse_1', 'type' => 'server_tool_use' }
      }
    }
    delta_event = {
      'contentBlockIndex' => 0,
      'delta' => { 'toolUse' => { 'input' => '{"query":"ruby"}' } }
    }
    result_event = {
      'contentBlockIndex' => 1,
      'start' => {
        'toolResult' => { 'status' => 'success', 'toolUseId' => 'tooluse_1', 'type' => 'nova_grounding_result' }
      }
    }

    start_chunk = streaming.send(:build_chunk, start_event)
    delta_chunk = streaming.send(:build_chunk, delta_event)
    result_chunk = streaming.send(:build_chunk, result_event)

    expect(start_chunk.tool_calls).to be_empty
    expect(start_chunk.server_tool_calls.map(&:type)).to eq(['server_tool_use'])
    expect(start_chunk.server_tool_calls.first.name).to eq('nova_grounding')
    expect(delta_chunk.tool_calls).to be_empty
    expect(result_chunk.server_tool_calls.map(&:type)).to eq(['nova_grounding_result'])
  end

  it 'completes a server tool call with its streamed input when its block stops' do
    tool_use = { 'name' => 'nova_code_interpreter', 'toolUseId' => 'tooluse_1', 'type' => 'server_tool_use' }
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    [{ 'start' => { 'toolUse' => tool_use } },
     { 'delta' => { 'toolUse' => { 'input' => '{"snippet":' } } },
     { 'delta' => { 'toolUse' => { 'input' => '"1+1"}' } } },
     {}].each { |event| accumulator.add(streaming.send(:build_chunk, { 'contentBlockIndex' => 0, **event })) }
    message = accumulator.to_message(nil)

    expect(message.tool_calls).to be_empty
    expect(message.server_tool_calls.map(&:input)).to eq([{ 'snippet' => '1+1' }])
  end

  it 'keeps redacted thinking distinct from omitted thinking' do
    event = {
      'contentBlockDelta' => {
        'delta' => {
          'reasoningContent' => {
            'redactedContent' => 'redacted-thinking'
          }
        }
      }
    }

    chunk = streaming.send(:build_chunk, event)

    expect(chunk.thinking.text).to be_nil
    expect(chunk.thinking.signature).to eq('redacted-thinking')
  end

  it 'normalizes stopReason from messageStop events' do
    event = {
      'messageStop' => {
        'stopReason' => 'max_tokens'
      }
    }

    chunk = streaming.send(:build_chunk, event)

    expect(chunk.finish_reason).to eq(:max_tokens)
  end

  it 'extracts thinking tokens from nested usage output token details' do
    event = {
      'metadata' => {
        'usage' => {
          'inputTokens' => 10,
          'outputTokens' => 5,
          'outputTokensDetails' => { 'reasoningTokens' => 7 }
        }
      }
    }

    chunk = streaming.send(:build_chunk, event)

    expect(chunk.tokens.thinking).to eq(7)
  end

  it 'accumulates Bedrock Converse Stream thinking deltas into the final message' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    text_event = {
      'contentBlockDelta' => {
        'delta' => {
          'reasoningContent' => {
            'text' => 'thinking text'
          }
        }
      }
    }
    signature_event = {
      'contentBlockDelta' => {
        'delta' => {
          'reasoningContent' => {
            'signature' => 'thinking-signature'
          }
        }
      }
    }

    accumulator.add(streaming.send(:build_chunk, text_event))
    accumulator.add(streaming.send(:build_chunk, signature_event))
    message = accumulator.to_message(nil)

    expect(message.thinking.text).to eq('thinking text')
    expect(message.thinking.signature).to eq('thinking-signature')
  end

  it 'preserves omitted thinking through stream accumulation' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    event = {
      'contentBlockDelta' => {
        'delta' => {
          'reasoningContent' => {
            'signature' => 'thinking-signature'
          }
        }
      }
    }

    accumulator.add(streaming.send(:build_chunk, event))

    expect(accumulator.to_message(nil).thinking.text).to eq('')
  end

  describe '#stream_url' do
    it 'escapes the model id into the converse-stream path' do
      expect(streaming.send(:stream_url)).to eq('/model/bedrock-test-model/converse-stream')
    end
  end

  describe 'error events' do
    it 'raises the mapped error for each Bedrock exception frame' do
      {
        'throttlingException' => RubyLLM::RateLimitError,
        'validationException' => RubyLLM::BadRequestError,
        'accessDeniedException' => RubyLLM::UnauthorizedError,
        'unrecognizedClientException' => RubyLLM::UnauthorizedError,
        'serviceUnavailableException' => RubyLLM::ServiceUnavailableError,
        'internalServerException' => RubyLLM::ServerError
      }.each do |key, error_class|
        expect do
          streaming.send(:build_chunk, { key => { 'message' => 'nope' } })
        end.to raise_error(error_class, /nope/)
      end
    end

    it 'falls back to the exception name when the frame carries no message' do
      expect do
        streaming.send(:build_chunk, { 'validationException' => {} })
      end.to raise_error(RubyLLM::BadRequestError, /validationException/)
    end

    it 'raises for a typed error event' do
      expect do
        streaming.send(:build_chunk, { 'type' => 'error', 'error' => { 'message' => 'stream broke' } })
      end.to raise_error(RubyLLM::ServerError, /stream broke/)
    end

    it 'uses a default message for a typed error event with no detail' do
      expect do
        streaming.send(:build_chunk, { 'type' => 'error' })
      end.to raise_error(RubyLLM::ServerError, /Bedrock streaming error/)
    end
  end

  describe '#parse_stream_chunk with a body that is not an event stream' do
    def parse(body)
      streaming.send(:parse_stream_chunk, streaming.send(:event_stream_decoder), body,
                     {}) { nil }
    end

    it 'raises the message of the JSON error Faraday 1 passes through' do
      expect { parse('{"message":"The security token included in the request is expired"}') }
        .to raise_error(RubyLLM::Error, /security token included in the request is expired/)
    end

    it 'reads an error given as a bare string' do
      expect { parse('{"error":"stream broke"}') }.to raise_error(RubyLLM::Error, /stream broke/)
    end

    it 'falls back when the JSON is not an object' do
      expect { parse('["stream", "broke", "as", "a", "list"]') }
        .to raise_error(RubyLLM::Error, /Bedrock streaming error/)
    end

    it 'raises a RubyLLM error for bytes it cannot read' do
      expect { parse('not json and not an event stream') }
        .to raise_error(RubyLLM::Error, 'Bedrock returned an unreadable event stream')
    end
  end

  describe '#json_error_body?' do
    def classify(*chunks)
      state = RubyLLM::Protocol::Streaming::StreamState.new
      chunks.map { |chunk| streaming.send(:json_error_body?, chunk, state) }
    end

    it 'keeps a JSON body that arrives in pieces as JSON' do
      expect(classify(" \r\n", '{"mess', 'age":"Too many requests"}')).to eq([nil, true, true])
    end

    it 'keeps a frame whose zero bytes arrive alone as an event stream' do
      expect(classify("\0\0\0".b, "{\0\0\0\x10".b)).to eq([false, false])
    end
  end

  describe '#handle_non_eventstream_error_chunk' do
    it 'raises on an SSE error frame' do
      chunk = "event: error\ndata: {\"message\":\"stream broke\"}\n\n"

      expect { streaming.send(:handle_non_eventstream_error_chunk, chunk) }.to raise_error(
        RubyLLM::ServerError, /stream broke/
      )
    end

    it 'ignores an SSE error frame with no data line' do
      expect { streaming.send(:handle_non_eventstream_error_chunk, "event: error\n\n") }.not_to raise_error
    end

    it 'raises on a bare JSON error body' do
      expect do
        streaming.send(:handle_non_eventstream_error_chunk, '{"error":{"message":"stream broke"}}')
      end.to raise_error(RubyLLM::ServerError, /stream broke/)
    end

    it 'ignores an ordinary binary frame' do
      expect { streaming.send(:handle_non_eventstream_error_chunk, "\x00\x01event") }.not_to raise_error
    end

    it 'ignores an error frame that is not valid JSON' do
      expect { streaming.send(:handle_non_eventstream_error_chunk, '{"error": broken') }.not_to raise_error
    end
  end

  describe '#parse_stream_chunk' do
    it 'marks stream progress once a chunk reaches the block' do
      progress = {}
      event = { 'contentBlockDelta' => { 'delta' => { 'text' => 'hi' } } }
      allow(streaming).to receive(:decode_events).and_return([event])

      streaming.send(:parse_stream_chunk, :decoder, 'frame', progress) { |_chunk| nil }

      expect(progress[:started]).to be(true)
    end

    it 'leaves stream progress unmarked when the first frame is an error' do
      progress = {}
      event = { 'throttlingException' => { 'message' => 'slow down' } }
      allow(streaming).to receive(:decode_events).and_return([event])

      expect do
        streaming.send(:parse_stream_chunk, :decoder, 'frame', progress) { |_c| nil }
      end.to raise_error(RubyLLM::RateLimitError)
      expect(progress).to be_empty
    end

    # Real binary frames, prelude lengths and CRCs included, through the real
    # decoder: a mid-stream failure must not pass for the end of the stream.
    it 'fails a stream whose deltas are followed by an error frame' do
      chunk = encoded_frame({ ':message-type' => 'event', ':event-type' => 'contentBlockDelta' },
                            '{"contentBlockIndex":0,"delta":{"text":"partial"}}') +
              encoded_frame({ ':message-type' => 'error', ':error-code' => 'ModelStreamErrorException',
                              ':error-message' => 'stream failed' }, '')
      yielded = []

      expect do
        streaming.send(:parse_stream_chunk, Aws::EventStream::Decoder.new, chunk,
                       {}) { |event| yielded << streaming.send(:build_chunk, event).content }
      end.to raise_error(RubyLLM::ServerError, /ModelStreamErrorException: stream failed/)
      expect(yielded).to eq(['partial'])
    end

    def encoded_frame(headers, payload)
      message = Aws::EventStream::Message.new(
        headers: headers.transform_values { |value| Aws::EventStream::HeaderValue.new(value:, type: 'string') },
        payload: StringIO.new(payload)
      )
      Aws::EventStream::Encoder.new.encode_message(message)
    end
  end

  describe '#handle_failed_stream' do
    it 'ignores a chunk that is not valid JSON' do
      expect { streaming.send(:handle_failed_stream, 'not json', {}) }.not_to raise_error
    end

    it 'raises the parsed error' do
      env = Faraday::Env.from(status: 403)

      expect do
        streaming.send(:handle_failed_stream, '{"message":"denied"}', env)
      end.to raise_error(RubyLLM::ForbiddenError, /denied/)
    end

    it 'raises the parsed error when the body arrives across two reads' do
      env = Faraday::Env.from(status: 403)
      body = '{"message":"The security token is invalid."}'
      streaming.send(:handle_failed_stream, body[0, 20], env)

      expect do
        streaming.send(:handle_failed_stream, body[20..], env)
      end.to raise_error(RubyLLM::ForbiddenError, /The security token is invalid/)
    end
  end

  describe '#decode_event_payload' do
    it 'unwraps a base64 bytes envelope' do
      payload = { 'bytes' => Base64.strict_encode64({ 'contentBlockDelta' => {} }.to_json) }.to_json

      expect(streaming.send(:decode_event_payload, payload)).to eq('contentBlockDelta' => {})
    end

    it 'returns nil for an undecodable payload' do
      allow(RubyLLM.logger).to receive(:debug)

      expect(streaming.send(:decode_event_payload, 'not json')).to be_nil
    end
  end

  describe '#decode_events' do
    def frame_decoder(payload, headers: {})
      frame = Struct.new(:headers, :payload).new(headers, StringIO.new(payload))
      frames = [[frame, true]]
      decoder = Object.new
      decoder.define_singleton_method(:decode_chunk) { |_chunk = nil| frames.shift }
      decoder
    end

    it 'logs the event keys when stream debugging is on' do
      decoder = frame_decoder({ 'messageStop' => {} }.to_json)
      allow(RubyLLM.config).to receive(:log_stream_debug).and_return(true)
      allow(RubyLLM.logger).to receive(:debug)

      events = streaming.send(:decode_events, decoder, 'frame')

      expect(events).to eq([{ 'messageStop' => {} }])
      expect(RubyLLM.logger).to have_received(:debug)
    end

    # ConverseStream reports modeled errors after the 200, with the type in the
    # frame headers and a bare message as the payload.
    it 'rewraps an exception frame under its exception type' do
      decoder = frame_decoder(
        { 'message' => 'Too many requests' }.to_json,
        headers: { ':message-type' => 'exception', ':exception-type' => 'throttlingException' }
      )

      events = streaming.send(:decode_events, decoder, 'frame')

      expect(events).to eq([{ 'throttlingException' => { 'message' => 'Too many requests' } }])
    end

    it 'reads header values that wrap their string' do
      header = Struct.new(:value)
      decoder = frame_decoder(
        { 'message' => 'Bad input' }.to_json,
        headers: {
          ':message-type' => header.new('exception'),
          ':exception-type' => header.new('validationException')
        }
      )

      events = streaming.send(:decode_events, decoder, 'frame')

      expect(events).to eq([{ 'validationException' => { 'message' => 'Bad input' } }])
    end

    # Failures the API does not model arrive as an error frame with an empty
    # payload, which used to decode to nothing and end the stream clean.
    it 'rewraps an error frame under its code and message headers' do
      decoder = frame_decoder(
        '',
        headers: { ':message-type' => 'error', ':error-code' => 'InternalStreamException',
                   ':error-message' => 'connection reset' }
      )

      events = streaming.send(:decode_events, decoder, 'frame')

      expect(events).to eq(
        [{ 'type' => 'error', 'error' => { 'message' => 'InternalStreamException: connection reset' } }]
      )
      expect { streaming.send(:build_chunk, events.first) }
        .to raise_error(RubyLLM::ServerError, /InternalStreamException: connection reset/)
    end

    it 'still raises for an error frame that names nothing' do
      decoder = frame_decoder('', headers: { ':message-type' => 'error' })

      events = streaming.send(:decode_events, decoder, 'frame')

      expect { streaming.send(:build_chunk, events.first) }
        .to raise_error(RubyLLM::ServerError, /Bedrock streaming error/)
    end

    it 'keeps an unparseable exception payload as its message' do
      allow(RubyLLM.logger).to receive(:debug)
      decoder = frame_decoder(
        'not json',
        headers: { ':message-type' => 'exception', ':exception-type' => 'throttlingException' }
      )

      events = streaming.send(:decode_events, decoder, 'frame')

      expect(events).to eq([{ 'throttlingException' => { 'message' => 'not json' } }])
    end
  end

  describe 'thinking signatures on content block starts' do
    it 'reads the signature out of reasoningText' do
      event = {
        'contentBlockStart' => {
          'start' => { 'reasoningContent' => { 'reasoningText' => { 'signature' => 'sig' } } }
        }
      }

      thinking = streaming.send(:build_chunk, event).thinking

      expect(thinking.text).to eq('')
      expect(thinking.signature).to eq('sig')
    end

    it 'falls back to redacted content' do
      event = {
        'contentBlockStart' => { 'start' => { 'reasoningContent' => { 'redactedContent' => 'redacted' } } }
      }

      expect(streaming.send(:build_chunk, event).thinking.signature).to eq('redacted')
    end

    it 'reports no signature when the start carries neither' do
      event = { 'contentBlockStart' => { 'start' => { 'reasoningContent' => {} } } }

      expect(streaming.send(:build_chunk, event).thinking).to be_nil
    end
  end

  describe 'tool call frames' do
    it 'reads a tool call out of a content block start' do
      event = {
        'contentBlockStart' => {
          'contentBlockIndex' => 0,
          'start' => { 'toolUse' => { 'toolUseId' => 'call_1', 'name' => 'lookup' } }
        }
      }

      tool_calls = streaming.send(:build_chunk, event).tool_calls

      expect(tool_calls[0]).to have_attributes(id: nil, provider_call_id: 'call_1', name: 'lookup', arguments: {})
    end

    it 'reads argument fragments out of a delta' do
      event = { 'contentBlockDelta' => { 'delta' => { 'toolUse' => { 'input' => '{"q":' } } } }

      expect(streaming.send(:build_chunk, event).tool_calls[nil].arguments).to eq('{"q":')
    end

    it 'reports no tool calls for a start frame without a toolUse' do
      event = { 'contentBlockStart' => { 'start' => {} } }

      expect(streaming.send(:build_chunk, event).tool_calls).to be_empty
    end
  end

  describe '#normalized_delta' do
    it 'parses a JSON string delta' do
      expect(streaming.send(:normalized_delta, { 'delta' => '{"text":"hi"}' })).to eq('text' => 'hi')
    end

    it 'treats an empty string delta as no delta' do
      expect(streaming.send(:normalized_delta, { 'delta' => '' })).to eq({})
    end

    it 'treats an unparseable string delta as no delta' do
      expect(streaming.send(:normalized_delta, { 'delta' => '{broken' })).to eq({})
    end
  end

  it 'raises when the stream closes before messageStop' do
    allow(streaming).to receive(:stream_events) do |*, &block|
      block.call('contentBlockIndex' => 0, 'delta' => { 'text' => 'Hel' })
      nil
    end

    expect { streaming.send(:stream_response, {}) { |_chunk| nil } }
      .to raise_error(RubyLLM::ConnectionError, 'Provider stream ended before completion')
  end

  it 'checks each stream on its own' do
    text = { 'contentBlockIndex' => 0, 'delta' => { 'text' => 'Hel' } }
    streams = [[text, { 'messageStop' => { 'stopReason' => 'end_turn' } }], [text]]
    allow(streaming).to receive(:stream_events) do |*, &block|
      streams.shift.each(&block)
      nil
    end
    streaming.send(:stream_response, {}) { |_chunk| nil }

    expect { streaming.send(:stream_response, {}) { |_chunk| nil } }
      .to raise_error(RubyLLM::ConnectionError, 'Provider stream ended before completion')
  end

  it 'raises the empty stream error for a stream with no events' do
    allow(streaming).to receive(:stream_events).and_return(nil)

    expect { streaming.send(:stream_response, {}) { |_chunk| nil } }.to raise_error(RubyLLM::Error) { |error|
      expect([error.class, error.message]).to eq([RubyLLM::Error, 'Provider returned no stream events'])
    }
  end

  describe 'retried attempts in stream_response' do
    before { stub_const('Faraday::VERSION', '2.0.0') }

    def event_frame(type, payload)
      headers = { ':message-type' => 'event', ':event-type' => type }
      message = Aws::EventStream::Message.new(
        headers: headers.transform_values { |value| Aws::EventStream::HeaderValue.new(value:, type: 'string') },
        payload: StringIO.new(payload.to_json)
      )
      Aws::EventStream::Encoder.new.encode_message(message)
    end

    def connection_replaying(*attempts)
      options = Faraday::RequestOptions.new
      request = Struct.new(:headers, :options).new({}, options)
      connection = instance_double(RubyLLM::Transport::Connection)
      allow(connection).to receive(:post) do |_url, _body, **, &block|
        block.call(request)
        attempts.each do |bytes|
          options.context[RubyLLM::Transport::ErrorMiddleware::STREAM_RESET_KEY]&.call
          options.on_data.call(bytes, bytes.bytesize, nil)
        end
        nil
      end
      connection
    end

    it 'decodes a retry without the bytes of a frame the dropped attempt left unfinished' do
      body = event_frame('contentBlockDelta', { 'contentBlockIndex' => 0, 'delta' => { 'text' => 'Hello' } }) +
             event_frame('messageStop', { 'stopReason' => 'end_turn' })
      streaming.instance_variable_set(:@connection, connection_replaying(body.byteslice(0, 7), body))

      message = streaming.send(:stream_response, {}) { |_chunk| nil }

      expect(message.content).to eq('Hello')
    end
  end

  describe 'on_data routing in stream_response' do
    # Captures the on_data proc that stream_response installs on the Faraday
    # request, by faking @connection/@provider/req just enough to run the block.
    let(:captured_on_data) do
      captured = nil
      context = nil
      request_options = Object.new
      request_options.define_singleton_method(:on_data=) { |proc| captured = proc }
      request_options.define_singleton_method(:context) { context }
      request_options.define_singleton_method(:context=) { |value| context = value }
      req = Object.new
      req.define_singleton_method(:headers) { {} }
      req.define_singleton_method(:options) { request_options }

      connection = instance_double(RubyLLM::Transport::Connection)
      allow(connection).to receive(:post) do |_url, _payload, &block|
        block.call(req)
        nil
      end

      provider = double('provider', sign_headers: {}) # rubocop:disable RSpec/VerifiedDoubles

      streaming.instance_variable_set(:@connection, connection)
      streaming.instance_variable_set(:@provider, provider)
      allow(streaming).to receive_messages(event_stream_decoder: :decoder, parse_stream_chunk: nil,
                                           handle_failed_stream: nil, require_finished_stream: nil)
      allow(RubyLLM::Protocol::StreamAccumulator).to receive(:new).and_return(
        instance_double(RubyLLM::Protocol::StreamAccumulator,
                        to_message: RubyLLM::Message.new(role: :assistant, content: ''))
      )

      streaming.send(:stream_response, {})
      captured
    end

    before { stub_const('Faraday::VERSION', '2.0.0') }

    # Faraday 2 with the net_http adapter passes a nil env during streaming
    # (status unknown). Chunks must still be parsed, not dropped as failures.
    it 'parses the chunk when env is nil (status not yet known)' do
      captured_on_data.call('event-frame', 11, nil)

      expect(streaming).to have_received(:parse_stream_chunk).with(:decoder, 'event-frame', anything)
      expect(streaming).not_to have_received(:handle_failed_stream)
    end

    it 'parses the chunk when env reports a 200 status' do
      env = Struct.new(:status).new(200)
      captured_on_data.call('event-frame', 11, env)

      expect(streaming).to have_received(:parse_stream_chunk).with(:decoder, 'event-frame', anything)
      expect(streaming).not_to have_received(:handle_failed_stream)
    end

    it 'routes the chunk to failure handling when env reports a non-200 status' do
      env = Struct.new(:status).new(403)
      captured_on_data.call('error-frame', 11, env)

      expect(streaming).to have_received(:handle_failed_stream).with('error-frame', env)
      expect(streaming).not_to have_received(:parse_stream_chunk)
    end
  end

  it 'raises ToolCallTruncatedError when maxTokens cuts off a tool call' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    [{ 'contentBlockStart' => { 'contentBlockIndex' => 0,
                                'start' => { 'toolUse' => { 'toolUseId' => 'call_1', 'name' => 'move' } } } },
     { 'contentBlockDelta' => { 'contentBlockIndex' => 0,
                                'delta' => { 'toolUse' => { 'input' => '{"from":"a.txt","to":' } } } },
     { 'messageStop' => { 'stopReason' => 'max_tokens' } }].each do |event|
      accumulator.add(streaming.send(:build_chunk, event))
    end

    expect { accumulator.to_message(nil) }.to raise_error(RubyLLM::ToolCallTruncatedError)
  end
end
