# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat do
  include_context 'with configured RubyLLM'

  let(:requests) { [] }
  let(:store) { RubyLLM::FileStore::Memory.new }

  def respond(url, bodies)
    stub_request(:post, url).to_return do |request|
      requests << JSON.parse(request.body)
      body = bodies.shift or raise 'Unexpected request'
      { body: JSON.generate(body), headers: { 'Content-Type' => 'application/json' } }
    end
  end

  def read_by_model(chat, path)
    chat.tools[:read_file].call(path:)
  end

  describe 'with the apply_patch tool on the Responses API' do
    let(:model) { model_for(:openai) }
    let(:chat) do
      RubyLLM.chat(model:, provider: :openai).with_file_store(store, tools: %i[read write edit delete])
             .with_provider_tools({ type: 'apply_patch' })
    end

    def patch_call(operation, call_id: 'call_Rjsqzz96C5xzPb0jUWJFRTNW')
      { type: 'apply_patch_call', status: 'completed', call_id:, operation: }
    end

    def turns(*outputs)
      respond('https://api.openai.com/v1/responses', outputs.map do |output|
        { id: 'resp_fixture', object: 'response', status: 'completed', model:, output:,
          usage: { input_tokens: 10, output_tokens: 2 } }
      end)
    end

    def finish
      [{ type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'Done' }] }]
    end

    def output_item
      requests.last['input'].find { |item| item['type'] == 'apply_patch_call_output' }
    end

    it 'applies an update to a file the model read and reports it completed' do
      store.write('lib/fib.py', "def fib(n):\n    if n <= 1:\n        return n\n    return fib(n-1) + fib(n-2)\n")
      read_by_model(chat, 'lib/fib.py')
      diff = "@@\n-def fib(n):\n+def fibonacci(n):\n     if n <= 1:\n         return n\n" \
             "-    return fib(n-1) + fib(n-2)\n+    return fibonacci(n-1) + fibonacci(n-2)\n"
      turns([patch_call({ type: 'update_file', path: 'lib/fib.py', diff: })], finish)

      chat.ask('Rename fib to fibonacci')

      expect(store.read('lib/fib.py')).to eq(
        "def fibonacci(n):\n    if n <= 1:\n        return n\n    return fibonacci(n-1) + fibonacci(n-2)\n"
      )
      expect(output_item).to include('call_id' => 'call_Rjsqzz96C5xzPb0jUWJFRTNW', 'status' => 'completed')
      call = chat.messages.find(&:tool_call?).tool_calls.values.first
      expect(call).to have_attributes(name: 'edit_file', remote?: false)
    end

    it 'creates a file from the added lines' do
      turns([patch_call({ type: 'create_file', path: 'run.py', diff: "+from lib.fib import fibonacci\n+print(1)\n" })],
            finish)

      chat.ask('Add run.py')

      expect(store.read('run.py')).to eq("from lib.fib import fibonacci\nprint(1)\n")
      expect(output_item['status']).to eq('completed')
    end

    it 'removes deleted lines whole' do
      store.write('list.txt', "one\ntwo\nthree\n")
      read_by_model(chat, 'list.txt')
      turns([patch_call({ type: 'update_file', path: 'list.txt', diff: "@@\n-one\n-two\n three\n" })], finish)

      chat.ask('Keep only the last line')

      expect(store.read('list.txt')).to eq("three\n")
    end

    it 'empties a file whose every line is deleted' do
      store.write('list.txt', "one\ntwo\n")
      read_by_model(chat, 'list.txt')
      turns([patch_call({ type: 'update_file', path: 'list.txt', diff: "@@\n-one\n-two\n" })], finish)

      chat.ask('Clear the list')

      expect(store.read('list.txt')).to eq('')
    end

    it 'removes the last line with its newline, whether or not the file ends with one' do
      store.write('ended.txt', "one\n")
      store.write('open.txt', "zero\none")
      %w[ended.txt open.txt].each { |path| read_by_model(chat, path) }
      diff = "@@\n-one\n*** End of File\n"
      turns([patch_call({ type: 'update_file', path: 'ended.txt', diff: }, call_id: 'call_ended'),
             patch_call({ type: 'update_file', path: 'open.txt', diff: }, call_id: 'call_open')], finish)

      chat.ask('Drop the last line')

      expect([store.read('ended.txt'), store.read('open.txt')]).to eq(['', "zero\n"])
    end

    it 'keeps a file without a final newline that way when its last line changes' do
      store.write('open.txt', "zero\none")
      read_by_model(chat, 'open.txt')
      turns([patch_call({ type: 'update_file', path: 'open.txt', diff: "@@\n-one\n+two\n*** End of File\n" })], finish)

      chat.ask('Rename the last line')

      expect(store.read('open.txt')).to eq("zero\ntwo")
    end

    it 'fails a hunk whose lines match only part of a line' do
      store.write('list.txt', "someone\n")
      read_by_model(chat, 'list.txt')
      turns([patch_call({ type: 'update_file', path: 'list.txt', diff: "@@\n-one\n+two\n" })], finish)

      chat.ask('Rename one')

      expect(store.read('list.txt')).to eq("someone\n")
      expect(output_item).to include('status' => 'failed', 'output' => 'Edit 1: old_text does not appear in list.txt.')
    end

    it 'fails an end of file hunk whose lines are not the last ones' do
      store.write('list.txt', "one\ntwo\nthree\n")
      read_by_model(chat, 'list.txt')
      turns([patch_call({ type: 'update_file', path: 'list.txt', diff: "@@\n-two\n+2\n*** End of File\n" })], finish)

      chat.ask('Change the last line')

      expect(store.read('list.txt')).to eq("one\ntwo\nthree\n")
      expect(output_item['status']).to eq('failed')
    end

    it 'keeps the line endings of a CRLF file' do
      store.write('crlf.txt', "one\r\ntwo\r\n")
      read_by_model(chat, 'crlf.txt')
      turns([patch_call({ type: 'update_file', path: 'crlf.txt', diff: "@@\n one\n-two\n+2\n" })], finish)

      chat.ask('Change two')

      expect(store.read('crlf.txt')).to eq("one\r\n2\r\n")
    end

    it 'runs a patch call before a function call that follows it' do
      store.write('old.py', "pass\n")
      read = { type: 'function_call', call_id: 'call_read', name: 'read_file', arguments: '{"path":"old.py"}' }
      turns([patch_call({ type: 'delete_file', path: 'old.py' }), read], finish)

      chat.ask('Remove old.py, then read it')

      expect(chat.messages.find(&:tool_call?).tool_calls.map(&:name)).to eq(%w[delete_file read_file])
      expect(chat.messages.reverse.find(&:tool_result?).tool_error_message).to include('There is no file at old.py')
    end

    it 'keeps a streamed patch call before the function call that follows it' do
      patch = patch_call({ type: 'delete_file', path: 'old.py' })
      read = { type: 'function_call', call_id: 'call_read', name: 'read_file', arguments: '{"path":"old.py"}' }
      events = [{ type: 'response.output_item.added', output_index: 1, item: read.merge(arguments: '') },
                { type: 'response.output_item.done', output_index: 1, item: read },
                { type: 'response.completed',
                  response: { id: 'resp_fixture', status: 'completed', model:, output: [patch, read],
                              usage: { input_tokens: 10, output_tokens: 2 } } }]
      body = events.map { |event| "event: #{event[:type]}\ndata: #{JSON.generate(event)}\n\n" }.join
      stub_request(:post, 'https://api.openai.com/v1/responses')
        .to_return(body:, headers: { 'Content-Type' => 'text/event-stream' })

      reply = chat.ask_later('Remove old.py, then read it').generate { nil }

      expect(reply.tool_calls.map(&:name)).to eq(%w[delete_file read_file])
    end

    it 'applies each hunk of an update under nested anchors' do
      store.write('a.py', "class A:\n    def one(self):\n        return 1\n\n    def two(self):\n        return 3\n")
      read_by_model(chat, 'a.py')
      diff = "@@ class A:\n@@     def two(self):\n-        return 3\n+        return 2\n*** End of File\n"
      turns([patch_call({ type: 'update_file', path: 'a.py', diff: })], finish)

      chat.ask('Make two return 2')

      expect(store.read('a.py')).to end_with("def two(self):\n        return 2\n")
    end

    it 'applies patch calls from a streamed response' do
      patch = patch_call({ type: 'delete_file', path: 'old.py' })
      events = [{ type: 'response.completed',
                  response: { id: 'resp_fixture', status: 'completed', model:, output: [patch],
                              usage: { input_tokens: 10, output_tokens: 2 } } }]
      body = events.map { |event| "event: #{event[:type]}\ndata: #{JSON.generate(event)}\n\n" }.join
      stub_request(:post, 'https://api.openai.com/v1/responses')
        .to_return(body:, headers: { 'Content-Type' => 'text/event-stream' })

      reply = chat.ask_later('Remove old.py').generate { nil }

      expect(reply.tool_calls.values.map(&:name)).to eq(%w[delete_file])
    end

    it 'deletes a file' do
      store.write('old.py', "pass\n")
      turns([patch_call({ type: 'delete_file', path: 'old.py' })], finish)

      chat.ask('Remove old.py')

      expect(store.exist?('old.py')).to be(false)
      expect(output_item['status']).to eq('completed')
    end

    it 'reports a patch that cannot apply as failed' do
      store.write('lib/fib.py', "def fib(n):\n    return n\n")
      turns([patch_call({ type: 'update_file', path: 'lib/fib.py', diff: "@@\n-def fib(n):\n+def fibonacci(n):\n" })],
            finish)

      chat.ask('Rename fib')

      expect(output_item).to include('status' => 'failed', 'output' => 'Edit 1: Read lib/fib.py before you change it.')
    end
  end

  describe 'with the text editor tool on Anthropic' do
    let(:model) { model_for(:anthropic) }
    let(:chat) do
      RubyLLM.chat(model:, provider: :anthropic).with_file_store(store)
             .with_provider_tools({ type: 'text_editor_20250728', name: 'str_replace_based_edit_tool' })
    end

    def editor_turn(input, id: 'toolu_editor')
      { id: "msg_#{id}", type: 'message', role: 'assistant', model:, stop_reason: 'tool_use',
        content: [{ type: 'tool_use', id:, name: 'str_replace_based_edit_tool', input: }],
        usage: { input_tokens: 10, output_tokens: 2 } }
    end

    def done
      { id: 'msg_done', type: 'message', role: 'assistant', model:, stop_reason: 'end_turn',
        content: [{ type: 'text', text: 'Done' }], usage: { input_tokens: 10, output_tokens: 2 } }
    end

    def turns(*bodies)
      respond('https://api.anthropic.com/v1/messages', bodies)
    end

    it 'views, replaces, and inserts through the file tools and replays the editor calls' do
      store.write('primes.py', "for num in range(2, limit):\n    print(num)\n")
      turns(editor_turn({ command: 'view', path: 'primes.py' }, id: 'toolu_view'),
            editor_turn({ command: 'str_replace', path: 'primes.py', old_str: 'for num in range(2, limit):',
                          new_str: 'for num in range(2, limit + 1):' }, id: 'toolu_replace'),
            editor_turn({ command: 'insert', path: 'primes.py', insert_line: 0, insert_text: "\"\"\"Primes.\"\"\"\n" },
                        id: 'toolu_insert'),
            done)

      chat.ask('Fix the off-by-one error')

      expect(store.read('primes.py')).to eq("\"\"\"Primes.\"\"\"\nfor num in range(2, limit + 1):\n    print(num)\n")
      calls = chat.messages.select(&:tool_call?).flat_map { |message| message.tool_calls.values.map(&:name) }
      expect(calls).to eq(%w[read_file edit_file edit_file])
      replayed = requests.last['messages'].flat_map { |message| Array(message['content']) }
      expect(replayed.select { |block| block['type'] == 'tool_use' }.map { |block| block['name'] }.uniq)
        .to eq(['str_replace_based_edit_tool'])
      expect(requests.first['tools'].map { |tool| tool['name'] })
        .to eq(%w[list_files read_file search_files write_file edit_file str_replace_based_edit_tool])
    end

    it 'creates a file' do
      turns(editor_turn({ command: 'create', path: 'test_primes.py', file_text: "import unittest\n" }), done)

      chat.ask('Add a test')

      expect(store.read('test_primes.py')).to eq("import unittest\n")
    end

    it 'lists a folder and reads a range of lines' do
      store.write('src/a.rb', "one\ntwo\nthree\n")
      turns(editor_turn({ command: 'view', path: 'src/' }, id: 'toolu_list'),
            editor_turn({ command: 'view', path: 'src/a.rb', view_range: [2, -1] }, id: 'toolu_rest'),
            editor_turn({ command: 'view', path: 'src/a.rb', view_range: [1, 2] }, id: 'toolu_range'),
            done)

      chat.ask('Look around')

      calls = chat.messages.select(&:tool_call?).flat_map { |message| message.tool_calls.values }
      expect(calls.map { |call| [call.name, call.arguments] })
        .to eq([['list_files', { 'path' => 'src/' }], ['read_file', { 'path' => 'src/a.rb', 'offset' => 2 }],
                ['read_file', { 'path' => 'src/a.rb', 'offset' => 1, 'limit' => 2 }]])
    end

    it 'lists a folder named without a trailing slash' do
      store.write('src/a.rb', "one\n")
      turns(editor_turn({ command: 'view', path: 'src' }, id: 'toolu_src'),
            editor_turn({ command: 'view', path: 'empty/' }, id: 'toolu_empty'),
            editor_turn({ command: 'view', path: 'nowhere' }, id: 'toolu_nowhere'),
            editor_turn({ command: 'view', path: '../outside' }, id: 'toolu_outside'), done)

      chat.ask('Look around')

      calls = chat.messages.select(&:tool_call?).flat_map { |message| message.tool_calls.values }
      expect(calls.map(&:name)).to eq(%w[list_files list_files read_file read_file])
    end

    it 'leaves a turn without an editor call as it is' do
      protocol = RubyLLM::Protocols::Anthropic.allocate
      read = RubyLLM::ToolCall.new(id: 'id_1', provider_call_id: 'toolu_1', name: 'read_file',
                                   arguments: { 'path' => 'notes.md' })
      message = RubyLLM::Message.new(role: :assistant, content: '', tool_calls: [read])

      expect(protocol.route_native_tool_calls(message, chat.tools)).to equal(message)
    end

    it 'leaves the editor calls to a tool of the same name' do
      editor = Class.new(RubyLLM::Tool) do
        description 'Edits notes'
        parameter :command
        parameter :path
        def self.tool_name = 'str_replace_based_edit_tool'
        define_method(:execute) { |command:, path:| "#{command} #{path}" }
      end
      turns(editor_turn({ command: 'view', path: 'notes.md' }), done)

      chat.with_tools(editor).ask('Look')

      call = chat.messages.find(&:tool_call?).tool_calls.values.first
      expect(call.name).to eq('str_replace_based_edit_tool')
      expect(chat.messages.find(&:tool_result?).content).to eq('view notes.md')
    end

    it 'reads what it can of a range with lines that are not integers' do
      store.write('notes.md', (1..9).map { |number| "line #{number}\n" }.join)
      ranges = [%w[2 3], [nil, 5], [4, nil], [4, '5'], [8], '2-3']
      turns(*ranges.each_with_index.map do |range, index|
        editor_turn({ command: 'view', path: 'notes.md', view_range: range }, id: "toolu_#{index}")
      end, done)

      chat.ask('Read the notes')

      calls = chat.messages.select(&:tool_call?).flat_map { |message| message.tool_calls.values }
      expect(calls.map(&:name).uniq).to eq(['read_file'])
      expect(calls.map { |call| call.arguments.values_at('offset', 'limit') })
        .to eq([[2, 2], [nil, nil], [4, nil], [4, 2], [8, nil], [nil, nil]])
    end

    it 'asks again for an editor call whose arguments are not JSON' do
      store.write('notes.md', "one\n")
      start = { type: 'message_start', message: { id: 'msg_1', role: 'assistant', model:, usage: { input_tokens: 1 } } }
      call = { type: 'tool_use', id: 'toolu_bad', name: 'str_replace_based_edit_tool', input: {} }
      events = [start, { type: 'content_block_start', index: 0, content_block: call },
                { type: 'content_block_delta', index: 0,
                  delta: { type: 'input_json_delta', partial_json: '{"command": view}' } },
                { type: 'content_block_stop', index: 0 },
                { type: 'message_delta', delta: { stop_reason: 'tool_use' }, usage: { output_tokens: 2 } },
                { type: 'message_stop' }]
      answer = [start, { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } },
                { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'Done' } },
                { type: 'content_block_stop', index: 0 },
                { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage: { output_tokens: 1 } },
                { type: 'message_stop' }]
      stream = lambda do |list|
        { body: list.map { |event| "event: #{event[:type]}\ndata: #{JSON.generate(event)}\n\n" }.join,
          headers: { 'Content-Type' => 'text/event-stream' } }
      end
      stub_request(:post, 'https://api.anthropic.com/v1/messages').to_return(stream.call(events), stream.call(answer))

      chat.ask('Look') { |_chunk| nil }

      expect(chat.messages.find(&:tool_result?).tool_error_message)
        .to start_with('The arguments for str_replace_based_edit_tool were not valid JSON')
    end
  end
end
