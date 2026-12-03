# frozen_string_literal: true

require 'rails_helper'
require 'active_support/testing/time_helpers'
require_relative '../../support/query_helpers'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  include ActiveSupport::Testing::TimeHelpers

  after { travel_back }

  let(:executions) { [] }
  let(:requests) { [] }
  let(:first_call) { "call_#{SecureRandom.hex(4)}" }
  let(:second_call) { "call_#{SecureRandom.hex(4)}" }
  let(:lookup_tool) do
    runs = executions
    Class.new(RubyLLM::Tool) do
      define_method(:name) { 'lookup' }
      define_method(:execute) do
        runs << :lookup
        'found'
      end
    end
  end

  # What a worker leaves when it dies after one of two tools finished and
  # before the placeholder for its result was filled: its claims on the
  # chat and on the unfinished call outlive it by up to a lease.
  def crashed_chat(*later_questions)
    chat = Chat.create!(model: model_for(:openai))
    chat.add_message(role: :user, content: 'Look twice')
    calls = [first_call, second_call].to_h { |id| [id, RubyLLM::ToolCall.new(id:, name: 'lookup', arguments: {})] }
    chat.add_message(role: :assistant, content: '', tool_calls: calls)
    chat.add_message(role: :tool, content: 'found', tool_call_id: first_call)
    placeholder = chat.messages.create!(role: :assistant, content: '')
    later_questions.each { |question| chat.messages.create!(role: :user, content: question) }
    claimed_until = RubyLLM::ActiveRecord::RunClaims::CLAIM_LEASE.seconds.from_now
    Chat.where(id: chat.id).update_all(claim_token: 'crashed', claimed_until:)
    RubyLLM::ActiveRecord::ToolCall.where(tool_call_id: second_call).update_all(claimed_until:)
    [chat, placeholder]
  end

  def resumed(chat)
    Chat.find(chat.id).with_tools(lookup_tool).tap do |record|
      allow(record.to_llm.provider).to receive(:complete) do |messages, **|
        requests << messages
        RubyLLM::Message.new(role: :assistant, content: 'Answered', input_tokens: 1, output_tokens: 1)
      end
    end
  end

  def sent
    requests.last.map { |message| [message.role, message.content, message.tool_call_id].compact }
  end

  def result_of(tool_call_id)
    RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id:).result
  end

  it 'waits for the claims of the crashed worker to expire' do
    chat, = crashed_chat
    chat = resumed(chat)

    chat.complete

    expect(executions).to be_empty
    expect(requests).to be_empty
    expect(chat).to be_running
    expect(chat).to be_waiting
  end

  # The crashed worker may have run the call before it died, so the model
  # hears it was interrupted rather than the call running twice.
  it 'answers the unfinished call as interrupted once the claims expire, without running it again' do
    chat, placeholder = crashed_chat
    travel RubyLLM::ActiveRecord::RunClaims::CLAIM_LEASE + 1
    chat = resumed(chat)
    interrupted = { error: 'The tool call did not finish. ' \
                           'The call may have partly run, so check before trying it again.' }.to_json

    expect(chat.complete.content).to eq('Answered')
    expect(executions).to be_empty
    expect(sent).to eq([[:user, 'Look twice'], [:assistant, ''], [:tool, 'found', first_call],
                        [:tool, interrupted, second_call]])
    expect(result_of(second_call).content).to eq(interrupted)
    expect(Message.exists?(placeholder.id)).to be(false)
  end

  describe 'a tool result that fails to save' do
    def failures
      @failures ||= [ActiveRecord::Deadlocked.new('deadlock detected')]
    end

    def asked_chat
      resumed(Chat.create!(model: model_for(:openai))).tap do |chat|
        calls = { first_call => RubyLLM::ToolCall.new(id: first_call, name: 'lookup', arguments: {}) }
        allow(chat.to_llm.provider).to receive(:complete)
          .and_return(RubyLLM::Message.new(role: :assistant, content: '', tool_calls: calls))
      end
    end

    def fail_to_save_result(chat)
      errors = failures
      allow(chat).to receive(:persist_new_message).and_wrap_original do |create|
        create.call.tap do |record|
          allow(record).to receive(:save!).and_wrap_original do |save, **options|
            raise errors.shift if record.role == 'tool' && errors.any?

            save.call(**options)
          end
        end
      end
    end

    it 'leaves its call interrupted, so the retried job answers' do
      chat = asked_chat
      fail_to_save_result(chat)
      expect { chat.ask('Look') }.to raise_error(ActiveRecord::Deadlocked)

      retried = resumed(Chat.find(chat.id))

      expect(retried.complete.content).to eq('Answered')
      expect(requests.last.last.content).to include('did not finish')
      expect(executions).to eq([:lookup])
    end

    it 'leaves its call interrupted when the failure follows the recorded result' do
      chat = asked_chat
      allow(chat).to receive(:link_usage_entries).and_wrap_original do |link, message|
        raise failures.shift if message.role == :tool && failures.any?

        link.call(message)
      end
      expect { chat.ask('Look') }.to raise_error(ActiveRecord::Deadlocked)

      expect(resumed(Chat.find(chat.id)).complete.content).to eq('Answered')
      expect(executions).to eq([:lookup])
    end

    it 'leaves its call interrupted when looking up the call fails' do
      chat = asked_chat
      saving_result = false
      allow(chat).to receive(:persist_message_completion).and_wrap_original do |persist, message|
        saving_result = message&.role == :tool
        persist.call(message)
      ensure
        saving_result = false
      end
      allow(chat).to receive(:find_tool_call).and_wrap_original do |find, id|
        raise failures.shift if saving_result && failures.any?

        find.call(id)
      end
      expect { chat.ask('Look') }.to raise_error(ActiveRecord::Deadlocked)

      retried = resumed(Chat.find(chat.id))

      expect(retried.complete.content).to eq('Answered')
      expect(requests.last.last.content).to include('did not finish')
      expect(executions).to eq([:lookup])
    end
  end

  # What a worker leaves when it is killed while the reply streams: the
  # blank placeholder the reply streamed into, and its claim on the chat.
  def killed_stream_chat
    chat = Chat.create!(model: model_for(:openai))
    chat.add_message(role: :user, content: 'Hello')
    placeholder = chat.messages.create!(role: :assistant, content: '')
    Chat.where(id: chat.id).update_all(claim_token: 'killed', claimed_until: 1.second.ago)
    [chat, placeholder]
  end

  it 'replaces the blank placeholder of a killed stream with the resumed reply' do
    chat, placeholder = killed_stream_chat
    chat = resumed(chat)

    expect(chat.complete.content).to eq('Answered')
    expect(Message.exists?(placeholder.id)).to be(false)
    expect(Chat.find(chat.id).messages.order(:id).map { |message| [message.role, message.content] })
      .to eq([%w[user Hello], %w[assistant Answered]])
  end

  it 'keeps a blank reply that recorded usage when the next run writes after it' do
    chat, placeholder = killed_stream_chat
    chat.ruby_llm_usages.create!(message: placeholder, operation: 'chat', provider: 'openai', model: 'gpt-4.1',
                                 status: 'succeeded')
    chat = resumed(chat)

    chat.send(:exclusively, -> {}) { chat.send(:persist_new_message) }

    expect(Message.exists?(placeholder.id)).to be(true)
  end

  it 'keeps a reply that saved only its thinking when the next run writes after it' do
    chat, placeholder = killed_stream_chat
    placeholder.update!(thinking_text: 'Pondering')
    chat = resumed(chat)

    chat.send(:exclusively, -> {}) { chat.send(:persist_new_message) }

    expect(Message.exists?(placeholder.id)).to be(true)
  end

  it 'keeps a blank reply that has a finish reason when the next run writes after it' do
    chat, placeholder = killed_stream_chat
    placeholder.update!(finish_reason: 'stop')
    chat = resumed(chat)

    chat.send(:exclusively, -> {}) { chat.send(:persist_new_message) }

    expect(Message.exists?(placeholder.id)).to be(true)
    expect(chat.messages.order(:id).last.id).to be > placeholder.id
  end

  # An application's own chat and message classes over the dummy app's
  # tables. Its messages read a finish reason of +pending+ as no finish
  # reason yet.
  def define_custom_classes(converts:)
    stub_const('PendingChat', Class.new(ActiveRecord::Base) do
      self.table_name = 'chats'
      def self.name = 'PendingChat'

      acts_as_chat messages: :pending_messages, message_class: 'PendingMessage', messages_foreign_key: :chat_id
    end)
    stub_const('PendingMessage', Class.new(ActiveRecord::Base) do
      self.table_name = 'messages'
      def self.name = 'PendingMessage'

      acts_as_message chat: :pending_chat, chat_class: 'PendingChat', chat_foreign_key: :chat_id,
                      broadcasts: false
      if converts
        def to_llm
          self[:finish_reason] == 'pending' ? RubyLLM::Message.new(role: :assistant, content: '') : super
        end
      else
        def finish_reason = super || 'pending'
      end
    end)
  end

  def killed_custom_stream(finish_reason:)
    chat = PendingChat.create!(model: model_for(:openai))
    chat.pending_messages.create!(role: :user, content: 'Hello')
    placeholder = chat.pending_messages.create!(role: :assistant, content: '', finish_reason:)
    PendingChat.where(id: chat.id).update_all(claim_token: 'killed', claimed_until: 1.second.ago)
    [PendingChat.find(chat.id), placeholder]
  end

  it 'removes the blank placeholder of a message class that converts its own records' do
    define_custom_classes(converts: true)
    chat, placeholder = killed_custom_stream(finish_reason: 'pending')

    chat.send(:exclusively, -> {}) { chat.send(:persist_new_message) }

    expect(PendingMessage.exists?(placeholder.id)).to be(false)
    expect(PendingMessage.where(chat_id: chat.id).pluck(:role)).to eq(%w[user assistant])
  end

  it 'reads the stored finish reason of a placeholder, as converting it does' do
    define_custom_classes(converts: false)
    chat, placeholder = killed_custom_stream(finish_reason: nil)

    chat.send(:exclusively, -> {}) { chat.send(:persist_new_message) }

    expect(PendingMessage.exists?(placeholder.id)).to be(false)
    expect(PendingMessage.where(chat_id: chat.id).pluck(:role)).to eq(%w[user assistant])
  end

  def carried_reads(chat)
    chat = resumed(chat)
    queries = nil
    chat.send(:exclusively, -> {}) do
      queries = QueryHelpers.matching(/ruby_llm_tool_calls|ruby_llm_usages|active_storage_attachments/) do
        chat.send(:persist_new_message)
      end
    end
    queries
  end

  it 'writes the first reply of a chat that has no messages yet' do
    chat = resumed(Chat.create!(model: model_for(:openai)))

    chat.send(:exclusively, -> {}) { chat.send(:persist_new_message) }

    expect(chat.messages.pluck(:role)).to eq(%w[assistant])
  end

  it "doesn't load what the last message carries when it isn't a reply" do
    chat = Chat.create!(model: model_for(:openai))
    chat.add_message(role: :user, content: 'Hello')

    expect(carried_reads(chat)).to be_empty
  end

  it "doesn't load what the last message carries when it is a tool result" do
    chat = Chat.create!(model: model_for(:openai))
    chat.add_message(role: :user, content: 'Look it up')
    tool_calls = { first_call => RubyLLM::ToolCall.new(id: first_call, name: 'lookup', arguments: {}) }
    chat.add_message(role: :assistant, content: '', tool_calls:)
    chat.add_message(role: :tool, content: 'found', tool_call_id: first_call)

    expect(carried_reads(chat)).to be_empty
  end

  it "doesn't load what the last message carries when it is a finished reply" do
    chat = Chat.create!(model: model_for(:openai))
    chat.add_message(role: :user, content: 'Hello')
    chat.messages.create!(role: :assistant, content: 'Hi', finish_reason: 'stop')

    expect(carried_reads(chat)).to be_empty
  end

  it 'leaves the placeholder of the run that took the chat over to it' do
    chat, = killed_stream_chat
    chat = resumed(chat)
    placeholder = nil

    chat.send(:exclusively, -> {}) do
      Chat.where(id: chat.id).update_all(claim_token: 'took over', claimed_until: 1.minute.from_now)
      placeholder = chat.messages.create!(role: :assistant, content: '')
      chat.send(:persist_new_message)
    end

    expect(Message.exists?(placeholder.id)).to be(true)
  end

  it 'leaves a blank placeholder alone outside a run that holds the claim' do
    chat, placeholder = killed_stream_chat
    chat = Chat.find(chat.id)

    chat.send(:persist_new_message)

    expect(Message.exists?(placeholder.id)).to be(true)
  end

  it 'runs the unfinished call once the claims expire when the crashed worker had not claimed it' do
    chat, = crashed_chat
    RubyLLM::ActiveRecord::ToolCall.where(tool_call_id: second_call).update_all(claimed_until: nil)
    travel RubyLLM::ActiveRecord::RunClaims::CLAIM_LEASE + 1
    chat = resumed(chat)

    expect(chat.complete.content).to eq('Answered')
    expect(executions).to eq([:lookup])
    expect(result_of(second_call).content).to eq('found')
  end

  it 'answers the unfinished call as unfinished once the user moved on' do
    chat, placeholder = crashed_chat('Hello?')
    travel RubyLLM::ActiveRecord::RunClaims::CLAIM_LEASE + 1
    chat = resumed(chat)

    expect(chat.complete.content).to eq('Answered')
    expect(executions).to be_empty
    expect(sent).to eq([[:user, 'Look twice'], [:assistant, ''], [:tool, 'found', first_call],
                        [:tool, '{"error":"The tool call did not finish."}', second_call], [:user, 'Hello?']])
    expect(result_of(second_call)).to be_nil
    expect(Message.exists?(placeholder.id)).to be(true)
  end
end
