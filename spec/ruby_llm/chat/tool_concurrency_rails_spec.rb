# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::Chat::ToolConcurrency do
  include_context 'with configured RubyLLM'

  let(:tool_calls) { %w[a b c].to_h { |id| [id, RubyLLM::ToolCall.new(id:, name: 'lookup', arguments: {})] } }

  def with_isolation(level)
    previous = ActiveSupport::IsolatedExecutionState.isolation_level
    ActiveSupport::IsolatedExecutionState.isolation_level = level
    yield
  ensure
    ActiveSupport::IsolatedExecutionState.isolation_level = previous
  end

  def abandoned_connections
    ActiveRecord::Base.connection_pool.connections.count do |connection|
      connection.in_use? && !connection.owner.alive?
    end
  end

  def reported_errors
    reports = []
    subscriber = Object.new
    subscriber.define_singleton_method(:report) { |error, **| reports << error }
    Rails.error.subscribe(subscriber)
    yield
    reports
  ensure
    Rails.error.unsubscribe(subscriber)
  end

  it 'leaves an error a tool thread raised for the caller to report' do
    reports = reported_errors do
      expect { described_class.run(:threads, tool_calls) { raise ArgumentError, 'tool blew up' } }
        .to raise_error(ArgumentError, 'tool blew up')
    end

    expect(reports).to be_empty
  end

  def run_rounds(count)
    count.times do
      described_class.run(:fibers, tool_calls,
                          on_result: ->(*) { ActiveRecord::Base.connection.select_value('SELECT 1') }) do |call|
        ActiveRecord::Base.connection_pool.with_connection { |connection| connection.select_value('SELECT 1') }
        call.id
      end
    end
  end

  def on_other_shard
    Dir.mktmpdir do |directory|
      handler = ActiveRecord::Base.connection_handler
      database = File.join(directory, 'other.db')
      config = ActiveRecord::Base.connection_db_config.configuration_hash.merge(database:)
      handler.establish_connection(config, owner_name: ActiveRecord::Base, role: :writing, shard: :other)
      ActiveRecord::Base.connected_to(shard: :other) do
        ActiveRecord::Migration.suppress_messages { load Rails.root.join('db/schema.rb') }
        RubyLLM::ActiveRecord::Model.save_to_database
        yield
      end
    ensure
      handler.remove_connection_pool('ActiveRecord::Base', role: :writing, shard: :other)
    end
  end

  it "applies the caller's connection switches only once per call on a reused thread" do
    ActiveRecord::Base.connected_to(role: :reading) do
      ActiveRecord::Base.connected_to(shard: :other) do
        expected = ActiveRecord::Base.connected_to_stack.to_a
        results = described_class.run(:threads, tool_calls, workers: 1) do
          ActiveRecord::Base.connected_to_stack.to_a
        end

        expect(results.map(&:last)).to all(eq(expected))
        expect(ActiveRecord::Base.connected_to_stack).to eq(expected)
      end
    end
  end

  { threads: :thread, fibers: :fiber }.each do |mode, isolation|
    it "keeps tools from switching shards with #{mode} when the caller can't" do
      needs_async(mode)
      with_isolation(isolation) do
        ActiveRecord::Base.prohibit_shard_swapping do
          results = described_class.run(mode, tool_calls) { ActiveRecord::Base.shard_swapping_prohibited? }

          expect(results.map(&:last)).to eq([true] * tool_calls.size)
        end
        expect(described_class.run(mode, tool_calls) { ActiveRecord::Base.shard_swapping_prohibited? }.map(&:last))
          .to all(be_falsey)
      end
    end

    it "runs tools and saves their results on the caller's shard with #{mode}" do
      needs_async(mode)
      stub_const('Lookup', Class.new(RubyLLM::Tool) do
        def execute
          Chat.current_shard.to_s
        end
      end)

      with_isolation(isolation) do
        on_other_shard do
          chat = Chat.create!(model: model_for(:openai)).with_tools(Lookup).with_tool_options(concurrency: mode)
          chat.add_message(role: :user, content: 'Where?')
          chat.add_message(role: :assistant, content: '', tool_calls:)
          allow(chat.to_llm.provider).to receive(:complete).and_return(
            RubyLLM::Message.new(role: :assistant, content: 'Done', input_tokens: 1, output_tokens: 1)
          )

          chat.complete

          expect(chat.messages.where(role: 'tool').pluck(:content)).to eq(%w[other other other])
          expect(chat.messages.last.content).to eq('Done')
        end
      end
    end
  end

  context 'when Rails isolates execution state per fiber' do
    around { |example| with_isolation(:fiber) { example.run } }

    it 'returns the connections results leased inside a reactor' do
      ActiveRecord::Base.connection_pool.reap
      in_reactor { Rails.application.executor.wrap { run_rounds(3) } }

      expect(abandoned_connections).to eq(0)
    end

    it 'returns the connections results leased outside a reactor' do
      needs_async

      ActiveRecord::Base.connection_pool.reap
      Rails.application.executor.wrap { run_rounds(3) }

      expect(abandoned_connections).to eq(0)
    end

    it 'leaves an error a tool fiber raised for the caller to report' do
      needs_async

      reports = reported_errors do
        expect { described_class.run(:fibers, tool_calls) { raise ArgumentError, 'tool blew up' } }
          .to raise_error(ArgumentError, 'tool blew up')
      end

      expect(reports).to be_empty
    end

    it 'returns the connections a fiber job leases while persisting results' do
      stub_const('CountChats', Class.new(RubyLLM::Tool) do
        description 'Counts chats'

        def execute
          sleep 0.01
          Chat.count
        end
      end)
      rounds = Array.new(3) do
        calls = Array.new(3) { RubyLLM::ToolCall.new(id: "call_#{SecureRandom.hex(4)}", name: 'count_chats') }
        RubyLLM::Message.new(role: :assistant, content: '', tool_calls: calls.to_h { |call| [call.id, call] })
      end
      ActiveRecord::Base.connection_pool.reap

      in_reactor do
        Rails.application.executor.wrap do
          chat = Chat.create!(model: model_for(:openai)).with_tools(CountChats)
                     .with_tool_options(concurrency: :fibers)
                     .after_message { Message.connection.select_value('SELECT 1') }
          allow(chat.to_llm.provider).to receive(:complete)
            .and_return(*rounds, RubyLLM::Message.new(role: :assistant, content: 'Counted'))

          expect(chat.ask('Count the chats three times').content).to eq('Counted')
          expect(chat.messages.where(role: 'tool').count).to eq(9)
        end
      end

      expect(abandoned_connections).to eq(0)
    end
  end

  context 'when Rails isolates execution state per thread' do
    around { |example| with_isolation(:thread) { example.run } }

    it 'runs fiber tool calls in the execution state of a caller outside the executor' do
      needs_async

      stub_const('Workspace', Class.new(ActiveSupport::CurrentAttributes) { attribute :slug })
      Workspace.slug = 'acme'
      seen = Queue.new

      described_class.run(:fibers, tool_calls) do |call|
        sleep 0.01
        seen << Workspace.slug
        call.id
      end

      expect(Array.new(3) { seen.pop }).to all(eq('acme'))
      expect(Workspace.slug).to eq('acme')
    ensure
      Workspace.reset if defined?(Workspace)
    end
  end
end
