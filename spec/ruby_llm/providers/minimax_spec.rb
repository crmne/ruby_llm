# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::MiniMax do
  subject(:provider) { described_class.new(config) }

  let(:config) do
    RubyLLM::Configuration.new.tap do |provider_config|
      provider_config.minimax_api_key = 'test-key'
    end
  end
  let(:model_id) { model_for(:minimax) }
  let(:messages_url) { 'https://api.minimax.io/anthropic/v1/messages' }

  def context
    RubyLLM.context { |context_config| context_config.minimax_api_key = 'test-key' }
  end

  def stub_messages(body)
    stub_request(:post, messages_url)
      .with(headers: { 'Authorization' => 'Bearer test-key' })
      .to_return(status: 200, body: body.to_json, headers: { 'Content-Type' => 'application/json' })
  end

  def sent_body
    body = nil
    expect(a_request(:post, messages_url).with { |request| body = JSON.parse(request.body) }).to have_been_made
    body
  end

  def reply(content, usage: { input_tokens: 10, output_tokens: 5 })
    {
      id: 'msg_1', type: 'message', role: 'assistant', model: model_id,
      content: content, stop_reason: 'end_turn', usage: usage
    }
  end

  it 'keeps the cost of a successful retry after a rate limit inside HTTP 200' do
    RubyLLM.config.price model_id, provider: :minimax,
                                   text_tokens: { standard: { input_per_million: 1.0, output_per_million: 2.0 } }
    retrying = context
    retrying.config.max_retries = 1
    stub_request(:post, messages_url).to_return_json(
      { body: { base_resp: { status_code: 1002, status_msg: 'rate limit' } } },
      { body: reply([{ type: 'text', text: 'Done' }]) }
    )
    chat = retrying.chat(model: model_id, provider: :minimax)

    expect(chat.ask('Hello').content).to eq('Done')
    expect(chat.usage_entries.map(&:status)).to eq(%i[failed succeeded])
    expect(chat.usage_entries.first.tokens.to_h).to eq(input_tokens: 0, output_tokens: 0)
    expect(chat.cost.total).to be_within(1e-12).of(0.00002)
  end

  it 'keeps the cost unknown for a reply MiniMax wrote and then held back' do
    stub_messages(base_resp: { status_code: 1027, status_msg: 'output content flagged as sensitive' })
    chat = context.chat(model: model_id, provider: :minimax)

    expect { chat.ask('Hello') }.to raise_error(RubyLLM::BadRequestError)
    expect(chat.usage_entries.sole.tokens.to_h).to be_empty
    expect(chat.cost.total).to be_nil
  end

  it "speaks MiniMax's dialect of the Anthropic Messages API" do
    expect(described_class.protocols).to include(anthropic: described_class::Anthropic)
    expect(described_class.protocols.keys.first).to eq(:anthropic)
    expect(described_class::Anthropic.superclass).to eq(RubyLLM::Protocols::Anthropic)
  end

  it 'declares provider configuration' do
    expect(described_class.configuration_options).to eq(%i[minimax_api_key minimax_api_base])
    expect(described_class.configuration_requirements).to eq(%i[minimax_api_key])
  end

  it 'defaults to the international Anthropic-compatible endpoint and sends a bearer token' do
    expect(provider.api_base).to eq('https://api.minimax.io/anthropic')
    expect(provider.headers).to eq('Authorization' => 'Bearer test-key')
  end

  it 'talks to a configured endpoint instead of the default' do
    config.minimax_api_base = 'https://api.minimax.cn/anthropic'

    expect(provider.api_base).to eq('https://api.minimax.cn/anthropic')
  end

  it 'is a remote provider that requires an API key' do
    expect(described_class).not_to be_local
    expect(RubyLLM::Provider.providers).to include(minimax: described_class)
    expect(described_class).to be_remote
    expect(described_class.configured?(RubyLLM::Configuration.new)).to be(false)
    expect(described_class.configured?(config)).to be(true)
  end

  it 'reads the models.dev minimax catalog' do
    expect(described_class.models_dev_provider_ids).to eq(%w[minimax])
    expect(RubyLLM.models.find(model_id, provider: :minimax).context_window).to eq(1_000_000)
  end

  describe 'web search' do
    let(:responses_url) { 'https://api.minimax.io/v1/responses' }
    let(:pdf) { File.expand_path('../../fixtures/sample.pdf', __dir__) }

    def stub_responses(output = [])
      stub_request(:post, responses_url).to_return(
        status: 200,
        body: { id: 'r1', status: 'completed', model: model_id, output:,
                usage: { input_tokens: 1, output_tokens: 1 } }.to_json,
        headers: { 'Content-Type' => 'application/json' }
      )
    end

    def responses_body
      body = nil
      expect(a_request(:post, responses_url).with { |request| body = JSON.parse(request.body) }).to have_been_made
      body
    end

    def output_text(text, annotations = [])
      [{ type: 'message', role: 'assistant', status: 'completed',
         content: [{ type: 'output_text', text:, annotations: }] }]
    end

    it 'runs on Responses, which holds no state and returns citations' do
      stub_responses

      context.chat(model: model_id, provider: :minimax).with_provider_tools(:web_search).ask('Search the web')

      expect(responses_body).to include('tools' => [{ 'type' => 'web_search' }], 'store' => false)
    end

    it 'stays on Messages when the chat holds a PDF, which Responses ignores' do
      stub_messages(reply([{ type: 'text', text: 'Found it' }]))

      context.chat(model: model_id, provider: :minimax).with_provider_tools(:web_search).ask('Search', with: pdf)

      expect(sent_body['tools']).to eq([{ 'type' => 'web_search_20250305', 'name' => 'web_search' }])
    end

    it 'keeps earlier MiniMax models on Messages when the chat holds a video' do
      stub_messages(reply([{ type: 'text', text: 'Found it' }]))
      video = RubyLLM::Attachment.new(StringIO.new('mp4'), filename: 'clip.mp4')

      context.chat(model: model_id, provider: :minimax).with_provider_tools(:web_search).ask('Search', with: video)

      expect(sent_body['tools']).to eq([{ 'type' => 'web_search_20250305', 'name' => 'web_search' }])
    end

    it 'keeps video on Messages when the router has no model' do
      video = RubyLLM::Attachment.new(StringIO.new('mp4'), filename: 'clip.mp4')
      message = RubyLLM::Message.new(role: :user, content: 'Search', attachments: [video])

      route = provider.protocol_for(nil, provider_tools: [{ name: :web_search }], messages: [message])

      expect(route).to eq(described_class::Anthropic)
    end

    it 'keeps the Responses restriction on audio attachments' do
      protocol = described_class::Responses.new(provider)
      audio = RubyLLM::Attachment.new(StringIO.new('audio'), filename: 'clip.wav')

      expect(protocol.supported_attachment?(audio)).to be(false)
    end

    it 'sends M4 video to Responses with web search' do
      stub_responses
      video = RubyLLM::Attachment.new(StringIO.new('mp4'), filename: 'clip.mp4')

      context.chat(model: 'MiniMax-M4', provider: :minimax, assume_model_exists: true)
             .with_provider_tools(:web_search).ask('Search', with: video)

      expect(responses_body['input'].first['content']).to include(
        { 'type' => 'input_video', 'video_url' => 'data:video/mp4;base64,bXA0' }
      )
      expect(responses_body['tools']).to eq([{ 'type' => 'web_search' }])
    end

    it 'lets MiniMax decide which models accept video on explicit Responses' do
      stub_responses
      video = RubyLLM::Attachment.new(StringIO.new('mp4'), filename: 'clip.mp4')

      context.chat(model: model_id, provider: :minimax, protocol: :responses).ask('Read this', with: video)

      expect(responses_body['input'].first['content']).to include(
        { 'type' => 'input_video', 'video_url' => 'data:video/mp4;base64,bXA0' }
      )
    end

    it 'keeps native Responses search items when an image is added to the chat' do
      stub_responses
      search = { 'type' => 'web_search_call', 'status' => 'completed', 'action' => { 'type' => 'search' } }
      answer = JSON.parse(output_text('Found Ruby', []).first.to_json)
      chat = context.chat(model: 'MiniMax-M4', provider: :minimax, protocol: :responses, assume_model_exists: true)
      chat.add_message(role: :user, content: 'Search')
      chat.add_message(role: :assistant, content: 'Found Ruby', raw_content: [search, answer])
      image = RubyLLM::Attachment.new(StringIO.new('png'), filename: 'picture.png')

      chat.ask('Compare this picture', with: image)

      input = responses_body['input']
      expect(input[1..2]).to eq([search, answer])
      expect(input.last['content']).to include({ 'type' => 'input_image', 'image_url' => 'data:image/png;base64,cG5n' })
    end

    it 'replays the answer from a Messages search when M4 video switches the chat to Responses' do
      blocks = [
        { type: 'server_tool_use', id: 'search_1', name: 'web_search', input: { query: 'Ruby' } },
        { type: 'web_search_tool_result', tool_use_id: 'search_1', content: [] },
        { type: 'text', text: 'Found Ruby' }
      ]
      stub_messages(reply(blocks).merge(model: 'MiniMax-M4'))
      stub_responses
      model_options = { provider: :minimax, assume_model_exists: true }
      chat = context.chat(model: 'MiniMax-M4', protocol: :anthropic, **model_options).with_provider_tools(:web_search)
      chat.ask('Search')
      video = RubyLLM::Attachment.new(StringIO.new('mp4'), filename: 'clip.mp4')

      chat.with_model('MiniMax-M4', **model_options).ask('Compare the clip', with: video)

      expect(sent_body['tools']).to eq([{ 'type' => 'web_search_20250305', 'name' => 'web_search' }])
      history = responses_body['input']
      expect(history.map { |item| item['type'] || item['role'] }).to eq(%w[user assistant user])
      expect(history[1]).to eq('role' => 'assistant',
                               'content' => [{ 'type' => 'output_text', 'text' => 'Found Ruby' }])
      expect(history.last['content']).to include(
        { 'type' => 'input_video', 'video_url' => 'data:video/mp4;base64,bXA0' }
      )
    end

    it 'uses MiniMax file references for uploaded videos on explicit Responses' do
      stub_responses
      file = RubyLLM::UploadedFile.new(id: '42', provider: 'minimax', mime_type: 'video/mp4')

      context.chat(model: 'MiniMax-M4', provider: :minimax, protocol: :responses, assume_model_exists: true)
             .ask('Which colors?', with: file)

      expect(responses_body['input'].first['content']).to include(
        { 'type' => 'input_video', 'video_url' => 'mm_file://42' }
      )
    end

    it 'rejects a video uploaded to another provider on M4 Responses' do
      chat = context.chat(model: 'MiniMax-M4', provider: :minimax, protocol: :responses, assume_model_exists: true)
      file = RubyLLM::UploadedFile.new(id: '42', provider: 'openai', mime_type: 'video/mp4')

      expect { chat.ask('Which colors?', with: file) }.to raise_error(RubyLLM::UnsupportedAttachmentError)
    end

    it 'stays on Messages for a thinking budget, which Responses has no field for' do
      stub_messages(reply([{ type: 'text', text: 'Found it' }]))

      context.chat(model: model_id, provider: :minimax).with_provider_tools(:web_search)
             .with_thinking(budget: 2000).ask('Search')

      expect(a_request(:post, messages_url)).to have_been_made
    end

    it 'runs a thinking effort on Responses' do
      stub_responses

      context.chat(model: model_id, provider: :minimax).with_provider_tools(:web_search)
             .with_thinking(effort: :low).ask('Search')

      expect(responses_body['reasoning']).to eq('effort' => 'low')
    end

    it 'stays on Messages without web search' do
      stub_messages(reply([{ type: 'text', text: 'Hi' }]))

      context.chat(model: model_id, provider: :minimax).ask('Hello')

      expect(a_request(:post, messages_url)).to have_been_made
    end

    it 'parses citations with their quoted snippet and no offsets' do
      stub_responses(output_text('Ruby 4.0.9', [{ type: 'url_citation', title: 'Ruby', url: 'https://ruby-lang.org/',
                                                  start_index: 0, end_index: 0, content: 'stable is 4.0.9' }]))

      response = context.chat(model: model_id, provider: :minimax).with_provider_tools(:web_search).ask('Latest Ruby?')

      citation = response.citations.first
      expect(citation).to have_attributes(url: 'https://ruby-lang.org/', title: 'Ruby', cited_text: 'stable is 4.0.9',
                                          start_index: nil, end_index: nil)
    end

    it 'keeps a web search turn out of a later Messages request' do
      stub_messages(reply([{ type: 'text', text: 'Read it' }]))
      raw = [{ 'type' => 'web_search_call', 'status' => 'completed', 'action' => { 'type' => 'search' } }]
      chat = context.chat(model: model_id, provider: :minimax).with_provider_tools(:web_search)
      chat.add_message(role: :user, content: 'Search')
      chat.add_message(role: :assistant, content: 'Done', raw_content: raw)

      chat.ask('Read this', with: pdf)

      expect(sent_body['messages'][1]).to eq('role' => 'assistant',
                                             'content' => [{
                                               'type' => 'text', 'text' => 'Done'
                                             }])
    end
  end

  it 'rejects the other provider tools, which the endpoint does not run' do
    chat = context.chat(model: model_id, provider: :minimax).with_provider_tools(:code_execution)

    expect { chat.ask('Run this') }.to raise_error(RubyLLM::UnsupportedServerToolError)
  end

  describe 'chat' do
    it 'parses thinking with its signature, and counts cached input' do
      stub_messages(reply(
                      [
                        { type: 'thinking', thinking: '17 times 23 is 391.', signature: 'abc123' },
                        { type: 'text', text: '391' }
                      ],
                      usage: { input_tokens: 18, output_tokens: 26, cache_creation_input_tokens: 0,
                               cache_read_input_tokens: 197, output_tokens_details: { thinking_tokens: 22 } }
                    ))

      response = context.chat(model: model_id, provider: :minimax).ask('What is 17*23?')

      expect(response.content).to eq('391')
      expect(response.thinking.text).to eq('17 times 23 is 391.')
      expect(response.thinking.signature).to eq('abc123')
      expect(response.tokens.input).to eq(18)
      expect(response.tokens.cache_read).to eq(197)
      expect(response.tokens.thinking).to eq(22)
    end

    it 'asks for adaptive thinking with an effort' do
      stub_messages(reply([{ type: 'text', text: 'Hi' }]))

      context.chat(model: model_id, provider: :minimax).with_thinking(effort: :low).ask('Hi')

      expect(sent_body).to include('thinking' => { 'type' => 'adaptive' }, 'output_config' => { 'effort' => 'low' })
    end

    it 'turns thinking off on models with a toggle' do
      stub_messages(reply([{ type: 'text', text: 'Hi' }]))

      context.chat(model: 'MiniMax-M3', provider: :minimax).with_thinking(false).ask('Hi')

      expect(sent_body['thinking']).to eq('type' => 'disabled')
    end
  end

  describe 'options MiniMax cannot carry' do
    def lookup_tool
      stub_const('LookupTool', Class.new(RubyLLM::Tool) do
        description 'Looks something up'

        def execute = 'found'
      end)
    end

    it 'raises for with_schema before sending, because its models ignore the schema' do
      chat = context.chat(model: model_id, provider: :minimax)
                    .with_schema({ type: 'object', properties: { fruit: { type: 'string' } } })

      expect { chat.ask('Name a fruit') }
        .to raise_error(ArgumentError, "MiniMax's Messages API has no structured output")
      expect(a_request(:post, messages_url)).not_to have_been_made
    end

    it 'raises for calls: :one before sending, because the API ignores it' do
      chat = context.chat(model: model_id, provider: :minimax).with_tools(lookup_tool).with_tool_options(calls: :one)

      expect { chat.ask('Look it up') }.to raise_error(ArgumentError, 'MiniMax does not accept calls: :one')
      expect(a_request(:post, messages_url)).not_to have_been_made
    end

    it 'still counts tokens for a chat with a schema and calls: :one' do
      stub_request(:post, 'https://api.minimax.io/anthropic/v1/messages/count_tokens')
        .to_return(status: 200, body: { input_tokens: 7 }.to_json, headers: { 'Content-Type' => 'application/json' })
      chat = context.chat(model: model_id, provider: :minimax)
                    .with_schema({ type: 'object', properties: { fruit: { type: 'string' } } })
                    .with_tools(lookup_tool).with_tool_options(choice: :auto, calls: :one)

      expect(chat.count_tokens('Hi')).to eq(7)
      expect(a_request(:post, 'https://api.minimax.io/anthropic/v1/messages/count_tokens').with do |request|
        JSON.parse(request.body)['tool_choice'] == { 'type' => 'auto' }
      end).to have_been_made
    end

    it 'ignores calls: :one on a request without tools' do
      stub_messages(reply([{ type: 'text', text: 'Hi' }]))

      context.chat(model: model_id, provider: :minimax).with_tool_options(calls: :one).ask('Hi')

      expect(sent_body).not_to include('tool_choice')
    end

    it 'allows calls: :many, which is what the API does anyway' do
      stub_messages(reply([{ type: 'text', text: 'Hi' }]))

      context.chat(model: model_id, provider: :minimax)
             .with_tools(lookup_tool).with_tool_options(calls: :many).ask('Hi')

      expect(sent_body).to include('tools')
    end
  end

  describe 'web search citations', :live do
    it 'returns the pages a web search cites' do
      chat = RubyLLM.chat(model: model_id, provider: :minimax).with_provider_tools(:web_search)

      response = chat.ask('Use web search. What is the latest stable Ruby version? One short sentence.')

      expect(response.content).to match(/Ruby/i)
      expect(response.citations).to include(have_attributes(url: match(%r{\Ahttps?://})))
      expect(response.web_sources.map(&:url)).to include(response.citations.first.url)
    end

    it 'streams the pages a web search cites' do
      chat = RubyLLM.chat(model: model_id, provider: :minimax).with_provider_tools(:web_search)

      response = chat.ask('Use web search. What is the latest stable Ruby version? One short sentence.') do |_chunk|
        nil
      end

      expect(response.citations).to include(have_attributes(url: match(%r{\Ahttps?://})))
      expect(response.web_sources).not_to be_empty
    end

    it 'keeps reading a PDF attached after a cited web search turn' do
      chat = RubyLLM.chat(model: model_id, provider: :minimax).with_provider_tools(:web_search)
      chat.ask('Use web search. What is the latest stable Ruby version? One short sentence.')

      answer = chat.ask("Quote this document's title.", with: File.expand_path('../../fixtures/sample.pdf', __dir__))

      expect(answer.content).to match(/sample pdf/i)
    end
  end

  describe 'attachments' do
    let(:protocol) { described_class::Anthropic.new(provider, RubyLLM.models.find(model_id, provider: :minimax)) }

    it 'never uploads files to the provider' do
      expect(protocol.provider_file_references?).to be(false)
    end

    def rendered_blocks(*attachments)
      message = RubyLLM::Message.new(role: :user, content: 'What is this?', attachments:)
      protocol.send(:append_formatted_content, [], message)
    end

    it 'sends videos inline or by uploaded file, keeping attachment order' do
      stub_request(:get, 'https://example.com/clip.mp4')
        .to_return(status: 200, body: 'mp4 bytes', headers: { 'Content-Type' => 'video/mp4' })
      local = RubyLLM::Attachment.new(File.expand_path('../../fixtures/ruby_clip.mp4', __dir__))
      remote = RubyLLM::Attachment.new('https://example.com/clip.mp4')
      image = RubyLLM::Attachment.new('https://example.com/ruby.png', mime_type: 'image/png')
      upload = RubyLLM::Attachment.new(RubyLLM::UploadedFile.new(id: '42', provider: 'minimax', mime_type: 'video/mp4'))

      expect(rendered_blocks(local, image, remote, upload).drop(1)).to eq(
        [
          { type: 'video', source: { type: 'base64', media_type: 'video/mp4', data: local.encoded } },
          { type: 'image', source: { type: 'url', url: 'https://example.com/ruby.png' } },
          { type: 'video', source: { type: 'base64', media_type: 'video/mp4', data: remote.encoded } },
          { type: 'video', source: { type: 'url', url: 'mm_file://42' } }
        ]
      )
    end

    it 'names QuickTime videos the way MiniMax documents them' do
      video = RubyLLM::Attachment.new(StringIO.new('mov'), filename: 'clip.mov', mime_type: 'video/quicktime')

      expect(rendered_blocks(video).last.dig(:source, :media_type)).to eq('video/mov')
    end

    it 'treats video as unsupported outside user messages, so a converter can replace it' do
      video = RubyLLM::Attachment.new('https://example.com/clip.mp4', mime_type: 'video/mp4')
      supported = ->(role) { protocol.send(:supported_message_attachment?, RubyLLM::Message.new(role:, content: 'x'), video) }

      expect(supported.call(:user)).to be(true)
      expect(supported.call(:tool)).to be(false)
      expect(supported.call(:system)).to be(false)
    end

    it 'refuses a video uploaded to another provider' do
      video = RubyLLM::Attachment.new(RubyLLM::UploadedFile.new(id: '42', provider: 'openai', mime_type: 'video/mp4'))

      expect(protocol.supported_attachment?(video)).to be(false)
      expect { rendered_blocks(video) }.to raise_error(RubyLLM::UnsupportedAttachmentError)
    end

    it 'lets a converter replace a foreign video on a user message' do
      video = RubyLLM::Attachment.new(RubyLLM::UploadedFile.new(id: '42', provider: 'openai', mime_type: 'video/mp4'))
      message = RubyLLM::Message.new(role: :user, content: 'x')

      expect(protocol.send(:supported_message_attachment?, message, video)).to be(false)
    end

    it 'raises for a video on an assistant message instead of sending it' do
      video = RubyLLM::Attachment.new('https://example.com/clip.mp4', mime_type: 'video/mp4')
      message = RubyLLM::Message.new(role: :assistant, content: 'Here', attachments: [video])

      expect { protocol.send(:append_formatted_content, [], message) }
        .to raise_error(RubyLLM::UnsupportedAttachmentError)
    end

    it 'leaves out blank text the model wrote' do
      blocks = []
      protocol.send(:append_formatted_content, blocks, RubyLLM::Message.new(role: :assistant, content: "\n\n"))

      expect(blocks).to be_empty
    end

    it 'accepts video attachments' do
      video = RubyLLM::Attachment.new('https://example.com/clip.mp4', mime_type: 'video/mp4')

      expect(protocol.supported_attachment?(video)).to be(true)
    end
  end
end
