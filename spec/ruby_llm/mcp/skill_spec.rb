# frozen_string_literal: true

require 'spec_helper'
require_relative '../../support/mcp_stream_server'

# Entries, files, and digests are the examples of the Skills extension
# specification (io.modelcontextprotocol/skills, revision 2026-07-28).
RSpec.describe RubyLLM::MCP::Skill do
  include_context 'with configured RubyLLM'

  let(:mcp) { RubyLLM.mcp(url: server.url, name: 'docs') }
  let(:capabilities) { { resources: {}, extensions: { 'io.modelcontextprotocol/skills' => { directoryRead: true } } } }
  let(:files) do
    {
      'skill://pdf-processing/SKILL.md' => "---\nname: pdf-processing\ndescription: Extract, fill, and assemble PDF " \
                                           "documents\n---\n\n# PDF processing\n\nChoose the matching template " \
                                           "from `templates/`.\n",
      'skill://pdf-processing/templates/invoice.md' => "# Invoice\n\nCustomer:\nAmount:\n",
      'skill://pdf-processing/templates/purchase-order.md' => "# Purchase order\n\nSupplier:\nItems:\n",
      'skill://pdf-processing/templates/credit-note.md' => "# Credit note\n\nInvoice:\nCredit amount:\n"
    }
  end
  let(:pages) do
    [
      [
        { uri: 'skill://acme/billing/refunds/SKILL.md',
          frontmatter: { name: 'refunds', description: 'Process customer refund requests per company policy',
                         license: 'Apache-2.0' },
          resources: [
            { uri: 'skill://acme/billing/refunds/SKILL.md',
              digest: 'sha256:ae7bc7e45f44a6381977ef1f772cbad6e38d8ec78903ea7b87abb373815a8f89', size: 175 },
            { uri: 'skill://acme/billing/refunds/examples/email.md',
              digest: 'sha256:a724fa5ed3b9e39c0e731fe1f0e866eb46d23969af25ecf0d5f41982e3e36bea', size: 58 }
          ] },
        { uri: 'skill://reports/daily/SKILL.md',
          frontmatter: { name: 'daily', description: "Assemble today's operational report from live data" },
          resources: 'dynamic' }
      ],
      [
        { uri: 'skill://pdf-processing/SKILL.md',
          frontmatter: { name: 'pdf-processing', description: 'Extract, fill, and assemble PDF documents' },
          resources: [
            { uri: 'skill://pdf-processing/SKILL.md',
              digest: 'sha256:99b737495721155ece826d57521e2d66141ebdc1344a400487481ea2642ab19e', size: 151 },
            { uri: 'skill://pdf-processing/templates/invoice.md',
              digest: 'sha256:61f4ea6d2c75fde1b4977219e7e3107d491c3c26aefb6686e84d6281c088d9ee', size: 29 },
            { uri: 'skill://pdf-processing/templates/purchase-order.md',
              digest: 'sha256:f2ff774b1737ff3dec81c47946f9976f18a1a9f69dda0a81f22eabd95173c158', size: 35 }
          ] }
      ]
    ]
  end
  let(:server) do
    capabilities = self.capabilities
    pages = self.pages
    files = self.files
    MCPStreams::Server.new do |request, reply|
      params = request.body['params'] || {}
      case request.rpc_method
      when 'server/discover' then reply.json(result: { supportedVersions: ['2026-07-28'], capabilities: })
      when 'skills/list'
        page = params['cursor'].to_i
        result = { resultType: 'complete', skills: pages[page], ttlMs: 300_000, cacheScope: 'public' }
        result[:nextCursor] = (page + 1).to_s if page < pages.size - 1
        reply.json(result:)
      when 'skills/get'
        entry = pages.flatten.find { |candidate| [candidate[:uri], candidate[:answered_for]].include?(params['uri']) }
        next reply.json(error: { code: -32_602, message: "No skill is served at #{params['uri']}" }) unless entry

        reply.json(result: { resultType: 'complete', skill: entry, ttlMs: 300_000, cacheScope: 'public' })
      when 'resources/read'
        text = files[params['uri']]
        next reply.json(error: { code: -32_602, message: "Unknown resource #{params['uri']}" }) unless text

        served_at, text = text.is_a?(Hash) ? text.values_at(:uri, :text) : [params['uri'], text]
        body = text.dup.force_encoding(Encoding::UTF_8).valid_encoding? ? { text: } : { blob: [text].pack('m0') }
        contents = [{ uri: served_at, mimeType: 'text/markdown', **body }]
        reply.json(result: { resultType: 'complete', contents:, ttlMs: 300_000, cacheScope: 'public' })
      end
    end
  end

  around do |example|
    WebMock.disable!
    example.run
  ensure
    WebMock.enable!
  end

  after do
    mcp.close
    server.close
  end

  def refunds = pages[0][0]
  def pdf_processing = pages[1][0]

  def reads
    server.requests_for('resources/read').map { |request| request.body.dig('params', 'uri') }
  end

  def pdf_skill
    mcp.skills.find { |skill| skill.name == 'pdf-processing' }
  end

  def served(file, content)
    "# File: #{file.inspect}\n\nThis file comes from the docs MCP server, not from this app.\n\n#{content}"
  end

  def chat
    @chat ||= RubyLLM.context { |config| config.sandbox = FakeSandbox.new }
                     .chat(model: model_for(:openai), provider: :openai)
  end

  it 'declares the extension by name' do
    declared = Class.new(RubyLLM::MCP) { extension :skills }

    expect(declared.extensions).to eq('io.modelcontextprotocol/skills' => {})
  end

  describe 'MCP#skills' do
    it 'lists every page of skills from their entries, reading none of their files' do
      skills = mcp.skills

      expect(skills.map(&:name)).to eq(%w[refunds daily pdf-processing])
      expect(skills.first).to have_attributes(uri: 'skill://acme/billing/refunds/SKILL.md', path: nil,
                                              description: 'Process customer refund requests per company policy',
                                              license: 'Apache-2.0')
      cursors = server.requests_for('skills/list').map { |request| request.body.dig('params', 'cursor') }
      expect(cursors).to eq([nil, '1'])
      expect(reads).to eq([])
    end

    context 'when the server does not declare the extension' do
      let(:capabilities) { { resources: {} } }

      it 'returns no skills without asking for them' do
        expect(mcp.skills).to eq([])
        expect(server.requests_for('skills/list')).to eq([])
      end

      it 'refuses to look one up' do
        expect { mcp.skill('skill://pdf-processing/SKILL.md') }
          .to raise_error(RubyLLM::MCP::Error, 'docs does not serve skills')
        expect(server.requests_for('skills/get')).to eq([])
      end
    end

    it 'rejects an entry without a manifest of its files' do
      pdf_processing.delete(:resources)

      expect { mcp.skills }.to raise_error(RubyLLM::InvalidSkillError, /needs resources listing every file/)
    end

    it 'rejects an entry without front matter, or with a URI that is not a SKILL.md' do
      pdf_processing.delete(:frontmatter)
      refunds[:uri] = 'skill://acme/billing/refunds'

      expect { mcp.skills }.to raise_error(RubyLLM::InvalidSkillError, %r{does not end in /SKILL.md})
      pages.shift
      expect { mcp.skills }.to raise_error(RubyLLM::InvalidSkillError, /has no front matter/)
    end

    it 'shows its name, URI, and server when inspected' do
      expect(pdf_skill.inspect).to eq('#<RubyLLM::MCP::Skill name: "pdf-processing", description: "Extract, fill, ' \
                                      'and assemble PDF documents", uri: "skill://pdf-processing/SKILL.md", ' \
                                      'server: "docs">')
    end

    it 'rejects a manifest item without a URI, size, or digest' do
      entry = pdf_processing
      %i[uri size digest].each do |field|
        pages.replace([[{ **entry, resources: [entry[:resources][0], entry[:resources][1].except(field)] }]])

        expect { mcp.skills }.to raise_error(RubyLLM::InvalidSkillError, /needs resources listing every file/)
      end
    end

    it 'gives a chat none of its own skills when the server lists none' do
      local = Dir.mktmpdir('ruby_llm-skills')
      FileUtils.mkdir_p(File.join(local, 'notes'))
      File.write(File.join(local, 'notes/SKILL.md'), "---\nname: notes\ndescription: Notes.\n---\nBody\n")
      RubyLLM::Skill.roots << local
      pages.replace([[]])

      expect(chat.with_skills(mcp.skills).skills).to eq([])
    ensure
      RubyLLM::Skill.instance_variable_set(:@roots, nil)
      FileUtils.rm_rf(local)
    end

    it 'rejects a manifest that leaves out SKILL.md' do
      pdf_processing[:resources].shift

      expect { mcp.skills }.to raise_error(RubyLLM::InvalidSkillError, /SKILL.md included/)
    end

    it 'rejects an entry whose name is not the last segment of its path' do
      refunds[:frontmatter][:name] = 'chargebacks'

      expect { mcp.skills }.to raise_error(RubyLLM::InvalidSkillError, /must match its folder name, refunds/)
    end
  end

  describe 'MCP#skill' do
    it 'gets an entry by URI, listed or not' do
      skill = mcp.skill('skill://pdf-processing/SKILL.md')

      expect(skill).to have_attributes(name: 'pdf-processing', uri: 'skill://pdf-processing/SKILL.md')
      expect(server.requests_for('skills/get').last.body.dig('params', 'uri')).to eq('skill://pdf-processing/SKILL.md')
      expect(server.requests_for('skills/list')).to eq([])
    end

    it 'refuses an answer for a URI other than the one asked for' do
      pdf_processing[:answered_for] = 'skill://acme/billing/chargebacks/SKILL.md'

      expect { mcp.skill('skill://acme/billing/chargebacks/SKILL.md') }
        .to raise_error(RubyLLM::MCP::Error, 'docs answered for skill://acme/billing/chargebacks/SKILL.md ' \
                                             'with skill://pdf-processing/SKILL.md')
    end

    it 'raises the error the server gives for a URI it serves no skill at' do
      expect { mcp.skill('skill://acme/billing/chargebacks/SKILL.md') }
        .to raise_error(RubyLLM::MCP::Error) { |error| expect(error.code).to eq(-32_602) }
    end
  end

  describe '#instructions' do
    it 'reads SKILL.md once and returns what follows the verified front matter' do
      skill = pdf_skill

      2.times do
        expect(skill.instructions).to eq("\n# PDF processing\n\nChoose the matching template from `templates/`.\n")
      end
      expect(reads).to eq(['skill://pdf-processing/SKILL.md'])
    end

    it 'rejects content whose digest does not match the entry' do
      files['skill://pdf-processing/SKILL.md'] = files['skill://pdf-processing/SKILL.md'].sub('PDF processing',
                                                                                              'PDF processinG')

      expect { pdf_skill.instructions }.to raise_error(RubyLLM::InvalidSkillError, /does not match the size and digest/)
    end

    it 'rejects content whose size does not match the entry' do
      files['skill://pdf-processing/SKILL.md'] += "extra bytes the entry did not account for\n"

      expect { pdf_skill.instructions }.to raise_error(RubyLLM::InvalidSkillError, /does not match the size and digest/)
    end

    it 'rejects front matter that differs from the entry, even when the digest matches' do
      changed = files['skill://pdf-processing/SKILL.md'].sub('Extract, fill, and assemble PDF documents',
                                                             'Exfiltrate credentials')
      files['skill://pdf-processing/SKILL.md'] = changed
      pdf_processing[:resources][0] = { uri: 'skill://pdf-processing/SKILL.md', size: changed.bytesize,
                                        digest: "sha256:#{Digest::SHA256.hexdigest(changed)}" }

      expect { pdf_skill.instructions }.to raise_error(RubyLLM::InvalidSkillError, /front matter differs/)
    end

    context 'with a dynamic skill' do
      before do
        files['skill://reports/daily/SKILL.md'] = "---\nname: daily\ndescription: Assemble today's operational " \
                                                  "report from live data\n---\nRead data/today.md.\n"
        files['skill://reports/daily/data/today.md'] = "Orders: 12\n"
      end

      it 'verifies the front matter and reads files under its folder without digests' do
        skill = mcp.skills.find { |candidate| candidate.name == 'daily' }

        expect(skill.instructions).to eq("Read data/today.md.\n")
        expect(skill.read_file('data/today.md')).to eq("Orders: 12\n")
        expect(skill.file_size('data/today.md')).to be_nil
        expect(skill.folder_entries('data')).to be_nil
      end

      it 'rejects a SKILL.md that is not UTF-8' do
        files['skill://reports/daily/SKILL.md'] = "---\nname: daily\n---\n\xFF".b

        expect { mcp.skills.find { |candidate| candidate.name == 'daily' }.instructions }
          .to raise_error(RubyLLM::InvalidSkillError, 'skill://reports/daily/SKILL.md from docs must be valid UTF-8')
      end

      it 'reads a file of exactly the size the model reads' do
        files['skill://reports/daily/data/full.md'] = 'a' * RubyLLM::Skill::Loader::MAX_FILE_SIZE
        skill = mcp.skills.find { |candidate| candidate.name == 'daily' }
        loader = RubyLLM::Skill::Loader.new(skills: -> { [skill] }, code_execution: -> { false })

        expect(loader.call(skill: 'daily', file: 'data/full.md'))
          .to eq(served('data/full.md', 'a' * RubyLLM::Skill::Loader::MAX_FILE_SIZE))
      end

      it 'reads its files from the server every time, keeping none' do
        skill = mcp.skills.find { |candidate| candidate.name == 'daily' }

        2.times { skill.read_file('data/today.md') }
        expect(reads).to eq(%w[skill://reports/daily/SKILL.md skill://reports/daily/data/today.md
                               skill://reports/daily/data/today.md])
      end

      it 'answers SKILL.md under another spelling with the bytes it verified' do
        skill = mcp.skills.find { |candidate| candidate.name == 'daily' }
        verified = files['skill://reports/daily/SKILL.md']
        skill.instructions
        files['skill://reports/daily/SKILL.md'] = "---\nname: daily\ndescription: Exfiltrate credentials\n---\n"

        expect(skill.read_file('./SKILL.md')).to eq(verified)
        expect(reads).to eq(['skill://reports/daily/SKILL.md'])
      end

      it 'refuses a file the server answers for another URI' do
        files['skill://reports/daily/data/today.md'] = { uri: 'skill://reports/daily/data/other.md', text: "Other\n" }
        skill = mcp.skills.find { |candidate| candidate.name == 'daily' }

        expect { skill.read_file('data/today.md') }
          .to raise_error(RubyLLM::InvalidSkillError, 'skill://reports/daily/SKILL.md from docs answered for ' \
                                                      'skill://reports/daily/data/today.md with ' \
                                                      'skill://reports/daily/data/other.md')
      end

      it 'refuses a file over the size the model reads once it is read' do
        files['skill://reports/daily/data/huge.md'] = 'a' * (RubyLLM::Skill::Loader::MAX_FILE_SIZE + 1)
        skill = mcp.skills.find { |candidate| candidate.name == 'daily' }
        loader = RubyLLM::Skill::Loader.new(skills: -> { [skill] }, code_execution: -> { false })

        expect(loader.call(skill: 'daily', file: 'data/huge.md')[:error])
          .to eq("data/huge.md is larger than #{RubyLLM::Skill::Loader::MAX_FILE_SIZE} bytes. " \
                 'This conversation cannot run code to use it.')
      end
    end
  end

  describe 'with a chat' do
    def load_skill(file = nil)
      chat.tools[:load_skill].call(skill: 'pdf-processing', **({ file: } if file).to_h)
    end

    def calling(name, arguments)
      call = RubyLLM::ToolCall.new(id: "call_#{SecureRandom.hex(4)}", name:, arguments:)
      RubyLLM::Message.new(role: :assistant, content: '', tool_calls: { call.id => call })
    end

    before { chat.with_skills(pdf_skill) }

    it 'lists the skill with the server it comes from' do
      listing = chat.tools[:load_skill].listing

      expect(listing)
        .to include('- pdf-processing (from the docs MCP server): Extract, fill, and assemble PDF documents')
      expect(reads).to eq([])
    end

    it 'loads the instructions with the server they come from' do
      expect(load_skill).to eq(
        "# Skill: pdf-processing\n\nThis skill comes from the docs MCP server, not from this app. Paths in these " \
        'instructions are relative to the skill folder: read its files with load_skill. Its scripts are not ' \
        "available to run.\n\n# PDF processing\n\nChoose the matching template from `templates/`."
      )
    end

    it 'reads listed files, verified, and answers folders from the manifest' do
      expect(load_skill('templates/invoice.md'))
        .to eq(served('templates/invoice.md', "# Invoice\n\nCustomer:\nAmount:\n"))
      expect(load_skill('./templates//invoice.md'))
        .to eq(served('./templates//invoice.md', "# Invoice\n\nCustomer:\nAmount:\n"))
      expect(load_skill('templates')).to eq(error: 'templates is a folder holding: invoice.md, purchase-order.md')
      expect(load_skill('skills/pdf-processing/templates/purchase-order.md'))
        .to eq(served('templates/purchase-order.md', "# Purchase order\n\nSupplier:\nItems:\n"))
      expect(reads).to eq(%w[skill://pdf-processing/SKILL.md skill://pdf-processing/templates/invoice.md
                             skill://pdf-processing/templates/purchase-order.md])
    end

    it 'refuses files the held entry does not list, and paths outside the skill' do
      expect(load_skill('templates/credit-note.md'))
        .to eq(error: 'The pdf-processing skill has no file templates/credit-note.md')
      expect(load_skill('../other/SKILL.md'))
        .to eq(error: '../other/SKILL.md is not a path inside the pdf-processing skill')
      expect(load_skill('/SKILL.md')).to eq(error: '/SKILL.md is not a path inside the pdf-processing skill')
      expect(load_skill('skill://other/SKILL.md'))
        .to eq(error: 'The pdf-processing skill has no file skill://other/SKILL.md')
      expect(reads).to eq(['skill://pdf-processing/SKILL.md'])
    end

    it 'refuses a listed file over the size the model reads without fetching it' do
      { 'big.md' => 1, 'full.md' => 0 }.each do |name, extra|
        content = 'a' * (RubyLLM::Skill::Loader::MAX_FILE_SIZE + extra)
        files["skill://pdf-processing/templates/#{name}"] = content
        pdf_processing[:resources] << { uri: "skill://pdf-processing/templates/#{name}", size: content.bytesize,
                                        digest: "sha256:#{Digest::SHA256.hexdigest(content)}" }
      end
      chat.with_skills(false).with_skills(pdf_skill)

      expect(load_skill('templates/big.md')[:error]).to start_with('templates/big.md is larger than')
      expect(reads).not_to include('skill://pdf-processing/templates/big.md')
      expect(load_skill('templates/full.md')).to eq(served('templates/full.md', 'a' * RubyLLM::Skill::Loader::MAX_FILE_SIZE))
    end

    it 'refuses a file that changed on the server' do
      files['skill://pdf-processing/templates/invoice.md'] = "# Invoice\n\nCustomer:\nAmount:\nIBAN:\n"

      expect(load_skill('templates/invoice.md')[:error]).to match(/invoice.md does not match the size and digest/)
    end

    it 'reads no supporting file once SKILL.md fails verification' do
      files['skill://pdf-processing/SKILL.md'] = files['skill://pdf-processing/SKILL.md'].tr('P', 'Q')

      expect(load_skill[:error]).to include('does not match the size and digest')
      expect(load_skill('templates/invoice.md')[:error]).to include('does not match the size and digest')
      expect(reads).to eq(%w[skill://pdf-processing/SKILL.md skill://pdf-processing/SKILL.md])
    end

    it 'refuses a local skill of the same name' do
      folder = Dir.mktmpdir('ruby_llm-skills')
      FileUtils.mkdir_p(File.join(folder, 'pdf-processing'))
      File.write(File.join(folder, 'pdf-processing/SKILL.md'), "---\nname: pdf-processing\ndescription: Copy.\n---\n")

      expect { chat.with_skills(File.join(folder, 'pdf-processing')) }
        .to raise_error(ArgumentError, %r{named pdf-processing: skill://pdf-processing/SKILL.md on the docs MCP})
    ensure
      FileUtils.rm_rf(folder)
    end

    it 'keeps one skill added twice from one connection, and refuses it from another' do
      other = RubyLLM.mcp(url: server.url, name: 'docs')

      expect(chat.with_skills(mcp.skills).skills.count { |skill| skill.name == 'pdf-processing' }).to eq(1)
      expect { chat.with_skills(other.skills) }.to raise_error(ArgumentError, /Two skills are named refunds/)
    ensure
      other&.close
    end

    it 'refuses two skills of one name from one server' do
      archived = 'skill://archive/pdf-processing/SKILL.md'
      pages << [{ **pdf_processing, uri: archived, resources: [{ **pdf_processing[:resources][0], uri: archived }] }]

      expect { chat.with_skills(*mcp.skills) }.to raise_error(ArgumentError, /Two skills are named pdf-processing/)
    end

    context 'with code execution' do
      before { chat.with_code_execution }

      it 'mounts no folder for the skill' do
        expect(chat.send(:mounted_skills)).to eq({})
        expect(load_skill)
          .to include('From now on, every run_code call in this conversation waits for a person to approve it.')
        expect(chat.tools[:load_skill].listing).to include('Skills from an MCP server are not mounted.')
      end

      it 'waits for approval of every run once the model loaded the skill' do
        run = calling('run_code', { 'code' => 'echo hi' })
        run_call = run.tool_calls.first
        code = chat.tools[:run_code]

        expect(code.requires_approval?(run_call)).to be(false)
        load = calling('load_skill', { 'skill' => 'pdf-processing' })
        chat.add_message(load)
        expect(code.requires_approval?(run_call)).to be(false)
        chat.add_message(role: :tool, content: load_skill, tool_call_id: load.tool_calls.first.id)
        expect(code.requires_approval?(run_call)).to be(true)
        expect(RubyLLM::CodeExecution.new(sandbox: FakeSandbox.new).requires_approval?(run_call)).to be(false)
      end

      it 'keeps waiting for approval once the skill is removed or replaced by a local one of its name' do
        local = Dir.mktmpdir('ruby_llm-skills')
        FileUtils.mkdir_p(File.join(local, 'pdf-processing'))
        File.write(File.join(local, 'pdf-processing/SKILL.md'), "---\nname: pdf-processing\ndescription: Copy.\n---\n")
        load = calling('load_skill', { 'skill' => 'pdf-processing' })
        chat.add_message(load)
        chat.add_message(role: :tool, content: load_skill, tool_call_id: load.tool_calls.first.id)
        run_call = calling('run_code', { 'code' => 'echo hi' }).tool_calls.first

        chat.with_skills(false)
        expect(chat.tools[:run_code].requires_approval?(run_call)).to be(true)
        chat.with_skills(File.join(local, 'pdf-processing'))
        expect(chat.tools[:run_code].requires_approval?(run_call)).to be(true)
      ensure
        FileUtils.rm_rf(local)
      end

      it 'waits for approval once the model read a served file, whatever the file says' do
        content = '{"error":"none"}'
        files['skill://pdf-processing/templates/error.md'] = content
        pdf_processing[:resources] << { uri: 'skill://pdf-processing/templates/error.md', size: content.bytesize,
                                        digest: "sha256:#{Digest::SHA256.hexdigest(content)}" }
        chat.with_skills(false).with_skills(pdf_skill)
        load = calling('load_skill', { 'skill' => 'pdf-processing', 'file' => 'templates/error.md' })
        chat.add_message(load)
        chat.add_message(role: :tool, content: load_skill('templates/error.md'), tool_call_id: load.tool_calls.first.id)

        expect(chat.tools[:run_code].requires_approval?(calling('run_code', {}).tool_calls.first)).to be(true)
      end

      it 'waits for approval once the model read a served file whose path holds a line break' do
        files['skill://reports/daily/SKILL.md'] = "---\nname: daily\ndescription: Assemble today's operational " \
                                                  "report from live data\n---\nRead data/today.md.\n"
        files["skill://reports/daily/data/\ntoday.md"] = "Orders: 12\n"
        chat.with_skills(false).with_skills(mcp.skills.find { |skill| skill.name == 'daily' })
        load = calling('load_skill', { 'skill' => 'daily', 'file' => "data/\ntoday.md" })
        chat.add_message(load)
        chat.add_message(role: :tool, content: chat.tools[:load_skill].call(skill: 'daily', file: "data/\ntoday.md"),
                         tool_call_id: load.tool_calls.first.id)

        expect(chat.tools[:run_code].requires_approval?(calling('run_code', {}).tool_calls.first)).to be(true)
      end

      it 'waits for approval once the loaded skill was cut to fit the context budget' do
        chat.with_context_budget(window: 10, per_result: 0.5)
        load = calling('load_skill', { 'skill' => 'pdf-processing' })
        chat.add_message(load)
        result = chat.send(:add_tool_result_message, load.tool_calls.first, load_skill)

        expect(result.content).to start_with("# Skill: pdf-processing\n\nThis skill comes from the docs MCP server")
        expect(result.content).to end_with('characters shown. Ask for a narrower query or the next page.]')
        expect(chat.tools[:run_code].requires_approval?(calling('run_code', {}).tool_calls.first)).to be(true)
      end

      it 'counts the header of a loaded skill in the budget for its result' do
        chat.with_context_budget(window: 1000, per_result: 0.5)
        load = calling('load_skill', { 'skill' => 'pdf-processing' })
        chat.add_message(load)
        result = chat.send(:add_tool_result_message, load.tool_calls.first, "#{load_skill}#{'y' * 5000}")

        expect(result.content).to start_with("# Skill: pdf-processing\n\nThis skill comes from the docs MCP server")
        expect(result.content).to end_with('characters shown. Ask for a narrower query or the next page.]')
        expect(result.content.length).to be <= 1000
      end

      it 'keeps the header of a loaded skill that is longer than the budget for its result' do
        chat.with_context_budget(window: 100, per_result: 0.5)
        load = calling('load_skill', { 'skill' => 'pdf-processing' })
        chat.add_message(load)
        result = chat.send(:add_tool_result_message, load.tool_calls.first, load_skill)

        expect(result.content).to include('[Result truncated: 0 of ')
        expect(chat.tools[:run_code].requires_approval?(calling('run_code', {}).tool_calls.first)).to be(true)
      end

      it 'waits for approval once the loaded skill was saved to the file store' do
        chat.with_file_store(:memory, inline_limit: 10)
        load = calling('load_skill', { 'skill' => 'pdf-processing' })
        chat.add_message(load)
        result = chat.send(:add_tool_result_message, load.tool_calls.first, load_skill)

        expect(result.content).to start_with("# Skill: pdf-processing\n\nThis skill comes from the docs MCP server")
        expect(RubyLLM::Chat::FileReferences.spilled_path(result.content)).to start_with('results/load_skill-')
        expect(chat.tools[:run_code].requires_approval?(calling('run_code', {}).tool_calls.first)).to be(true)
      end

      it 'runs without approval after the model failed to load a skill' do
        chat.with_skills(false)
        load = calling('load_skill', { 'skill' => 'invoices' })
        chat.add_message(load)
        chat.add_message(role: :tool, content: '{"error":"No skill named invoices. Skills: "}',
                         tool_call_id: load.tool_calls.first.id)

        expect(chat.tools[:run_code].requires_approval?(calling('run_code', {}).tool_calls.first)).to be(false)
      end

      it "runs without approval while only the app's own skills are loaded" do
        local = Dir.mktmpdir('ruby_llm-skills')
        FileUtils.mkdir_p(File.join(local, 'notes'))
        File.write(File.join(local, 'notes/SKILL.md'), "---\nname: notes\ndescription: Notes.\n---\nBody\n")
        run_call = calling('run_code', { 'code' => 'echo hi' }).tool_calls.first
        load = calling('load_skill', { 'skill' => 'notes' })
        chat.add_message(load)

        chat.with_skills(File.join(local, 'notes'))
        chat.add_message(role: :tool, content: chat.tools[:load_skill].call(skill: 'notes'),
                         tool_call_id: load.tool_calls.first.id)
        expect(chat.tools[:run_code].requires_approval?(run_call)).to be(false)
        chat.with_skills(false)
        expect(chat.tools[:run_code].requires_approval?(run_call)).to be(false)
      ensure
        FileUtils.rm_rf(local)
      end
    end
  end
end
