# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Interactions do
  include_context 'with configured RubyLLM'

  let(:chat) { RubyLLM.chat(model: model_for(:gemini, :mcp), provider: :gemini, protocol: :interactions) }
  let(:protocol) { described_class.new(chat.provider, chat.model) }
  let(:tool) do
    Class.new(RubyLLM::Tool) do
      description 'Multiply two numbers'
      parameter :left, type: :integer
      parameter :right, type: :integer
      define_method(:name) { 'multiply' }
      define_method(:execute) { |left:, right:| left * right }
    end
  end
  let(:steps) do
    [
      { 'type' => 'mcp_server_tool_call', 'id' => 'remote1', 'name' => 'docs:search',
        'server_name' => 'docs', 'arguments' => { 'query' => 'Ruby' }, 'signature' => 'call-signature' },
      { 'type' => 'mcp_server_tool_result', 'call_id' => 'remote1', 'name' => 'docs:search',
        'server_name' => 'docs', 'result' => 'Ruby documentation', 'signature' => 'result-signature' },
      { 'type' => 'thought', 'signature' => 'thought-signature' },
      { 'type' => 'model_output', 'content' => [{ 'type' => 'text', 'text' => 'Ruby docs.' }] }
    ]
  end
  let(:body) do
    { 'object' => 'interaction', 'id' => 'interaction1', 'status' => 'completed', 'model' => chat.model.id,
      'steps' => steps, 'usage' => { 'total_input_tokens' => 20, 'total_tool_use_tokens' => 30,
                                     'total_output_tokens' => 5, 'total_thought_tokens' => 10,
                                     'total_cached_tokens' => 4 } }
  end

  it 'keeps media operations on the default interactions endpoint' do
    expect(protocol.video_url).to eq('interactions')
    expect(protocol.transcription_url(chat.model.id)).to eq('interactions')
  end

  it 'keeps generateContent as the default and renders the opt-in protocol through Chat' do
    expect(RubyLLM::Providers::Gemini.default_protocol).to eq(:gemini)
    payload = chat.with_instructions('Be concise').with_tools(tool).with_tool_options(choice: :required)
                  .with_provider_tools(mcp: { name: 'docs', url: 'https://example.com/mcp' })
                  .with_max_output_tokens(50).ask_later('Multiply').render
    expect(payload).to include(store: false, system_instruction: 'Be concise',
                               input: [{ type: 'user_input', content: [{ type: 'text', text: 'Multiply' }] }])
    expect(payload[:generation_config]).to include(max_output_tokens: 50, tool_choice: 'any')
    expect(payload[:tools].first).to include(type: 'function', name: 'multiply')
    expect(payload[:tools].last).to include(type: 'mcp_server', name: 'docs', url: 'https://example.com/mcp')
  end

  it 'normalizes complete MCP output and preserves every signed step for stateless replay' do
    message = protocol.send(:parse_completion_body, body, raw: nil)
    expect(message.content).to eq('Ruby docs.')
    expect(message).not_to be_tool_call
    expect(message.server_tool_calls.map(&:type)).to eq(%w[mcp_server_tool_call mcp_server_tool_result])
    expect(message.server_tool_calls.last.result).to eq('Ruby documentation')
    expect(message.tokens).to have_attributes(input: 46, output: 15, thinking: 10, cache_read: 4)
    chat.messages = [JSON.parse(JSON.generate(message.to_h)).transform_keys(&:to_sym)]
    chat.ask_later('Continue')
    replay = chat.render[:input].first(steps.size)
    expect(replay.first(2)).to eq(steps.first(2).map { |step| step.except('signature') })
    expect(replay[2]['signature']).to eq('thought-signature')
    expect(message.raw_content.dig('response', 'steps')).to eq(steps)
  end

  it 'keeps local function calls separate from remote executions' do
    data = body.merge('status' => 'requires_action', 'steps' => steps + [
      { 'type' => 'function_call', 'id' => 'local1', 'name' => 'multiply',
        'arguments' => { 'left' => 2, 'right' => 3 }, 'signature' => 'local-signature' }
    ])
    message = protocol.send(:parse_completion_body, data, raw: nil)
    expect(message.tool_calls.keys).to eq(['local1'])
    expect(message.tool_calls['local1']).to have_attributes(remote?: false, thought_signature: 'local-signature')
  end

  it 'includes the function name with a local result even though the upstream schema marks it optional' do
    chat.with_tools(tool)
    chat.add_message(role: :assistant, content: nil, tool_calls: {
                       'local1' => RubyLLM::ToolCall.new(id: 'local1', name: 'multiply', arguments: {})
                     })
    chat.add_message(role: :tool, content: '91', tool_call_id: 'local1')
    expect(chat.render[:input].last).to include(type: 'function_result', call_id: 'local1', name: 'multiply')
  end

  it 'does not execute function calls already answered by the provider' do
    answered = steps.map do |step|
      step.merge('type' => { 'mcp_server_tool_call' => 'function_call',
                             'mcp_server_tool_result' => 'function_result' }.fetch(step['type'], step['type']))
    end
    data = body.merge('status' => 'requires_action', 'steps' => answered)
    message = protocol.send(:parse_completion_body, data, raw: nil)
    expect(message).not_to be_tool_call
    expect(message.finish_reason).to eq(:stop)
    expect(message.server_tool_calls.map(&:type)).to eq(%w[function_call function_result])
    expect(message.raw_content.dig('response', 'steps')).to eq(answered)
    chat.add_message(message)
    replay = chat.ask_later('Continue').render[:input]
    expect(replay.first(2)).to eq(answered.first(2).map { |step| step.except('signature') })
    expect(replay[2]['signature']).to eq('thought-signature')

    answered[1] = answered[1].merge('call_id' => 'different-call')
    message = protocol.send(:parse_completion_body, data, raw: nil)
    expect(message.tool_calls.keys).to eq(['remote1'])
    expect(message.finish_reason).to eq(:tool_calls)
  end

  it 'replays edited history and signed results after serialization without a remote cursor' do
    chat.ask_later('Remember violet')
    chat.add_message(protocol.send(:parse_completion_body, body, raw: nil))
    restored = RubyLLM.chat(model: chat.model.id, provider: :gemini, protocol: :interactions)
    restored.messages = JSON.parse(JSON.generate(chat.messages.map(&:to_h))).map do |entry|
      entry.transform_keys(&:to_sym)
    end
    restored.messages.first.content.replace('Remember orange')
    payload = restored.ask_later('What color?').render
    expect(payload).to include(store: false)
    expect(payload).not_to have_key(:previous_interaction_id)
    expect(payload[:input].first).to eq(type: 'user_input', content: [{ type: 'text', text: 'Remember orange' }])
    expect(payload[:input]).to include(steps.first.except('signature'), steps[2])
    expect(payload[:input].last).to eq(type: 'user_input', content: [{ type: 'text', text: 'What color?' }])
  end

  it 'replays a local function call and its named result without provider storage' do
    data = body.merge('status' => 'requires_action', 'steps' => [
                        { 'type' => 'function_call', 'id' => 'local1', 'name' => 'multiply',
                          'arguments' => { 'left' => 13, 'right' => 7 } }
                      ])
    chat.with_tools(tool).ask_later('Multiply')
    chat.add_message(protocol.send(:parse_completion_body, data, raw: nil))
    chat.run_tools
    payload = chat.render
    expect(payload).to include(store: false)
    expect(payload).not_to have_key(:previous_interaction_id)
    expect(payload[:input]).to include(data['steps'].first)
    expect(payload[:input].last).to eq(type: 'function_result', call_id: 'local1', name: 'multiply',
                                       result: [{ type: 'text', text: '91' }])
  end

  it 'renders JSON Schema and specific tool choice in the documented fields' do
    schema = { type: 'object', properties: { answer: { type: 'integer' } }, required: ['answer'] }
    payload = chat.with_schema(schema).with_tools(tool).with_tool_options(choice: 'multiply')
                  .ask_later('Multiply').render
    expect(payload[:response_format]).to include(type: 'text', mime_type: 'application/json')
    expect(payload[:response_format][:schema]).to include(type: 'object')
    expect(payload.dig(:generation_config, :tool_choice)).to eq(allowed_tools: { mode: 'any', tools: ['multiply'] })
  end

  it 'converts citation byte offsets to characters across multiple output parts' do
    data = body.merge('steps' => [{ 'type' => 'model_output', 'content' => [
                        { 'type' => 'text', 'text' => 'First. ' },
                        { 'type' => 'text', 'text' => 'Café Ruby', 'annotations' => [
                          { 'type' => 'url_citation', 'url' => 'https://www.ruby-lang.org', 'start_index' => 6,
                            'end_index' => 10 },
                          { 'type' => 'file_citation', 'file_name' => 'Manual',
                            'document_uri' => 'gs://docs/manual.pdf',
                            'page_number' => 2, 'start_index' => 0, 'end_index' => 5 }
                        ] }
                      ] }])
    message = protocol.send(:parse_completion_body, data, raw: nil)
    expect(message.citations.first).to have_attributes(start_index: 12, end_index: 16, text: 'Ruby')
    expect(message.citations.last).to have_attributes(title: 'Manual', start_page: 2, end_page: 2, text: 'Café')
  end

  it 'separates thinking effort from summary display and rejects an unsupported off control' do
    %i[minimal low medium high].each do |effort|
      config = chat.with_thinking(effort: effort, display: :summarized).ask_later('Think').render[:generation_config]
      expect(config).to include(thinking_level: effort.to_s, thinking_summaries: 'auto')
    end
    expect(chat.with_thinking(effort: :low, display: :omitted).render[:generation_config])
      .to include(thinking_level: 'low', thinking_summaries: 'none')
    [RubyLLM::Thinking::Config.new(enabled: false), RubyLLM::Thinking::Config.new(effort: :none),
     RubyLLM::Thinking::Config.new(budget: 0)].each do |config|
      expect { protocol.send(:render_interaction_thinking, config) }.to raise_error(ArgumentError, /thinking-off/)
    end
    expect(chat.with_thinking(effort: :xhigh).render[:generation_config]).to include(thinking_level: 'xhigh')
    expect { chat.with_thinking(budget: 1024).render }.to raise_error(ArgumentError, /not a token budget/)
    expect { chat.with_thinking(display: :full).render }.to raise_error(ArgumentError, /display must be/)
  end

  it 'references an uploaded CSV as a document instead of reading it' do
    upload = RubyLLM::UploadedFile.new(id: 'files/1', uri: 'https://x/files/1', filename: 'n.csv',
                                       mime_type: 'text/csv', provider: 'gemini')

    part = protocol.send(:render_interaction_attachment, RubyLLM::Attachment.new(upload))

    expect(part).to eq(type: 'document', mime_type: 'text/csv', uri: 'https://x/files/1')
  end

  it 'names the type of an uploaded text file the API takes no document for' do
    upload = RubyLLM::UploadedFile.new(id: 'files/1', uri: 'https://x/files/1', filename: 'n.txt',
                                       mime_type: 'text/plain', provider: 'gemini')

    expect { protocol.send(:render_interaction_attachment, RubyLLM::Attachment.new(upload)) }
      .to raise_error(ArgumentError, 'Gemini Interactions does not support text/plain input')
  end

  it 'still inlines a local text file' do
    file = RubyLLM::Attachment.new(StringIO.new('body'), filename: 'notes.txt')

    expect(protocol.send(:render_interaction_attachment, file)).to eq(type: 'text', text: 'body')
  end

  it 'keeps the type and a usable name of each output attachment' do
    png = Base64.strict_encode64("\x89PNG\r\n\x1a\n".b)
    parts = [{ 'type' => 'image', 'mime_type' => 'image/png', 'data' => png },
             { 'type' => 'audio', 'mime_type' => 'audio/wav', 'data' => Base64.strict_encode64('RIFF') }]

    step = { 'type' => 'model_output', 'content' => parts }
    attachments = protocol.send(:parse_interaction_content, [step])[:attachments]

    expect(attachments.map(&:filename)).to eq(%w[gemini_attachment_1.png gemini_attachment_2.wav])
    expect(attachments.map(&:type)).to eq(%i[image audio])
  end

  it 'leaves the name of an output with no MIME type to its source' do
    part = { 'type' => 'document', 'uri' => 'https://x/files/report.pdf' }

    attachment = protocol.send(:parse_interaction_attachment, part, 0)

    expect(attachment.filename).to eq('report.pdf')
  end

  it 'renders image and PDF attachments as content without changing normal file handling' do
    chat.ask_later('Read', with: ['spec/fixtures/ruby.png', 'spec/fixtures/sample.pdf'])
    parts = chat.render[:input].first[:content]
    expect(parts.map { |part| part[:type] }).to eq(%w[text image document])
    expect(parts.last).to include(mime_type: 'application/pdf', data: a_string_starting_with('JVBER'))
  end

  it 'raises for cached content, which an interaction cannot name' do
    expect { protocol.send(:render_payload, [], tools: {}, temperature: nil, model: chat.model, caching: { id: 'c' }) }
      .to raise_error(ArgumentError, /cached content id/)
  end

  it 'raises for system attachments, which system_instruction cannot carry' do
    file = RubyLLM::Attachment.new(StringIO.new('text'), filename: 'notes.txt')
    message = RubyLLM::Message.new(role: :system, content: 'Be brief', attachments: [file])

    expect { protocol.send(:render_payload, [message], tools: {}, temperature: nil, model: chat.model) }
      .to raise_error(RubyLLM::UnsupportedAttachmentError, %r{text/plain})
  end

  describe 'agentic video' do
    it 'renders each video with its own processing mode and leaves other attachments alone' do
      file = RubyLLM::UploadedFile.new(id: 'files/abc', provider: 'gemini', filename: 'lecture.mp4',
                                       mime_type: 'video/mp4',
                                       uri: 'https://generativelanguage.googleapis.com/v1beta/files/abc')
      lecture = RubyLLM::Attachment.new(file, processing: :agentic)
      clip = RubyLLM::Attachment.new('spec/fixtures/ruby.mp4', processing: :static)
      image = RubyLLM::Attachment.new('spec/fixtures/ruby.png', processing: :agentic)

      chat.ask_later('Compare', with: [lecture, clip, image, 'spec/fixtures/ruby.mp4'])
      parts = chat.render[:input].first[:content].drop(1)

      expect(parts.first).to eq(type: 'video', mime_type: 'video/mp4', processing: 'agentic',
                                uri: 'https://generativelanguage.googleapis.com/v1beta/files/abc')
      expect(parts.second).to include(type: 'video', processing: 'static')
      expect(parts.drop(2)).to all(satisfy { |part| !part.key?(:processing) })
    end

    it 'lists the navigation steps and replays them signed in the next request' do
      video_steps = [
        { 'type' => 'processing_call', 'id' => 'call_01', 'signature' => 'sig_call_01' },
        { 'type' => 'processing_result', 'call_id' => 'call_01', 'signature' => 'sig_result_01' },
        { 'type' => 'thought', 'signature' => 'sig_thought' },
        { 'type' => 'model_output', 'content' => [{ 'type' => 'text', 'text' => 'Waves roll onto a beach.' }] }
      ]
      message = protocol.send(:parse_completion_body, body.merge('steps' => video_steps), raw: nil)

      expect(message.content).to eq('Waves roll onto a beach.')
      expect(message.server_tool_calls.map { |call| [call.type, call.id] })
        .to eq([%w[processing_call call_01], %w[processing_result call_01]])
      chat.messages = [{ role: :user, content: 'What happens in this video?' },
                       JSON.parse(JSON.generate(message.to_h)).transform_keys(&:to_sym)]
      expect(chat.ask_later('And then?').render[:input]).to include(*video_steps.first(3))
    end
  end

  it 'accumulates streamed MCP steps and never yields remote result text as assistant text' do
    events = [{ 'event_type' => 'interaction.created', 'interaction' => body.except('steps', 'usage') }]
    steps.each_with_index do |step, index|
      events << { 'event_type' => 'step.start', 'index' => index, 'step' => step.except('content', 'result') }
      delta = step['type'] == 'model_output' ? { 'type' => 'text', 'text' => 'Ruby docs.' } : step
      events << { 'event_type' => 'step.delta', 'index' => index, 'delta' => delta }
    end
    events << { 'event_type' => 'interaction.completed', 'interaction' => body.except('steps') }
    allow(protocol).to receive(:stream_events).and_wrap_original do |_method, *_args, &block|
      events.each(&block)
      instance_double(Faraday::Response)
    end
    chunks = []
    message = protocol.send(:stream_response, {}) { |chunk| chunks << chunk }
    expect(chunks.filter_map(&:content).join).to eq('Ruby docs.')
    expect(message.server_tool_calls.last.result).to eq('Ruby documentation')
    expect(message.raw_content.dig('response', 'steps')).to eq(steps)
    expect(chunks.last.tokens).to have_attributes(input: 46, output: 15)
  end

  it 'accumulates streamed citations and keeps the step as a plain answer has it' do
    annotations = [{ 'type' => 'url_citation', 'url' => 'https://ruby-lang.org', 'start_index' => 0, 'end_index' => 4 },
                   { 'type' => 'url_citation', 'url' => 'https://docs.ruby.dev', 'start_index' => 5, 'end_index' => 9 }]
    deltas = [{ 'type' => 'text', 'text' => 'Ruby docs.' }] +
             annotations.map { |annotation| { 'type' => 'text_annotation_delta', 'annotations' => [annotation] } }
    events = [{ 'event_type' => 'step.start', 'index' => 0, 'step' => { 'type' => 'model_output' } },
              *deltas.map { |delta| { 'event_type' => 'step.delta', 'index' => 0, 'delta' => delta } },
              { 'event_type' => 'interaction.completed', 'interaction' => body.except('steps') }]
    stub_request(:post, /interactions/).to_return(
      body: events.map { |event| "data: #{event.to_json}\n\n" }.join, headers: { 'Content-Type' => 'text/event-stream' }
    )
    message = chat.ask('Ruby?') { |_chunk| nil }

    expect(message.citations.map(&:url)).to eq(%w[https://ruby-lang.org https://docs.ruby.dev])
    expect(message.citations.map(&:text)).to eq(%w[Ruby docs])
    content = [{ 'type' => 'text', 'text' => 'Ruby docs.', 'annotations' => annotations }]
    expect(message.raw_content.dig('response', 'steps')).to eq([{ 'type' => 'model_output', 'content' => content }])
  end

  describe 'Google Search' do
    def search_steps(suggestions)
      [
        { 'id' => 'call_1', 'signature' => 'call-signature', 'type' => 'google_search_call',
          'arguments' => { 'queries' => ['latest stable Ruby version'] }, 'search_type' => 'web_search' },
        { 'call_id' => 'call_1', 'signature' => 'result-signature', 'type' => 'google_search_result',
          'result' => [{ 'search_suggestions' => suggestions }], 'is_error' => false },
        { 'signature' => 'thought-signature', 'type' => 'thought' },
        { 'type' => 'model_output', 'content' => [{ 'type' => 'text', 'text' => 'Ruby 4.0.7 is the latest.' }] }
      ]
    end

    it 'shows the suggestions on the live result and replays the step without them' do
      suggestions = '<style>.container { display: flex; }</style><div class="container">Ruby 4.0.7</div>'
      searched = search_steps(suggestions)
      message = protocol.send(:parse_completion_body, body.merge('steps' => searched), raw: nil)
      result = message.server_tool_calls.find { |call| call.type == 'google_search_result' }

      expect(result.search_suggestions).to eq(suggestions)
      expect(JSON.generate(message.server_tool_calls.map(&:to_h))).not_to include('container')
      expect(JSON.generate(message.raw_content)).not_to include('container')
      chat.add_message(role: :user, content: 'Which Ruby is the latest?')
      chat.add_message(message)
      expect(chat.ask_later('Thanks').render[:input]).to include(searched.first, searched[1].merge('result' => [{}]))
    end

    it 'counts the searches the grounding reports' do
      usage = body['usage'].merge(
        'grounding_tool_count' => [{ 'type' => 'google_search', 'count' => 2, 'search_query_count' => 2 }]
      )
      message = protocol.send(:parse_completion_body, body.merge('steps' => search_steps('<style></style>'),
                                                                 'usage' => usage), raw: nil)

      expect(message.tokens.server_tool_use).to eq('web_search_requests' => 2)
    end
  end

  it 'raises ConnectionError for a stream that closes before interaction.completed, even after a whole one' do
    created = { 'event_type' => 'interaction.created', 'interaction' => {} }
    streams = [[created, { 'event_type' => 'interaction.completed', 'interaction' => body }], [created]]
    allow(protocol).to receive(:stream_events) do |*, &block|
      streams.shift.each(&block)
      instance_double(Faraday::Response)
    end
    protocol.send(:stream_response, {}) { |_chunk| nil }

    expect { protocol.send(:stream_response, {}) { |_chunk| nil } }
      .to raise_error(RubyLLM::ConnectionError, 'Provider stream ended before completion')
  end

  it 'rejects empty or failed streams and unsupported required actions' do
    allow(protocol).to receive(:stream_events).and_return(instance_double(Faraday::Response))
    expect { protocol.send(:stream_response, {}) { |_chunk| nil } }.to raise_error(RubyLLM::Error) { |error|
      expect([error.class, error.message]).to eq([RubyLLM::Error, 'Provider returned no stream events'])
    }
    expect { protocol.send(:build_chunk, { 'event_type' => 'error', 'error' => { 'message' => 'Failed' } }) }
      .to raise_error(RubyLLM::Error, 'Failed')
    expect { protocol.send(:parse_completion_body, body.merge('status' => 'requires_action'), raw: nil) }
      .to raise_error(RubyLLM::Error, /unsupported action/)
  end

  it 'continues a tool round another protocol began without an empty answer step' do
    call = RubyLLM::ToolCall.new(id: 'call_1', name: 'multiply', arguments: { 'left' => 17, 'right' => 19 })
    chat.add_message(role: :user, content: 'Multiply 17 by 19')
    chat.add_message(role: :assistant, content: nil, tool_calls: { call.id => call })
    chat.add_message(role: :tool, content: '323', tool_call_id: call.id)

    expect(chat.render[:input]).to eq(
      [{ type: 'user_input', content: [{ type: 'text', text: 'Multiply 17 by 19' }] },
       { type: 'function_call', id: 'call_1', name: 'multiply', arguments: { 'left' => 17, 'right' => 19 },
         signature: 'skip_thought_signature_validator' },
       { type: 'function_result', call_id: 'call_1', name: 'multiply', result: [{ type: 'text', text: '323' }] }]
    )
  end

  def requiring_action(steps)
    protocol.send(:parse_completion_body, body.merge('status' => 'requires_action', 'steps' => steps), raw: nil)
  end

  it 'leaves empty text out of replayed answers and drops an answer left with nothing' do
    citation = { 'type' => 'url_citation', 'url' => 'https://ruby-lang.org', 'start_index' => 0, 'end_index' => 4 }
    cited = { 'type' => 'text', 'text' => '', 'annotations' => [citation] }
    text = { 'type' => 'text', 'text' => 'Ruby docs.' }
    call = { 'type' => 'function_call', 'id' => 'local1', 'name' => 'multiply',
             'arguments' => { 'left' => 13, 'right' => 7 }, 'signature' => 'call-signature' }
    chat.with_tools(tool).ask_later('Multiply')
    chat.add_message(requiring_action([{ 'type' => 'model_output', 'content' => [cited] }, call,
                                       { 'type' => 'model_output', 'content' => [cited, text] }]))
    chat.run_tools

    expect(chat.render[:input].drop(1).first(2)).to eq([call, { 'type' => 'model_output', 'content' => [text] }])
  end

  describe 'stale thought signatures' do
    def turn(name)
      [{ 'type' => 'thought', 'signature' => "#{name}-thought", 'summary' => [{ 'type' => 'text', 'text' => name }] },
       { 'type' => 'function_call', 'id' => "#{name}1", 'name' => 'multiply', 'arguments' => {},
         'signature' => "#{name}-call" }]
    end

    def refusal(message = 'Invalid thought signature.')
      { status: 400, headers: { 'Content-Type' => 'application/json' },
        body: { error: { code: 400, message:, status: 'INVALID_ARGUMENT' } }.to_json }
    end

    def answer
      { status: 200, headers: { 'Content-Type' => 'application/json' }, body: body.to_json }
    end

    def streamed_answer
      events = [{ 'event_type' => 'step.start', 'index' => 0, 'step' => { 'type' => 'model_output' } },
                { 'event_type' => 'step.delta', 'index' => 0, 'delta' => { 'type' => 'text', 'text' => 'Ruby docs.' } },
                { 'event_type' => 'interaction.completed', 'interaction' => body.except('steps') }]
      { status: 200, headers: { 'Content-Type' => 'text/event-stream' },
        body: events.map { |event| "data: #{event.to_json}\n\n" }.join }
    end

    before do
      chat.with_tools(tool).ask_later('First')
      chat.add_message(requiring_action(turn('earlier')))
      chat.add_message(role: :tool, content: '0', tool_call_id: 'earlier1')
      chat.add_message(role: :assistant, content: 'Done.')
      chat.ask_later('Second')
      chat.add_message(requiring_action(turn('current')))
      chat.add_message(role: :tool, content: '0', tool_call_id: 'current1')
    end

    def respond_with(*responses)
      signed = []
      stub_request(:post, /interactions/).to_return do |request|
        signed << JSON.parse(request.body)['input'].select { |step| step.key?('signature') }
        responses.shift
      end
      signed
    end

    it 'replays every signature as stored in one request' do
      sent = respond_with(answer)

      chat.complete

      expect(sent).to eq([[*turn('earlier'), *turn('current')]])
    end

    it 'retries a refusal once without the signatures of earlier thoughts' do
      sent = respond_with(refusal, answer)

      message = chat.complete

      expect(message.content).to eq('Ruby docs.')
      expect(sent.last).to eq([turn('earlier').last, *turn('current')])
      expect(message.ruby_llm_usage_entries.map(&:status)).to eq(%i[failed succeeded])
    end

    it 'retries a refused stream before it yields anything' do
      sent = respond_with(refusal, streamed_answer)
      chunks = []

      message = chat.complete { |chunk| chunks << chunk }

      expect(chunks.filter_map(&:content).join).to eq('Ruby docs.')
      expect(sent.last).to eq([turn('earlier').last, *turn('current')])
      expect(message.ruby_llm_usage_entries.map(&:status)).to eq(%i[failed succeeded])
    end

    it 'raises when the retry is refused too, and leaves other refusals alone' do
      sent = respond_with(refusal, refusal)
      expect { chat.complete }.to raise_error(RubyLLM::BadRequestError, /Invalid thought signature/)
      expect(sent.size).to eq(2)

      sent = respond_with(refusal('Missing text.'))
      expect { chat.complete }.to raise_error(RubyLLM::BadRequestError, /Missing text/)
      expect(sent.size).to eq(1)
    end
  end

  it 'signs the first call of each step in the current turn only, keeping signatures Gemini made' do
    calls = lambda do |*ids, signature: nil|
      ids.to_h { |id| [id, RubyLLM::ToolCall.new(id:, name: 'multiply', arguments: {}, thought_signature: signature)] }
    end
    chat.add_message(role: :user, content: 'Question?')
    chat.add_message(role: :assistant, content: '', tool_calls: calls.call('a'))
    chat.add_message(role: :tool, content: 'A', tool_call_id: 'a')
    chat.add_message(role: :assistant, content: 'Answer.')
    chat.add_message(role: :user, content: 'Again?')
    chat.add_message(role: :assistant, content: '', tool_calls: calls.call('b', 'c'))
    chat.add_message(role: :tool, content: 'B', tool_call_id: 'b')
    chat.add_message(role: :tool, content: 'C', tool_call_id: 'c')
    chat.add_message(role: :assistant, content: '', tool_calls: calls.call('d', signature: 'gemini-signature'))
    chat.add_message(role: :tool, content: 'D', tool_call_id: 'd')

    steps = chat.render[:input].select { |step| step[:type] == 'function_call' }

    expect(steps.map { |step| step[:signature] }).to eq(
      [nil, 'skip_thought_signature_validator', nil, 'gemini-signature']
    )
  end

  describe 'stream errors' do
    def stream_failing_with(code, message)
      events = <<~SSE
        event: interaction.created
        data: {"event_type":"interaction.created","interaction":{"id":"interaction1","status":"in_progress"}}

        event: error
        data: {"event_type":"error","error":{"code":"#{code}","message":"#{message}"}}

      SSE
      stub_request(:post, 'https://generativelanguage.googleapis.com/v1beta/interactions')
        .to_return(status: 200, body: events, headers: { 'Content-Type' => 'text/event-stream' })

      chat.ask('Hello') { |_chunk| nil }
    end

    it 'raises the error class the code of an error event documents' do
      { 'rate_limit_exceeded' => RubyLLM::RateLimitError, 'invalid_request' => RubyLLM::BadRequestError,
        'service_unavailable' => RubyLLM::ServiceUnavailableError, 'deadline_exceeded' => RubyLLM::ServiceUnavailableError,
        'permission_denied' => RubyLLM::ForbiddenError }.each do |code, error_class|
        expect { stream_failing_with(code, 'Failed') }.to raise_error(error_class, 'Failed')
      end
    end

    it 'falls back to a server error for a code it does not know' do
      expect { stream_failing_with('brand_new_code', 'Failed') }.to raise_error(RubyLLM::ServerError, 'Failed')
    end
  end

  it 'sends the result of a tool that returned nothing as an empty list' do
    calls = { 'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'multiply', arguments: {}) }
    message = RubyLLM::Message.new(role: :tool, content: '', tool_call_id: 'call_1')

    expect(protocol.send(:render_interaction_result, message, calls)).to eq(
      type: 'function_result', call_id: 'call_1', name: 'multiply', result: []
    )
  end

  it 'accumulates local function argument deltas after an empty object in the initial step' do
    events = [
      { 'event_type' => 'step.start', 'index' => 0,
        'step' => { 'type' => 'function_call', 'id' => 'local1', 'name' => 'multiply', 'arguments' => {} } },
      { 'event_type' => 'step.delta', 'index' => 0,
        'delta' => { 'type' => 'arguments_delta', 'arguments' => '{"left":17,' } },
      { 'event_type' => 'step.delta', 'index' => 0,
        'delta' => { 'type' => 'arguments_delta', 'arguments' => '"right":19}' } },
      { 'event_type' => 'interaction.completed',
        'interaction' => body.except('steps').merge('status' => 'requires_action') }
    ]
    allow(protocol).to receive(:stream_events) do |*_args, &block|
      events.each(&block)
      instance_double(Faraday::Response)
    end
    message = protocol.send(:stream_response, {}) { |_chunk| nil }
    expect(message.tool_calls['local1'].arguments).to eq('left' => 17, 'right' => 19)
    chat.add_message(message)
    expect(chat.render[:input].last['arguments']).to eq('left' => 17, 'right' => 19)
  end

  it 'keeps streamed function arguments that are not valid JSON malformed, and replays them empty' do
    events = [
      { 'event_type' => 'step.start', 'index' => 0,
        'step' => { 'type' => 'function_call', 'id' => 'local1', 'name' => 'multiply', 'arguments' => {} } },
      { 'event_type' => 'step.delta', 'index' => 0,
        'delta' => { 'type' => 'arguments_delta', 'arguments' => '{"left":17,' } },
      { 'event_type' => 'interaction.completed',
        'interaction' => body.except('steps').merge('status' => 'requires_action') }
    ]
    allow(protocol).to receive(:stream_events) do |*_args, &block|
      events.each(&block)
      instance_double(Faraday::Response)
    end
    message = protocol.send(:stream_response, {}) { |_chunk| nil }
    expect(message.tool_calls['local1'].malformed_arguments).to eq('{"left":17,')
    chat.add_message(message)
    expect(chat.render[:input].last['arguments']).to eq({})
  end

  it 'uses Vertex AI Search retrieval for its named file-search alias' do
    vertex = RubyLLM.chat(model: model_for(:vertexai), provider: :vertexai)
    allow(vertex.provider).to receive(:headers).and_return({})
    payload = vertex.with_provider_tools(file_search: { datastore: 'projects/test/locations/global/dataStores/docs' })
                    .ask_later('Find the manual').render
    expect(payload[:tools]).to eq([{ retrieval: {
                                    vertexAiSearch: { datastore: 'projects/test/locations/global/dataStores/docs' }
                                  } }])
  end

  it 'executes a remote MCP tool and replays its signed results through stateless chat', :live do
    chat.with_provider_tools(mcp: { name: 'microsoft_learn', url: 'https://learn.microsoft.com/api/mcp' })
    message = chat.ask('Use the Microsoft Learn MCP search tool to find the Azure Functions overview. Reply briefly.')
    expect(message.server_tool_calls).to include(have_attributes(type: match(/\A(?:mcp_server_tool|function)_call\z/)))
    expect(message.server_tool_calls)
      .to include(have_attributes(type: match(/\A(?:mcp_server_tool|function)_result\z/)))
    expect(message).not_to be_tool_call
    expect(message.content).to match(/functions/i)
    expect(chat.ask('What Microsoft service did you look up? Answer using the previous results.').content)
      .to match(/azure functions/i)
  end

  it 'streams remote MCP results and preserves the complete signed history', :live do
    chunks = []
    chat.with_provider_tools(mcp: { name: 'microsoft_learn', url: 'https://learn.microsoft.com/api/mcp' })
    prompt = 'Use the Microsoft Learn MCP search tool to find the Azure Functions overview. Reply briefly.'
    message = chat.ask(prompt) do |chunk|
      chunks << chunk
    end
    expect(chunks.filter_map(&:content).join).to eq(message.content)
    expect(message.server_tool_calls)
      .to include(have_attributes(type: match(/\A(?:mcp_server_tool|function)_result\z/)))
    expect(message.tokens.input).to be_positive
    expect(message.raw_content.dig('response', 'steps')).to include(include('signature'))
  end

  it 'streams a Google Search answer with suggestions it does not keep for replay', :live do
    chunks = []
    message = chat.with_provider_tools(:web_search)
                  .ask('Search the web: what is the latest stable Ruby version? Answer in one sentence.') do |chunk|
      chunks << chunk
    end

    expect(chunks.flat_map(&:server_tool_calls).filter_map(&:search_suggestions).join).to include('<style>')
    expect(message.server_tool_calls.filter_map(&:search_suggestions).join).to include('<style>')
    expect(JSON.generate(message.raw_content)).not_to include('search_suggestions')
    expect(message.citations).not_to be_empty
    expect(message.tokens.server_tool_use).to eq('web_search_requests' => 2)
  end

  it 'reads an uploaded CSV through Interactions', :live do
    file = RubyLLM.upload(File.expand_path('../../fixtures/sample.csv', __dir__), provider: :gemini)

    chat.ask_later('What is the amount of invoice 12345? Answer with the number only.', with: file)

    expect(chat.render[:input].first[:content]).to include(type: 'document', mime_type: 'text/csv', uri: file.uri)
    expect(chat.complete.content.strip).to match(/\A10(\.0+)?\z/)
  end

  it 'streams local function arguments and continues with the actual tool result', :live do
    response = chat.with_tools(tool).ask('Use multiply to calculate 17 times 19. State the result.') { |_chunk| nil }
    expect(response.content).to include('323')
    expect(chat.messages.select(&:tool_result?).map(&:content)).to include('323')
  end
end
