# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat, :live do
  include_context 'with configured RubyLLM'

  let(:store) { RubyLLM::FileStore::Memory.new }
  let(:source) { "def fib(n):\n    if n <= 1:\n        return n\n    return fib(n - 1) + fib(n - 2)\n" }

  before { store.write('lib/fib.py', source) }

  def task
    'Read lib/fib.py, then rename the function fib to fibonacci everywhere in that file. Change only that file.'
  end

  it 'applies an OpenAI patch to the file store' do
    chat = RubyLLM.chat(model: model_for(:openai, :native_shell), provider: :openai)
                  .with_file_store(store)
                  .with_provider_tools({ type: 'apply_patch' })
    requests = []
    chat.before_request { |payload| requests << JSON.parse(JSON.generate(payload)) }

    chat.ask("Make the change with the apply_patch tool. #{task}")

    expect(requests.last['input'])
      .to include(a_hash_including('type' => 'apply_patch_call_output', 'status' => 'completed'))
    expect(store.read('lib/fib.py')).to include('def fibonacci(n):', 'fibonacci(n - 1)')
  end

  it 'edits the file store through the Anthropic text editor' do
    chat = RubyLLM.chat(model: model_for(:anthropic, :native_shell), provider: :anthropic)
                  .with_file_store(store)
                  .with_provider_tools({ type: 'text_editor_20250728', name: 'str_replace_based_edit_tool' })
    requests = []
    chat.before_request { |payload| requests << JSON.parse(JSON.generate(payload)) }

    chat.ask("Use your text editor tool for this. #{task}")

    replayed = requests.last['messages'].flat_map { |message| Array(message['content']) }
    expect(replayed).to include(a_hash_including('type' => 'tool_use', 'name' => 'str_replace_based_edit_tool'))
    expect(store.read('lib/fib.py')).to include('def fibonacci(n):', 'fibonacci(n - 1)')
  end
end
