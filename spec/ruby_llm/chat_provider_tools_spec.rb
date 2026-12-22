# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat, :live do
  describe '#with_provider_tools' do
    it 'normalizes symbols, keywords, and raw hashes' do
      chat = RubyLLM.chat.with_provider_tools(:web_search, { type: 'custom_tool' }, code_execution: { max_uses: 1 })

      expect(chat.provider_tools).to eq(
        [
          { name: :web_search, options: {} },
          { raw: { type: 'custom_tool' } },
          { name: :code_execution, options: { max_uses: 1 } }
        ]
      )
    end

    it 'accumulates across calls and clears with nil' do
      chat = RubyLLM.chat.with_provider_tools(:web_search).with_provider_tools(:code_execution)

      expect(chat.provider_tools.length).to eq(2)

      chat.with_provider_tools(nil)

      expect(chat.provider_tools).to be_empty
    end

    it 'keeps one entry per alias, with the later options' do
      chat = RubyLLM.chat.with_provider_tools(:web_search, :code_execution)
                    .with_provider_tools(:web_search)
                    .with_provider_tools(web_search: { max_uses: 2 })

      expect(chat.provider_tools).to eq(
        [
          { name: :web_search, options: { max_uses: 2 } },
          { name: :code_execution, options: {} }
        ]
      )
    end

    it 'keeps one entry per identical raw hash' do
      raw_tool = { type: 'custom_tool' }
      chat = RubyLLM.chat.with_provider_tools(raw_tool).with_provider_tools(raw_tool.dup, { type: 'other_tool' })

      expect(chat.provider_tools).to eq([{ raw: raw_tool }, { raw: { type: 'other_tool' } }])
    end

    it 'keeps an MCP entry per server' do
      docs = { name: 'docs', url: 'https://mcp.example.com/docs' }
      issues = { name: 'issues', url: 'https://mcp.example.com/issues' }
      chat = RubyLLM.chat.with_provider_tools(mcp: docs).with_provider_tools(mcp: issues)
                    .with_provider_tools(mcp: docs)

      expect(chat.provider_tools).to eq([{ name: :mcp, options: docs }, { name: :mcp, options: issues }])
    end

    it 'sends a tool enabled on every turn once' do
      chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)

      3.times { chat.with_provider_tools(:web_search) }

      expect(chat.render[:tools].length).to eq(1)
    end

    it 'rejects entries that are neither symbols nor hashes' do
      expect { RubyLLM.chat.with_provider_tools(42) }.to raise_error(ArgumentError, /Symbols or Hashes/)
    end
  end

  describe 'request rendering' do
    it 'renders Anthropic aliases into versioned tool entries' do
      payload = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
                       .with_provider_tools(:web_search, web_fetch: { max_uses: 2 })
                       .render

      expect(payload[:tools]).to include(
        { type: 'web_search_20260318', name: 'web_search', allowed_callers: ['direct'] }
      )
      expect(payload[:tools]).to include(
        { type: 'web_fetch_20260318', name: 'web_fetch', allowed_callers: ['direct'], max_uses: 2 }
      )
    end

    it 'passes raw tool hashes through verbatim' do
      raw_tool = { type: 'web_search_20250305', name: 'web_search', max_uses: 1 }
      payload = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
                       .with_provider_tools(raw_tool)
                       .render

      expect(payload[:tools]).to include(raw_tool)
    end

    it 'keeps function tools alongside server tools' do
      weather = Class.new(RubyLLM::Tool) do
        def self.name = 'Weather'
        description 'Looks up weather'

        def execute(**) = 'sunny'
      end
      payload = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
                       .with_tools(weather)
                       .with_provider_tools(:web_search)
                       .render

      expect(payload[:tools].length).to eq(2)
    end

    it 'expands the Anthropic MCP alias into servers, toolset, and beta header' do
      payload = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
                       .with_provider_tools(mcp: { url: 'https://mcp.example.com', name: 'example' })
                       .render

      expect(payload[:mcp_servers]).to eq([{ type: 'url', name: 'example', url: 'https://mcp.example.com' }])
      expect(payload[:tools]).to include({ type: 'mcp_toolset', mcp_server_name: 'example' })
    end

    it 'sends the MCP beta that records each server tool list' do
      request = stub_request(:post, %r{/v1/messages})
                .with(headers: { 'anthropic-beta' => 'mcp-client-2026-11-21' })
                .to_return(body: { content: [{ type: 'text', text: 'hi' }], stop_reason: 'end_turn' }.to_json,
                           headers: { 'Content-Type' => 'application/json' })

      RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
             .with_provider_tools(mcp: { url: 'https://mcp.example.com', name: 'example' })
             .ask('Hi')

      expect(request).to have_been_requested
    end

    it 'translates allowed_tools on the Anthropic MCP alias into toolset configs' do
      payload = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
                       .with_provider_tools(mcp: { url: 'https://mcp.example.com', name: 'example',
                                                   allowed_tools: ['search'], require_approval: 'never' })
                       .render

      expect(payload[:tools]).to include(
        { type: 'mcp_toolset', mcp_server_name: 'example', default_config: { enabled: false },
          configs: { search: { enabled: true } } }
      )
    end

    it 'rejects MCP approval on Anthropic, which cannot pause for it' do
      chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
                    .with_provider_tools(mcp: { url: 'https://mcp.example.com', require_approval: 'always' })

      expect { chat.render }.to raise_error(ArgumentError, /require_approval: 'never'/)
    end

    it 'rejects MCP tool filters Anthropic cannot express' do
      chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic)
                    .with_provider_tools(mcp: { url: 'https://mcp.example.com', allowed_tools: { read_only: true } })

      expect { chat.render }.to raise_error(ArgumentError, /allowed_tools: \[name\]/)
    end

    it 'renders the Bedrock web_search alias as the Nova grounding system tool' do
      payload = RubyLLM.chat(model: model_for(:bedrock), provider: :bedrock)
                       .with_provider_tools(:web_search)
                       .render

      expect(payload.dig(:toolConfig, :tools)).to include({ systemTool: { name: 'nova_grounding' } })
    end

    it 'renders the Bedrock code execution alias as the Nova code interpreter system tool' do
      payload = RubyLLM.chat(model: model_for(:bedrock), provider: :bedrock)
                       .with_provider_tools(:code_execution)
                       .render

      expect(payload.dig(:toolConfig, :tools)).to eq([{ systemTool: { name: 'nova_code_interpreter' } }])
    end

    it 'keeps Bedrock function tools alongside the grounding tool' do
      weather = Class.new(RubyLLM::Tool) do
        def self.name = 'Weather'
        description 'Looks up weather'

        def execute(**) = 'sunny'
      end
      payload = RubyLLM.chat(model: model_for(:bedrock), provider: :bedrock)
                       .with_tools(weather)
                       .with_provider_tools(:web_search)
                       .render

      expect(payload.dig(:toolConfig, :tools).length).to eq(2)
    end

    it 'renders OpenAI Responses aliases' do
      payload = RubyLLM.chat(model: model_for(:openai, :reasoning_effort), provider: :openai)
                       .with_provider_tools(:web_search, :code_execution)
                       .render

      expect(payload[:tools]).to include({ type: 'web_search' })
      expect(payload[:tools]).to include({ type: 'code_interpreter', container: { type: 'auto' } })
    end

    it 'asks OpenAI Responses for the sources its web searches found' do
      payload = RubyLLM.chat(model: model_for(:openai, :reasoning_effort), provider: :openai)
                       .with_provider_tools(:web_search)
                       .render

      expect(payload[:include]).to eq(%w[web_search_call.action.sources])
    end

    it 'asks for web search sources when the search tool is a raw Hash' do
      payload = RubyLLM.chat(model: model_for(:azure, :thinking), provider: :azure, protocol: :responses)
                       .with_provider_tools({ type: 'web_search_preview' })
                       .render

      expect(payload[:include]).to include('web_search_call.action.sources')
    end

    it 'asks Meta for web search sources' do
      payload = RubyLLM.chat(model: model_for(:meta), provider: :meta).with_provider_tools(:web_search).render

      expect(payload[:include]).to include('web_search_call.action.sources')
    end

    it 'does not ask Bedrock Mantle for web search sources, which it rejects' do
      payload = RubyLLM.chat(model: 'openai.gpt-oss-20b', provider: :bedrock).with_provider_tools(:web_search).render

      expect(payload[:tools]).to include({ type: 'web_search' })
      expect(payload[:include]).to eq(%w[reasoning.encrypted_content])
    end

    it 'does not ask xAI for web search sources, which it always returns' do
      payload = RubyLLM.chat(model: model_for(:xai, :provider_tools), provider: :xai)
                       .with_provider_tools(:web_search)
                       .render

      expect(payload[:include]).to eq(%w[reasoning.encrypted_content])
    end

    it 'asks OpenAI Responses for nothing extra without web search' do
      payload = RubyLLM.chat(model: model_for(:openai, :reasoning_effort), provider: :openai)
                       .with_provider_tools(:code_execution)
                       .render

      expect(payload).not_to have_key(:include)
    end

    it 'renders Gemini aliases with options nested inside the tool key' do
      payload = RubyLLM.chat(model: model_for(:gemini, :provider_tools), provider: :gemini)
                       .with_provider_tools(:web_search, file_search: { file_search_store_names: ['store'] })
                       .render

      expect(payload[:tools]).to include({ google_search: {} })
      expect(payload[:tools]).to include({ file_search: { file_search_store_names: ['store'] } })
    end

    it 'renders vector stores as each protocol names its file search stores' do
      openai = RubyLLM::VectorStore.new(id: 'vs_1', provider: 'openai')
      gemini = RubyLLM::VectorStore.new(id: 'fileSearchStores/docs', provider: 'gemini')

      payloads = {
        openai: RubyLLM.chat(model: model_for(:openai, :reasoning_effort), provider: :openai)
                       .with_provider_tools(file_search: [openai, 'vs_2']),
        xai: RubyLLM.chat(model: model_for(:xai, :provider_tools), provider: :xai)
                    .with_provider_tools(file_search: { stores: openai, max_num_results: 5 }),
        gemini: RubyLLM.chat(model: model_for(:gemini, :provider_tools), provider: :gemini)
                       .with_provider_tools(file_search: gemini),
        mistral: RubyLLM.chat(model: model_for(:mistral), provider: :mistral, protocol: :conversations)
                        .with_provider_tools(file_search: RubyLLM::VectorStore.new(id: 'lib-1'))
      }.transform_values(&:render)

      expect(payloads[:openai][:tools]).to include({ type: 'file_search', vector_store_ids: %w[vs_1 vs_2] })
      expect(payloads[:xai][:tools]).to include({ type: 'file_search', vector_store_ids: ['vs_1'], max_num_results: 5 })
      expect(payloads[:gemini][:tools]).to include({ file_search: { fileSearchStoreNames: ['fileSearchStores/docs'] } })
      expect(payloads[:mistral][:tools]).to include({ 'type' => 'document_library', 'library_ids' => ['lib-1'] })
    end

    it 'renders Gemini web fetch as url context' do
      payload = RubyLLM.chat(model: model_for(:gemini, :provider_tools), provider: :gemini)
                       .with_provider_tools(:web_fetch)
                       .render

      expect(payload[:tools]).to include({ url_context: {} })
    end

    it 'renders vector stores for the Gemini Interactions file search tool' do
      payload = RubyLLM::Protocols::Interactions::SERVER_TOOL_ALIASES.fetch(:file_search)
                                                                     .call({ stores: ['fileSearchStores/docs'] })

      expect(payload).to eq(tool: { type: 'file_search', file_search_store_names: ['fileSearchStores/docs'] })
    end

    it 'keeps stores as ids in the chat tool options' do
      chat = RubyLLM.chat(model: model_for(:openai, :reasoning_effort), provider: :openai)
                    .with_provider_tools(file_search: RubyLLM::VectorStore.new(id: 'vs_1'))

      expect(chat.provider_tools).to eq([{ name: :file_search, options: { stores: ['vs_1'] } }])
    end

    it 'renders xAI Responses aliases with passthrough options' do
      payload = RubyLLM.chat(model: model_for(:xai, :provider_tools), provider: :xai)
                       .with_provider_tools(:x_search, :code_execution,
                                            web_search: { filters: { allowed_domains: ['ruby-lang.org'] } })
                       .render

      expect(payload[:input]).to be_an(Array)
      expect(payload[:tools]).to include({ type: 'x_search' })
      expect(payload[:tools]).to include({ type: 'code_execution' })
      expect(payload[:tools]).to include({ type: 'web_search', filters: { allowed_domains: ['ruby-lang.org'] } })
    end

    it 'renders the xAI MCP alias with server options' do
      payload = RubyLLM.chat(model: model_for(:xai, :provider_tools), provider: :xai)
                       .with_provider_tools(mcp: { server_url: 'https://mcp.example.com/mcp', server_label: 'example' })
                       .render

      expect(payload[:tools]).to include(
        { type: 'mcp', server_url: 'https://mcp.example.com/mcp', server_label: 'example' }
      )
    end

    it 'renders Azure Responses aliases' do
      payload = RubyLLM.chat(model: model_for(:azure, :thinking), provider: :azure, protocol: :responses)
                       .with_provider_tools(:web_search, :code_execution)
                       .render

      expect(payload[:input]).to be_an(Array)
      expect(payload[:tools]).to include({ type: 'web_search' })
      expect(payload[:tools]).to include({ type: 'code_interpreter', container: { type: 'auto' } })
    end

    it 'renders OpenRouter aliases as openrouter-prefixed tools' do
      payload = RubyLLM.chat(model: model_for(:openrouter, :provider_tools), provider: :openrouter)
                       .with_provider_tools(:web_search)
                       .render

      expect(payload[:tools]).to include({ type: 'openrouter:web_search' })
    end

    it 'raises for unknown aliases and lists the known ones' do
      chat = RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_provider_tools(:teleport)

      expect { chat.render }.to raise_error(RubyLLM::UnsupportedServerToolError, /:web_search/)
    end

    it 'raises for providers without server-tool support' do
      chat = RubyLLM.chat(model: model_for(:deepseek), provider: :deepseek).with_provider_tools(:web_search)

      expect { chat.render }.to raise_error(RubyLLM::UnsupportedServerToolError, /with_provider_options/)
    end
  end

  describe 'pause_turn merging' do
    it 'merges continuation segments into one message' do
      protocol = RubyLLM::Protocols::Anthropic.new(RubyLLM::Providers::Anthropic.new(RubyLLM.config))
      paused = RubyLLM::Message.new(
        role: :assistant, content: 'Searching. ', finish_reason: 'pause_turn',
        raw_content: [{ 'type' => 'server_tool_use', 'id' => 'srvtoolu_1', 'name' => 'web_search',
                        'input' => { 'query' => 'ruby' } }],
        server_tool_calls: [RubyLLM::ServerToolCall.new(type: 'server_tool_use', raw: {})],
        input_tokens: 10, output_tokens: 5
      )
      final = RubyLLM::Message.new(
        role: :assistant, content: 'Done.', finish_reason: 'end_turn',
        raw_content: [{ 'type' => 'text', 'text' => 'Done.' }],
        input_tokens: 20, output_tokens: 7, model: model_for(:anthropic)
      )

      merged = protocol.send(:merge_turn_segments, [paused, final])

      expect(merged.content).to eq('Searching. Done.')
      expect(merged.finish_reason).to eq(:end_turn)
      expect(merged.raw_content.length).to eq(2)
      expect(merged.server_tool_calls.length).to eq(1)
      expect(merged.tokens.input).to eq(30)
      expect(merged.tokens.output).to eq(12)
    end

    it 'keeps citation offsets aligned with the merged content' do
      protocol = RubyLLM::Protocols::Anthropic.new(RubyLLM::Providers::Anthropic.new(RubyLLM.config))
      paused = RubyLLM::Message.new(
        role: :assistant, content: 'Ruby was created by Matz. ', finish_reason: 'pause_turn',
        citations: [RubyLLM::Citation.new(text: 'Ruby was created by Matz. ', start_index: 0, end_index: 26)]
      )
      final = RubyLLM::Message.new(
        role: :assistant, content: 'It first shipped in 1995.', finish_reason: 'end_turn',
        citations: [RubyLLM::Citation.new(text: 'It first shipped in 1995.', start_index: 0, end_index: 25),
                    RubyLLM::Citation.new(title: 'ruby.pdf')]
      )

      merged = protocol.send(:merge_turn_segments, [paused, final])

      expect(merged.citations.map { |citation| [citation.start_index, citation.end_index] })
        .to eq([[0, 26], [26, 51], [nil, nil]])
      expect(merged.citations.first(2).map { |citation| merged.content[citation.start_index...citation.end_index] })
        .to eq(merged.citations.first(2).map(&:text))
    end
  end

  describe 'web search' do
    context "with anthropic/#{model_for(:anthropic)}" do
      let(:chat) { RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_provider_tools(:web_search) }

      it 'searches, cites, and reports tool usage' do
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.')

        expect(response.server_tool_calls).not_to be_empty
        expect(response.server_tool_calls.map(&:type)).to include('server_tool_use')
        expect(response.server_tool_calls.map(&:type)).to include('web_search_tool_result')
        expect(response.citations).not_to be_empty
        expect(response.web_sources.map(&:url)).to include(start_with('https://'))
        expect(response.web_sources.map(&:title)).to all(be_present)
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)
        expect(response.raw_content).to be_an(Array)
      end

      it 'replays search turns so the conversation can continue' do
        chat.ask('Search the web: what is the latest stable Ruby version?')
        followup = chat.ask('Thanks. Now just say OK.')

        expect(followup.content).to be_present
      end

      it 'streams search turns and reconstructs them' do
        chunks = []
        response = chat.ask('Search the web: what is the latest stable Ruby version?') { |chunk| chunks << chunk }

        expect(chunks).not_to be_empty
        expect(response.server_tool_calls.map(&:type)).to include('server_tool_use')
        expect(response.web_sources.map(&:url)).to include(start_with('https://'))
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)
        expect(response.raw_content).to be_an(Array)

        followup = chat.ask('Thanks. Now just say OK.')
        expect(followup.content).to be_present
      end
    end

    context "with moonshot/#{model_for(:moonshot)} through Responses" do
      let(:chat) do
        RubyLLM.chat(model: model_for(:moonshot), provider: :moonshot, protocol: :responses)
               .with_provider_tools(:web_search)
      end

      it 'searches and lists the sources it used' do
        response = chat.ask('Search the web: what is the latest stable Ruby version? Answer in one sentence.')

        expect(response.server_tool_calls).not_to be_empty
        expect(response.web_sources.map(&:url)).to include(start_with('https://'))
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)
      end

      it 'streams a search and replays it so the conversation can continue' do
        response = chat.ask('Search the web: what is the latest stable Ruby version?') { |_chunk| nil }

        expect(response.server_tool_calls).not_to be_empty
        expect(chat.ask('Thanks. Now just say OK.').content).to be_present
      end
    end

    context 'with deepseek/deepseek-v4-pro through Responses' do
      let(:chat) { RubyLLM.chat(model: 'deepseek-v4-pro', provider: :deepseek, protocol: :responses) }
      let(:question) do
        'Search the web, then open https://www.ruby-lang.org/en/news/2024/12/25/ruby-3-4-0-released/ ' \
          'and tell me which parser became the default. One sentence.'
      end

      it 'searches, opens the page, counts both, and continues from the local transcript' do
        response = chat.with_provider_tools(:web_search).ask(question)

        expect(response.content).to match(/Prism/i)
        expect(response.server_tool_calls.map { |call| call.input['type'] }).to include('search', 'open_page')
        expect(response.tokens.server_tool_use).to eq('web_search_requests' => 1, 'web_fetch_requests' => 1)
        expect(chat.ask('Which Ruby version was that? Reply with the version only.').content).to include('3.4')
      end

      it 'streams a search with its tool calls' do
        chunks = []
        response = chat.with_provider_tools(:web_search).ask(question) { |chunk| chunks << chunk }

        expect(chunks.filter_map(&:content).join).to eq(response.content)
        expect(response.server_tool_calls).to include(have_attributes(type: 'web_search_call'))
        expect(response.tokens.server_tool_use).not_to be_empty
      end
    end

    context "with zai/#{model_for(:zai)}" do
      let(:chat) { RubyLLM.chat(model: model_for(:zai), provider: :zai) }

      it 'renders the alias with its options inside the web_search key' do
        payload = chat.with_provider_tools(web_search: { count: 3 }).render

        expect(payload[:tools]).to eq(
          [{ type: 'web_search', web_search: { enable: true, search_result: true, count: 3 } }]
        )
      end

      it 'searches, cites the sources, and continues from the local transcript' do
        response = chat.with_provider_tools(web_search: { count: 3 })
                       .ask('Search the web: when was Ruby 3.4.0 released? One sentence.')

        expect(response.content).to include('2024')
        expect(response.citations).not_to be_empty
        expect(response.citations.first).to have_attributes(url: a_string_matching(%r{\Ahttps?://}))
        expect(response.citations.first.title).not_to be_empty
        expect(chat.ask('What year was that? Reply with the year only.').content).to include('2024')
      end

      it 'streams a search and collects the citations from the last chunk' do
        chunks = []
        response = chat.with_provider_tools(web_search: { count: 3 })
                       .ask('Search the web: when was Ruby 3.4.0 released? One sentence.') { |chunk| chunks << chunk }

        expect(chunks.filter_map(&:content).join).to eq(response.content)
        expect(response.citations).not_to be_empty
      end
    end

    context "with openai/#{model_for(:openai, :reasoning_effort)}" do
      let(:chat) do
        RubyLLM.chat(model: model_for(:openai, :reasoning_effort), provider: :openai).with_provider_tools(:web_search)
      end

      it 'searches and records the tool call items with the sources they found' do
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.')

        expect(response.server_tool_calls.map(&:type)).to include('web_search_call')
        expect(response.web_sources.map(&:url)).to include(start_with('https://'))
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)
        expect(response.raw_content).to be_an(Array)

        followup = chat.ask('Thanks. Now just say OK.')
        expect(followup.content).to be_present
      end

      it 'streams searches and counts the ones it bills' do
        chunks = []
        response = chat.ask('Search the web: what is the latest stable Ruby version?') { |chunk| chunks << chunk }

        expect(chunks).not_to be_empty
        expect(response.server_tool_calls.map(&:type)).to include('web_search_call')
        expect(response.web_sources.map(&:url)).to include(start_with('https://'))
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)
      end
    end

    context "with azure/#{model_for(:azure, :thinking)}" do
      let(:chat) do
        RubyLLM.chat(model: model_for(:azure, :thinking), provider: :azure, protocol: :responses)
               .with_provider_tools(:web_search)
      end

      it 'searches, returns the sources, and counts the searches Azure bills' do
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.')

        expect(response.server_tool_calls.map(&:type)).to include('web_search_call')
        expect(response.web_sources.map(&:url)).to include(start_with('https://'))
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)

        followup = chat.ask('Thanks. Now just say OK.')
        expect(followup.content).to be_present
      end
    end

    context "with meta/#{model_for(:meta)}" do
      let(:chat) { RubyLLM.chat(model: model_for(:meta), provider: :meta).with_provider_tools(:web_search) }

      it 'searches, returns the sources, and replays them' do
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.')

        expect(response.web_sources.map(&:url)).to include(start_with('https://'))

        followup = chat.ask('Thanks. Now just say OK.')
        expect(followup.content).to be_present
      end
    end

    context "with gemini/#{model_for(:gemini, :provider_tools)}" do
      let(:chat) do
        RubyLLM.chat(model: model_for(:gemini, :provider_tools), provider: :gemini).with_provider_tools(:web_search)
      end

      it 'grounds the answer and exposes the queries it ran' do
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.')

        expect(response.server_tool_calls.map(&:type)).to include('google_search')
        expect(response.citations).not_to be_empty
        expect(response.web_sources).not_to be_empty
        expect(response.web_sources.map(&:url)).to all(include('grounding-api-redirect'))
        expect(response.web_sources.map(&:title)).to all(be_present)
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)
        expect(response.server_tool_calls.filter_map(&:search_suggestions).join).to include('<style>')
      end

      it 'streams the grounding and counts the searches it ran' do
        chunks = []
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.') do |chunk|
          chunks << chunk
        end

        expect(chunks).not_to be_empty
        expect(response.server_tool_calls.map(&:type)).to include('google_search')
        expect(response.citations).not_to be_empty
        expect(response.web_sources.map(&:url)).to include(start_with('https://'))
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)
        expect(chunks.flat_map(&:server_tool_calls).filter_map(&:search_suggestions).join).to include('<style>')
      end
    end

    context "with vertexai/#{model_for(:vertexai)}" do
      let(:chat) { RubyLLM.chat(model: model_for(:vertexai), provider: :vertexai).with_provider_tools(:web_search) }

      it 'grounds the answer and lists the pages it used' do
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.')

        expect(response.web_sources).not_to be_empty
        expect(response.web_sources.map(&:url)).to all(include('grounding-api-redirect'))
      end

      it 'streams the grounding and lists the pages it used' do
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.') { |_| nil }

        expect(response.web_sources).not_to be_empty
        expect(response.web_sources.map(&:url)).to all(include('grounding-api-redirect'))
      end
    end

    context "with openrouter/#{model_for(:openrouter, :provider_tools)}" do
      let(:chat) do
        RubyLLM.chat(model: model_for(:openrouter, :provider_tools),
                     provider: :openrouter).with_provider_tools(:web_search)
      end

      it 'searches transparently, returning citations and usage counters' do
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.')

        expect(response.citations).not_to be_empty
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)
      end

      it 'streams searches and counts them' do
        chunks = []
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.') do |chunk|
          chunks << chunk
        end

        expect(chunks).not_to be_empty
        expect(response.content).to be_present
        # OpenAI's search tags its citation links with ?utm_source=openai; RubyLLM keeps the URL as given.
        expect(response.citations.map(&:url)).to include(start_with('https://www.ruby-lang.org/en/downloads/'))
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)
      end
    end

    context "with xai/#{model_for(:xai, :provider_tools)}" do
      let(:chat) do
        RubyLLM.chat(model: model_for(:xai, :provider_tools), provider: :xai).with_provider_tools(:web_search)
      end

      it 'searches, cites, and counts the sources it used' do
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.')

        expect(response.server_tool_calls).not_to be_empty
        expect(response.web_sources.map(&:url)).to include(start_with('https://'))
        expect(response.citations).not_to be_empty
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)
        expect(response.raw_content).to be_an(Array)
      end

      it 'streams searches and counts them' do
        response = chat.ask('Search the web: what is the latest stable Ruby version?') { |_chunk| nil }

        expect(response.citations).not_to be_empty
        expect(response.web_sources.map(&:url)).to include(start_with('https://'))
        expect(response.tokens.server_tool_use).to match('web_search_requests' => be_positive)
      end

      it 'replays search turns so the conversation can continue' do
        chat.ask('Search the web: what is the latest stable Ruby version?')
        followup = chat.ask('Thanks. Now just say OK.')

        expect(followup.content).to be_present
      end
    end

    context "with bedrock/#{model_for(:bedrock)}" do
      let(:chat) do
        RubyLLM.chat(model: model_for(:bedrock), provider: :bedrock).with_provider_tools(:web_search)
      end

      it 'grounds the answer with web citations' do
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.')

        expect(response.server_tool_calls.map(&:type)).to include('server_tool_use')
        expect(response.server_tool_calls.map(&:type)).to include('nova_grounding_result')
        expect(response.citations).not_to be_empty
        expect(response.citations.first.url).to be_present
        expect(response.content).to be_present
      end

      it 'streams grounded turns' do
        chunks = []
        response = chat.ask('Search the web: what is the latest stable Ruby version? Cite your source.') do |chunk|
          chunks << chunk
        end

        expect(chunks.any? { |chunk| chunk.server_tool_calls.any? }).to be true
        expect(response.server_tool_calls.map(&:type)).to include('server_tool_use')
        expect(response.citations).not_to be_empty
        expect(response.content).to be_present
      end
    end
  end

  describe 'responses protocol dialects' do
    context "with xai/#{model_for(:xai, :provider_tools)}" do
      it 'chats on the Responses endpoint by default' do
        chat = RubyLLM.chat(model: model_for(:xai, :provider_tools), provider: :xai)
        response = chat.ask('What is 2 + 2? Just the number.')

        expect(response.raw.env.url.path).to end_with('/responses')
        expect(response.content).to include('4')
        expect(response.thinking).to be_present

        followup = chat.ask('Now multiply that by 3. Just the number.')
        expect(followup.content).to include('12')
      end
    end

    context "with azure/#{model_for(:azure, :thinking)}" do
      let(:chat) { RubyLLM.chat(model: model_for(:azure, :thinking), provider: :azure, protocol: :responses) }

      it 'chats on the openai/v1 responses endpoint' do
        response = chat.ask('What is 2 + 2? Just the number.')

        expect(response.raw.env.url.path).to end_with('/openai/v1/responses')
        expect(response.content).to include('4')
        expect(response.thinking&.signature).to be_present

        followup = chat.ask('Now multiply that by 3. Just the number.')
        expect(followup.content).to include('12')
      end

      it 'streams responses' do
        chunks = []
        response = chat.ask('What is 2 + 2? Just the number.') { |chunk| chunks << chunk }

        expect(chunks).not_to be_empty
        expect(response.content).to include('4')
      end

      it 'round-trips tool calls' do
        weather = Class.new(RubyLLM::Tool) do
          def self.name = 'Weather'
          description 'Gets current weather for a location'
          parameter :latitude, description: 'Latitude (e.g., 52.5200)'
          parameter :longitude, description: 'Longitude (e.g., 13.4050)'

          def execute(latitude:, longitude:)
            "Current weather at #{latitude}, #{longitude}: 15°C, Wind: 10 km/h"
          end
        end

        response = chat.with_tools(weather).ask("What's the weather at 52.5200, 13.4050?")

        expect(response.content).to include('15')
      end
    end

    context "with deepseek/#{model_for(:deepseek)}" do
      let(:chat) { RubyLLM.chat(model: model_for(:deepseek), provider: :deepseek, protocol: :responses) }

      it 'chats with reasoning text on the opt-in Responses protocol' do
        response = chat.ask('What is 2 + 2? Just the number.')

        expect(response.raw.env.url.path).to end_with('/responses')
        expect(response.content).to include('4')
        expect(response.thinking&.text).to be_present

        followup = chat.ask('Multiply that answer by 3. Just the number.')

        expect(followup.content).to include('12')
      end

      it 'streams reasoning deltas' do
        chunks = []
        response = chat.ask('What is 2 + 2? Just the number.') { |chunk| chunks << chunk }

        expect(chunks).not_to be_empty
        expect(chunks.any?(&:thinking)).to be true
        expect(response.content).to include('4')
      end
    end
  end

  describe 'bedrock mantle web fetch' do
    let(:chat) { RubyLLM.chat(model: 'openai.gpt-5.6-luna', provider: :bedrock, protocol: :mantle_responses) }

    it 'renders the web fetch alias as the web search tool that fetches pages' do
      payload = chat.with_provider_tools(web_fetch: { external_web_access: false }).render

      expect(payload[:tools]).to eq([{ type: 'web_search', external_web_access: false }])
    end

    it 'opens a public page' do
      response = chat.with_provider_tools(web_fetch: { external_web_access: false }).ask(
        'Open https://rubyllm.com/ and tell me in one short sentence what that page says RubyLLM is.'
      )

      expect(response.content).to include('Ruby')
      expect(response.server_tool_calls).to include(
        have_attributes(input: include('type' => 'open_page', 'url' => a_string_starting_with('https://rubyllm.com')))
      )
    end
  end

  describe 'perplexity hosted tools' do
    let(:chat) { RubyLLM.chat(model: model_for(:perplexity), provider: :perplexity) }

    it 'renders the web fetch and code execution aliases as its own tools' do
      payload = chat.with_provider_tools(:web_fetch, :code_execution).render

      expect(payload[:tools]).to eq([{ type: 'fetch_url' }, { type: 'sandbox' }])
    end

    it 'fetches a public page and counts the fetch' do
      response = chat.with_provider_tools(:web_fetch).ask(
        'Use fetch_url to read https://www.ruby-lang.org/en/news/2024/12/25/ruby-3-4-0-released/. ' \
        'Which parser does that release make the default? One word.'
      )

      expect(response.content).to match(/Prism/i)
      expect(response.server_tool_calls).to include(have_attributes(type: 'fetch_url_results'))
      expect(response.tokens.server_tool_use).to eq('web_fetch_requests' => 1)
    end

    it 'runs code in its sandbox and continues from the local transcript' do
      response = chat.with_provider_tools(:code_execution).ask(
        'Use the sandbox to compute 123456789 * 987654321. Reply with only the product.'
      )

      expect(response.content).to include('121932631112635269')
      expect(response.server_tool_calls).to include(have_attributes(type: 'sandbox_results'))
      expect(response.tokens.server_tool_use).to eq('code_execution_requests' => 1)
      expect(chat.ask('Without running anything, what was the result?').content).to include('121932631112635269')
    end

    it 'streams a sandbox run' do
      chunks = []
      response = chat.with_provider_tools(:code_execution).ask('Use the sandbox to multiply 37 by 19.') do |chunk|
        chunks << chunk
      end

      expect(chunks.filter_map(&:content).join).to eq(response.content)
      expect(response.content).to include('703')
      expect(response.server_tool_calls).to include(have_attributes(type: 'sandbox_results'))
    end
  end

  describe 'code execution' do
    context "with bedrock/#{model_for(:bedrock)}" do
      let(:chat) do
        RubyLLM.chat(model: model_for(:bedrock), provider: :bedrock).with_provider_tools(:code_execution)
      end

      it 'runs code server-side, keeps the result, and continues from the local transcript' do
        response = chat.ask('Use the code interpreter to compute 123456789 * 987654321. Reply with only the product.')

        expect(response.content).to include('121932631112635269')
        expect(response.server_tool_calls).to include(have_attributes(name: 'nova_code_interpreter'))
        expect(response.server_tool_calls).to include(have_attributes(type: 'nova_code_interpreter_result'))
        follow_up = chat.ask('Without running anything, what was the result?')
        expect(follow_up.content.delete(',')).to include('121932631112635269')
      end

      it 'streams a code interpreter run' do
        chunks = []
        response = chat.ask('Use the code interpreter to multiply 37 by 19.') { |chunk| chunks << chunk }

        expect(chunks.filter_map(&:content).join).to eq(response.content)
        expect(response.content).to include('703')
        expect(response.server_tool_calls).to include(have_attributes(name: 'nova_code_interpreter'))
      end
    end

    context "with anthropic/#{model_for(:anthropic)}" do
      let(:chat) do
        RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic).with_provider_tools(:code_execution)
      end

      it 'runs code server-side and returns the result blocks' do
        response = chat.ask('Use code execution to compute 123456789 * 987654321 and report the exact product.')

        expect(response.server_tool_calls).not_to be_empty
        expect(response.content.delete(',')).to include('121932631112635269')
      end
    end

    context "with gemini/#{model_for(:gemini, :provider_tools)}" do
      let(:chat) do
        RubyLLM.chat(model: model_for(:gemini, :provider_tools), provider: :gemini).with_provider_tools(:code_execution)
      end

      it 'runs code server-side and replays the turn' do
        response = chat.ask('Use code execution to compute 123456789 * 987654321 and report the exact product.')

        expect(response.server_tool_calls.map(&:type)).to include('executable_code')
        expect(response.content.delete(',')).to include('121932631112635269')

        followup = chat.ask('Thanks. Now just say OK.')
        expect(followup.content).to be_present
      end
    end
  end
end
