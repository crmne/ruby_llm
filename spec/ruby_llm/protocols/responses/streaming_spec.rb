# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Responses::Streaming do
  let(:protocol) do
    RubyLLM::Protocols::Responses.allocate.tap { |protocol| protocol.instance_variable_set(:@config, RubyLLM.config) }
  end

  def build_chunk(data)
    protocol.send(:build_chunk, data)
  end

  it 'keeps the raw output when a streamed function_call carries a tool-search namespace' do
    item = { 'type' => 'function_call', 'call_id' => 'c1', 'name' => 'weather_lookup', 'arguments' => '{}',
             'namespace' => 'weather_lookup' }
    response = { 'output' => [item], 'status' => 'completed' }
    chunk = build_chunk({ 'type' => 'response.completed', 'response' => response })

    expect(chunk.raw_content).to eq([item])
  end

  it 'keeps the namespace while accumulating function arguments' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    item = { 'type' => 'function_call', 'call_id' => 'c1', 'name' => 'lookup',
             'namespace' => 'crm', 'arguments' => '' }
    accumulator.add(build_chunk({ 'type' => 'response.output_item.added', 'output_index' => 0, 'item' => item }))
    accumulator.add(build_chunk({ 'type' => 'response.function_call_arguments.delta', 'output_index' => 0,
                                  'delta' => '{}' }))

    call = accumulator.to_message(nil).tool_calls.values.first
    expect(call.namespace).to eq('crm')
    expect(call.arguments).to eq({})
  end

  it 'keeps the raw output when a streamed response holds several reasoning items' do
    output = [
      { 'type' => 'reasoning', 'id' => 'rs_1', 'encrypted_content' => 'first', 'summary' => [] },
      { 'type' => 'message', 'content' => [{ 'type' => 'output_text', 'text' => 'Checking.' }] },
      { 'type' => 'reasoning', 'id' => 'rs_2', 'encrypted_content' => 'second', 'summary' => [] }
    ]
    chunk = build_chunk({ 'type' => 'response.completed',
                          'response' => { 'output' => output, 'status' => 'completed' } })

    expect(chunk.raw_content).to eq(output)
  end

  it 'keeps the phase of a streamed message without its raw output' do
    output = [
      { 'type' => 'reasoning', 'id' => 'rs_1', 'encrypted_content' => 'only', 'summary' => [] },
      { 'type' => 'message', 'role' => 'assistant', 'phase' => 'commentary',
        'content' => [{ 'type' => 'output_text', 'text' => 'Checking.' }] }
    ]
    chunk = build_chunk({ 'type' => 'response.completed',
                          'response' => { 'output' => output, 'status' => 'completed' } })

    expect(chunk.phase).to eq('commentary')
    expect(chunk.raw_content).to be_nil
  end

  it 'streams output text deltas as content' do
    chunk = build_chunk({ 'type' => 'response.output_text.delta', 'delta' => 'Hel' })

    expect(chunk.content).to eq('Hel')
  end

  def text_part_added(output_index, content_index = 0)
    { 'type' => 'response.content_part.added', 'output_index' => output_index, 'content_index' => content_index,
      'part' => { 'type' => 'output_text', 'text' => '' } }
  end

  def text_delta(output_index, delta, content_index = 0)
    { 'type' => 'response.output_text.delta', 'output_index' => output_index, 'content_index' => content_index,
      'delta' => delta }
  end

  def streamed_content(events)
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    events.each { |event| accumulator.add(build_chunk(event)) }
    accumulator.to_message(nil).content
  end

  it 'separates the text of a later message item from the one before it' do
    events = [text_part_added(0), text_delta(0, 'Checking.'), text_part_added(1), text_delta(1, '## Answer')]

    expect(streamed_content(events)).to eq("Checking.\n\n## Answer")
  end

  it 'starts the first text part without a separator' do
    chunk = build_chunk(text_part_added(0))

    expect(chunk.content).to be_nil
  end

  it 'joins the text parts of one message item without a separator' do
    events = [text_part_added(0), text_delta(0, 'Hello'), text_part_added(0, 1), text_delta(0, ' world', 1)]

    expect(streamed_content(events)).to eq('Hello world')
  end

  it 'separates only the items that carry text' do
    events = [
      { 'type' => 'response.output_item.added', 'output_index' => 0, 'item' => { 'type' => 'message' } },
      { 'type' => 'response.output_item.added', 'output_index' => 1, 'item' => { 'type' => 'reasoning' } },
      { 'type' => 'response.content_part.added', 'output_index' => 1, 'content_index' => 0,
        'part' => { 'type' => 'reasoning_text', 'text' => '' } },
      { 'type' => 'response.output_item.added', 'output_index' => 2, 'item' => { 'type' => 'message' } },
      text_part_added(2), text_delta(2, '## Answer')
    ]

    expect(streamed_content(events)).to eq('## Answer')
  end

  it 'places citations of a later message item past the separator' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    events = [
      text_part_added(0), text_delta(0, 'Café. '),
      text_part_added(1), text_delta(1, 'Read '), text_part_added(1, 1), text_delta(1, 'Ruby', 1),
      { 'type' => 'response.output_text.annotation.added', 'output_index' => 1, 'content_index' => 1,
        'annotation' => { 'type' => 'url_citation', 'url' => 'https://ruby-lang.org',
                          'start_index' => 0, 'end_index' => 4 } }
    ]

    events.each { |event| accumulator.add(build_chunk(event)) }
    message = accumulator.to_message(nil)
    citation = message.citations.first

    expect(citation).to have_attributes(start_index: 13, end_index: 17)
    expect(message.content[citation.start_index...citation.end_index]).to eq('Ruby')
  end

  it 'starts every stream without a separator' do
    allow(protocol).to receive(:stream_events) do |*, &block|
      [text_part_added(0), text_delta(0, 'Checking.'), text_part_added(1), text_delta(1, 'Ruby'),
       { 'type' => 'response.completed' }].each(&block)
      nil
    end

    2.times do
      expect(protocol.send(:stream_response, {}, &:itself).content).to eq("Checking.\n\nRuby")
    end
  end

  it 'streams refusal deltas as content' do
    chunk = build_chunk({ 'type' => 'response.refusal.delta', 'delta' => 'I cannot help' })

    expect(chunk.content).to eq('I cannot help')
  end

  it 'streams file citations with their source identities' do
    chunk = build_chunk({
                          'type' => 'response.output_text.annotation.added',
                          'annotation' => { 'type' => 'file_citation', 'file_id' => 'file_facts',
                                            'filename' => 'facts.pdf', 'index' => 0 }
                        })

    expect(chunk.citations.first).to have_attributes(source_id: 'file_facts', title: 'facts.pdf', source_index: 0)
  end

  it 'keeps streamed citation positions across output parts without duplicating final annotations' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    annotation = { 'type' => 'container_file_citation', 'container_id' => 'container_1',
                   'file_id' => 'file_report', 'filename' => 'report.txt', 'start_index' => 0, 'end_index' => 4 }
    events = [
      text_part_added(0), text_delta(0, 'Café. '),
      text_part_added(1), text_delta(1, 'Read '), text_part_added(1, 1), text_delta(1, 'Ruby', 1),
      { 'type' => 'response.output_text.annotation.added', 'output_index' => 1, 'content_index' => 1,
        'annotation' => annotation },
      { 'type' => 'response.completed', 'response' => { 'status' => 'completed', 'output' => [
        { 'type' => 'message', 'content' => [{ 'type' => 'output_text', 'text' => 'Café. ' }] },
        { 'type' => 'message', 'content' => [
          { 'type' => 'output_text', 'text' => 'Read ' },
          { 'type' => 'output_text', 'text' => 'Ruby', 'annotations' => [annotation] }
        ] }
      ] } }
    ]

    events.each { |event| accumulator.add(build_chunk(event)) }
    citations = accumulator.to_message(nil).citations

    expect(citations.length).to eq(1)
    expect(citations.first).to have_attributes(source_id: 'file_report', start_index: 13, end_index: 17, text: 'Ruby')
  end

  [true, false].each do |incremental|
    it "places final citations against emitted text with incremental annotations #{incremental}" do
      tail = "\u{E200}cite\u{E202}turn0search0\u{E201}. Ruby"
      raw = "Read #{tail}"
      annotation = { 'type' => 'url_citation', 'url' => 'https://ruby-lang.org',
                     'start_index' => raw.index('Ruby'), 'end_index' => raw.length }
      part = { 'type' => 'output_text', 'text' => raw, 'annotations' => [annotation] }
      events = [text_part_added(1), text_delta(1, 'Read '), text_delta(1, tail)]
      if incremental
        events << { 'type' => 'response.output_text.annotation.added', 'output_index' => 1,
                    'annotation' => annotation }
      end
      output = [{ 'type' => 'reasoning' }, { 'type' => 'message', 'content' => [part] }]
      events << { 'type' => 'response.output_text.done', 'output_index' => 1 }
      events << { 'type' => 'response.completed', 'response' => { 'status' => 'completed', 'output' => output } }
      allow(protocol).to receive(:stream_events) { |*, &block| events.each(&block) }

      message = protocol.send(:stream_response, {}, &:itself)
      expect(message.content).to eq('Read . Ruby')
      expect(message.citations.size).to eq(1)
      expect(message.citations.first).to have_attributes(start_index: 7, end_index: 11, text: 'Ruby')
    end
  end

  it 'ignores non-message items before mapping final-only annotations' do
    part = { 'type' => 'output_text', 'text' => 'Ruby', 'annotations' => [
      { 'type' => 'url_citation', 'url' => 'https://ruby-lang.org', 'start_index' => 0, 'end_index' => 4 }
    ] }
    output = [{ 'type' => 'reasoning', 'summary' => [] }, { 'type' => 'message', 'content' => [part] }]
    chunk = build_chunk('type' => 'response.completed', 'response' => { 'output' => output })
    expect(chunk.citations.first).to have_attributes(start_index: 0, end_index: 4)
  end

  it 'reads citations included only in the completed response' do
    chunk = build_chunk({
                          'type' => 'response.completed', 'response' => { 'status' => 'completed', 'output' => [
                            { 'type' => 'message', 'content' => [{ 'type' => 'output_text', 'text' => 'Ruby',
                                                                   'annotations' => [{ 'type' => 'file_citation',
                                                                                       'file_id' => 'file_facts',
                                                                                       'filename' => 'facts.pdf',
                                                                                       'index' => 0 }] }] }
                          ] }
                        })

    expect(chunk.citations.first).to have_attributes(source_id: 'file_facts', title: 'facts.pdf')
  end

  it 'resets citation positions when the protocol starts another stream' do
    allow(protocol).to receive(:stream_events) do |*, &block|
      block.call({ 'type' => 'response.output_text.delta', 'output_index' => 0, 'delta' => 'Read ' })
      block.call({ 'type' => 'response.output_text.delta', 'output_index' => 1, 'delta' => 'Ruby' })
      block.call({ 'type' => 'response.output_text.annotation.added', 'output_index' => 1,
                   'annotation' => { 'type' => 'url_citation', 'url' => 'https://ruby-lang.org',
                                     'start_index' => 0, 'end_index' => 4 } })
      block.call({ 'type' => 'response.completed' })
      nil
    end

    2.times do
      response = protocol.send(:stream_response, {}, &:itself)

      expect(response.citations.first).to have_attributes(start_index: 5, end_index: 9, text: 'Ruby')
    end
  end

  it 'drops citation markers split across streamed deltas' do
    deltas = ["Two are urgent \u{E200}ci", "te\u{E202}turn0vi", "ew0\u{E201}. Next \u{E200}cite\u{E202}tu"]
    allow(protocol).to receive(:stream_events) do |*, &block|
      deltas.each do |delta|
        block.call({ 'type' => 'response.output_text.delta', 'output_index' => 0, 'delta' => delta })
      end
      block.call({ 'type' => 'response.completed' })
      nil
    end
    chunks = []

    response = protocol.send(:stream_response, {}) { |chunk| chunks << chunk }

    expect(chunks.map(&:content)).to eq(['Two are urgent', nil, '. Next', nil])
    expect(response.content).to eq('Two are urgent. Next')
  end

  it 'gives back held text that turns out not to be a citation marker' do
    allow(protocol).to receive(:stream_events) do |*, &block|
      block.call({ 'type' => 'response.output_text.delta', 'output_index' => 0, 'delta' => "Odd \u{E200}text here" })
      block.call({ 'type' => 'response.output_text.done', 'output_index' => 0 })
      block.call({ 'type' => 'response.output_text.delta', 'output_index' => 1, 'delta' => ' and more' })
      block.call({ 'type' => 'response.completed' })
      nil
    end

    expect(protocol.send(:stream_response, {}, &:itself).content).to eq('Odd text here and more')
  end

  it 'places streamed citation spans against the text without citation markers' do
    allow(protocol).to receive(:stream_events) do |*, &block|
      block.call({ 'type' => 'response.output_text.delta', 'output_index' => 0,
                   'delta' => "Matz \u{E200}cite\u{E202}turn0search0\u{E201}made Ruby" })
      block.call({ 'type' => 'response.output_text.annotation.added', 'output_index' => 0,
                   'annotation' => { 'type' => 'url_citation', 'url' => 'https://ruby-lang.org',
                                     'start_index' => 24, 'end_index' => 33 } })
      block.call({ 'type' => 'response.completed' })
      nil
    end

    response = protocol.send(:stream_response, {}, &:itself)

    expect(response.content).to eq('Matz made Ruby')
    expect(response.citations.first).to have_attributes(start_index: 5, end_index: 14, text: 'made Ruby')
  end

  it 'streams reasoning summary deltas as thinking' do
    chunk = build_chunk({ 'type' => 'response.reasoning_summary_text.delta', 'delta' => 'hmm' })

    expect(chunk.thinking.text).to eq('hmm')
  end

  it 'separates reasoning summary parts' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    events = [
      { 'type' => 'response.reasoning_summary_part.added', 'summary_index' => 0 },
      { 'type' => 'response.reasoning_summary_text.delta', 'delta' => '**First summary**' },
      { 'type' => 'response.reasoning_summary_part.added', 'summary_index' => 1 },
      { 'type' => 'response.reasoning_summary_text.delta', 'delta' => '**Second summary**' }
    ]

    events.each { |event| accumulator.add(build_chunk(event)) }

    expect(accumulator.to_message(nil).thinking.text).to eq("**First summary**\n\n**Second summary**")
  end

  it 'separates the summaries of two reasoning items, as the complete response does' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    events = [
      { 'type' => 'response.reasoning_summary_part.added', 'output_index' => 0, 'summary_index' => 0 },
      { 'type' => 'response.reasoning_summary_text.delta', 'delta' => 'one' },
      { 'type' => 'response.reasoning_summary_part.added', 'output_index' => 1, 'summary_index' => 0 },
      { 'type' => 'response.reasoning_summary_text.delta', 'delta' => 'two' }
    ]

    events.each { |event| accumulator.add(build_chunk(event)) }

    expect(accumulator.to_message(nil).thinking.text).to eq("one\n\ntwo")
  end

  it 'starts a new stream without a separator' do
    build_chunk('type' => 'response.reasoning_summary_part.added', 'output_index' => 3, 'summary_index' => 0)
    allow(protocol).to receive_messages(stream_events: nil, stream_url: 'responses')

    expect { protocol.send(:stream_response, {}) { nil } }.to raise_error(RubyLLM::Error, /no stream events/)
    chunk = build_chunk('type' => 'response.reasoning_summary_part.added', 'output_index' => 0, 'summary_index' => 0)

    expect(chunk.thinking).to be_nil
  end

  it 'accumulates a function call across item and argument events' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new

    accumulator.add build_chunk({
                                  'type' => 'response.output_item.added',
                                  'output_index' => 1,
                                  'item' => { 'type' => 'function_call', 'call_id' => 'call_1', 'name' => 'weather' }
                                })
    accumulator.add build_chunk({
                                  'type' => 'response.function_call_arguments.delta',
                                  'output_index' => 1,
                                  'delta' => '{"city":'
                                })
    accumulator.add build_chunk({
                                  'type' => 'response.function_call_arguments.delta',
                                  'output_index' => 1,
                                  'delta' => '"Berlin"}'
                                })

    message = accumulator.to_message(instance_double(Faraday::Response, body: {}))

    expect(message.tool_calls.keys).to eq(['call_1'])
    expect(message.tool_calls['call_1'].name).to eq('weather')
    expect(message.tool_calls['call_1'].arguments).to eq({ 'city' => 'Berlin' })
  end

  it 'takes a function call\'s arguments from its completed item' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    item = { 'type' => 'function_call', 'call_id' => 'call_1', 'name' => 'weather', 'arguments' => '' }
    accumulator.add build_chunk({ 'type' => 'response.output_item.added', 'output_index' => 1, 'item' => item })
    accumulator.add build_chunk({ 'type' => 'response.function_call_arguments.delta', 'output_index' => 1,
                                  'delta' => '{"city":' })
    accumulator.add build_chunk({ 'type' => 'response.output_item.done', 'output_index' => 1,
                                  'item' => item.merge('arguments' => '{"city":"Berlin"}') })

    message = accumulator.to_message(instance_double(Faraday::Response, body: {}))

    expect(message.tool_calls.keys).to eq(['call_1'])
    expect(message.tool_calls['call_1']).to have_attributes(name: 'weather', arguments: { 'city' => 'Berlin' })
  end

  it 'keeps the joined arguments when every delta arrived before the completed item' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    item = { 'type' => 'function_call', 'call_id' => 'call_1', 'name' => 'weather', 'arguments' => '' }
    accumulator.add build_chunk({ 'type' => 'response.output_item.added', 'output_index' => 0, 'item' => item })
    accumulator.add build_chunk({ 'type' => 'response.function_call_arguments.delta', 'output_index' => 0,
                                  'delta' => '{"city":"Berlin"}' })
    accumulator.add build_chunk({ 'type' => 'response.output_item.done', 'output_index' => 0,
                                  'item' => item.merge('arguments' => '{"city":"Berlin"}') })

    expect(accumulator.to_message(nil).tool_calls['call_1'].arguments).to eq({ 'city' => 'Berlin' })
  end

  it 'reports a function call the output limit cut off as truncated' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    item = { 'type' => 'function_call', 'call_id' => 'call_1', 'name' => 'weather', 'arguments' => '' }
    accumulator.add build_chunk({ 'type' => 'response.output_item.added', 'output_index' => 0, 'item' => item })
    accumulator.add build_chunk({ 'type' => 'response.function_call_arguments.delta', 'output_index' => 0,
                                  'delta' => '{"city":' })
    accumulator.add build_chunk({ 'type' => 'response.output_item.done', 'output_index' => 0,
                                  'item' => item.merge('arguments' => '{"city":', 'status' => 'incomplete') })
    accumulator.add build_chunk({ 'type' => 'response.incomplete',
                                  'response' => { 'status' => 'incomplete', 'output' => [],
                                                  'incomplete_details' => { 'reason' => 'max_output_tokens' } } })

    expect { accumulator.to_message(nil) }.to raise_error(RubyLLM::ToolCallTruncatedError)
  end

  it 'reports a function call cut off before any arguments as truncated' do
    accumulator = RubyLLM::Protocol::StreamAccumulator.new
    item = { 'type' => 'function_call', 'call_id' => 'call_1', 'name' => 'weather', 'arguments' => '' }
    accumulator.add build_chunk({ 'type' => 'response.output_item.added', 'output_index' => 0, 'item' => item })
    accumulator.add build_chunk({ 'type' => 'response.output_item.done', 'output_index' => 0,
                                  'item' => item.merge('status' => 'incomplete') })
    accumulator.add build_chunk({ 'type' => 'response.incomplete',
                                  'response' => { 'status' => 'incomplete', 'output' => [],
                                                  'incomplete_details' => { 'reason' => 'max_output_tokens' } } })

    expect { accumulator.to_message(nil) }.to raise_error(RubyLLM::ToolCallTruncatedError)
  end

  it 'captures encrypted reasoning from completed items' do
    chunk = build_chunk({
                          'type' => 'response.output_item.done',
                          'item' => { 'type' => 'reasoning', 'encrypted_content' => 'ENCRYPTED' }
                        })

    expect(chunk.thinking.signature).to eq('ENCRYPTED')
  end

  it 'reads usage and model from the completed event' do
    chunk = build_chunk({
                          'type' => 'response.completed',
                          'response' => {
                            'model' => 'gpt-5.6-luna',
                            'status' => 'completed',
                            'usage' => {
                              'input_tokens' => 10,
                              'output_tokens' => 7,
                              'input_tokens_details' => { 'cached_tokens' => 4 },
                              'output_tokens_details' => { 'reasoning_tokens' => 3 }
                            }
                          }
                        })

    expect(chunk.model).to eq('gpt-5.6-luna')
    expect(chunk.tokens.input).to eq(6)
    expect(chunk.tokens.output).to eq(7)
    expect(chunk.tokens.cache_read).to eq(4)
    expect(chunk.tokens.thinking).to eq(3)
    expect(chunk.finish_reason).to eq(:stop)
  end

  it 'counts the web searches the completed event reports in tool_usage' do
    chunk = build_chunk({
                          'type' => 'response.completed',
                          'response' => {
                            'model' => 'gpt-5.2',
                            'status' => 'completed',
                            'usage' => { 'input_tokens' => 8610, 'output_tokens' => 89 },
                            'tool_usage' => { 'web_search' => { 'num_requests' => 1 } }
                          }
                        })

    expect(chunk.tokens.server_tool_use).to eq('web_search_requests' => 1)
  end

  it 'reads usage from a completed event that arrives split across reads' do
    completed = { type: 'response.completed',
                  response: { model: 'gpt-5.6-luna', status: 'completed', error: nil,
                              usage: { input_tokens: 10, output_tokens: 7 } } }
    event = "event: response.completed\ndata: #{JSON.generate(completed)}\n\n"
    split = event.index('{"model"')
    chunks = []
    handler = protocol.send(:build_on_data_handler) { |data| chunks << build_chunk(data) }
    env = Faraday::Env.from(status: 200)

    [event[0...split], event[split..]].each { |read| handler.call(read, read.bytesize, env) }

    expect(chunks.map { |chunk| chunk.tokens.output }).to eq([7])
  end

  it 'reports a tool-call stop on the completed chunk of a function-call response' do
    chunk = build_chunk({
                          'type' => 'response.completed',
                          'response' => {
                            'model' => 'gpt-5.6-luna',
                            'status' => 'completed',
                            'output' => [
                              { 'type' => 'function_call', 'call_id' => 'call_1', 'name' => 'weather',
                                'arguments' => '{}' }
                            ]
                          }
                        })

    expect(chunk.finish_reason).to eq(:tool_calls)
    expect(chunk).to be_tool_call_stop
    expect(chunk).not_to be_stopped
  end

  it 'reports a normal stop when the provider ran every tool itself' do
    chunk = build_chunk({
                          'type' => 'response.completed',
                          'response' => {
                            'model' => 'gpt-5.6-luna',
                            'status' => 'completed',
                            'output' => [
                              { 'type' => 'web_search_call', 'id' => 'ws_1', 'status' => 'completed' },
                              { 'type' => 'message', 'content' => [{ 'type' => 'output_text', 'text' => 'Done' }] }
                            ]
                          }
                        })

    expect(chunk.finish_reason).to eq(:stop)
    expect(chunk).to be_stopped
  end

  describe '#parse_streaming_error' do
    def parse_streaming_error(payload)
      protocol.send(:parse_streaming_error, payload.to_json)
    end

    it 'classifies a rate limit reported by a flat error event' do
      status, message = parse_streaming_error(
        { type: 'error', code: 'rate_limit_exceeded', message: 'Slow down', param: nil, sequence_number: 3 }
      )

      expect(status).to eq(429)
      expect(message).to eq('Slow down')
    end

    it 'classifies a server error reported by a flat error event' do
      status, = parse_streaming_error({ type: 'error', code: 'server_error', message: 'Internal error' })

      expect(status).to eq(500)
    end

    it 'classifies an invalid API key reported by a flat error event' do
      status, = parse_streaming_error({ type: 'error', code: 'invalid_api_key', message: 'Invalid API key' })

      expect(status).to eq(401)
    end

    it 'classifies an overloaded or unavailable service as a server-side failure' do
      statuses = %w[overloaded_error service_unavailable].map do |type|
        parse_streaming_error({ error: { type:, message: 'Try again later' } }).first
      end

      expect(statuses).to eq([529, 503])
    end

    it 'falls back to a 400 for other flat error codes' do
      status, message = parse_streaming_error({ type: 'error', code: 'invalid_prompt', message: 'Bad prompt' })

      expect(status).to eq(400)
      expect(message).to eq('Bad prompt')
    end

    it 'still classifies nested error objects' do
      status, message = parse_streaming_error({ error: { type: 'rate_limit_exceeded', message: 'Slow down' } })

      expect(status).to eq(429)
      expect(message).to eq('Slow down')
    end

    it 'classifies an error event that nests its code under an error object' do
      status, message = parse_streaming_error(
        { type: 'error', error: { type: 'too_many_requests', code: 'rate_limit_exceeded', message: 'Slow down' } }
      )

      expect(status).to eq(429)
      expect(message).to eq('Slow down')
    end

    it 'classifies a nested error by its type when it carries no code' do
      status, = parse_streaming_error({ type: 'error', error: { type: 'too_many_requests', message: 'Slow down' } })

      expect(status).to eq(429)
    end
  end

  describe 'stream errors' do
    include_context 'with configured RubyLLM'

    let(:azure_error_event) do
      <<~SSE
        event: error
        data: {"type":"error","error":{"type":"too_many_requests","code":"rate_limit_exceeded","headers":{"x-ms-fe-error":"true"},"message":"Your requests to gpt-6-luna for gpt-6-luna in germanywestcentral have exceeded token rate limit.","param":null},"sequence_number":1}

      SSE
    end

    let(:failed_response_event) do
      <<~SSE
        event: response.failed
        data: {"type":"response.failed","response":{"object":"response","status":"failed","error":{"code":"rate_limit_exceeded","message":"Your requests to gpt-6-luna for gpt-6-luna in germanywestcentral have exceeded token rate limit."},"model":"gpt-6-luna","output":[]},"sequence_number":2}

      SSE
    end

    def stream(events, url:, model:, provider:)
      stub_request(:post, url).to_return(status: 200, body: events, headers: { 'Content-Type' => 'text/event-stream' })

      RubyLLM.chat(model:, provider:).ask('Hello') { |_chunk| nil }
    end

    def stream_from_azure(events)
      stream(events, url: %r{/openai/v1/responses}, model: 'gpt-6-luna', provider: :azure)
    end

    it 'raises a rate limit that Azure reports in an error event' do
      expect { stream_from_azure(azure_error_event + failed_response_event) }
        .to raise_error(RubyLLM::RateLimitError, /exceeded token rate limit/)
    end

    it 'raises a rate limit that a failed response reports' do
      expect { stream_from_azure(failed_response_event) }
        .to raise_error(RubyLLM::RateLimitError, /exceeded token rate limit/)
    end

    it 'raises a rate limit that OpenAI reports in a flat error event' do
      event = <<~SSE
        event: error
        data: {"type":"error","code":"rate_limit_exceeded","message":"Rate limit reached for requests","param":null,"sequence_number":1}

      SSE

      expect { stream(event, url: 'https://api.openai.com/v1/responses', model: model_for(:openai), provider: :openai) }
        .to raise_error(RubyLLM::RateLimitError, 'Rate limit reached for requests')
    end
  end

  it 'preserves incomplete_details reason on completed events' do
    chunk = build_chunk({
                          'type' => 'response.completed',
                          'response' => {
                            'model' => 'gpt-5.6-luna',
                            'status' => 'incomplete',
                            'incomplete_details' => { 'reason' => 'max_output_tokens' }
                          }
                        })

    expect(chunk.finish_reason).to eq(:max_tokens)
  end
end
