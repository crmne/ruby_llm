# frozen_string_literal: true

require 'rails_helper'
require 'active_support/testing/time_helpers'
require_relative '../../support/query_helpers'

RSpec.describe RubyLLM::ActiveRecord::ChatMethods do
  include_context 'with configured RubyLLM'

  include ActiveSupport::Testing::TimeHelpers

  let(:image_path) { File.expand_path('../../fixtures/ruby.png', __dir__) }
  let(:requests) { [] }
  let(:responses) { [] }
  let(:during_request) { [] }
  let(:chat) { Chat.create!(model: model_for(:openai)) }

  def echo_tool
    Class.new(RubyLLM::Tool) do
      description 'Echoes the given text'
      parameter :text, description: 'Text to echo'
      define_method(:name) { 'echo' }
      define_method(:execute) { |text:| text }
    end
  end

  # An echo tool that sends +message+ to the chat while it runs, as a
  # person does from the chat's page.
  def sending_tool(message)
    chat_id = chat.id
    Class.new(RubyLLM::Tool) do
      description 'Echoes the given text'
      parameter :text, description: 'Text to echo'
      define_method(:name) { 'echo' }
      define_method(:execute) do |text:|
        Chat.find(chat_id).ask_later(message)
        text
      end
    end
  end

  def job_for(chat, tool: echo_tool)
    Chat.find(chat.id).with_tools(tool).tap do |job|
      allow(job.to_llm.provider).to receive(:complete) do |messages, **|
        requests << messages.map { |message| [message.role, message.content.to_s] }
        during_request.shift&.call
        responses.shift || answer('Done')
      end
    end
  end

  def answer(content)
    RubyLLM::Message.new(role: :assistant, content:, input_tokens: 1, output_tokens: 1)
  end

  def tool_call
    calls = { 'call_1' => RubyLLM::ToolCall.new(id: 'call_1', name: 'echo', arguments: { 'text' => 'hello' }) }
    RubyLLM::Message.new(role: :assistant, content: '', tool_calls: calls, input_tokens: 1, output_tokens: 1)
  end

  def transcript(chat)
    chat.messages_association.reload.map { |message| [message.role.to_sym, message.content.to_s] }
  end

  def elsewhere(chat)
    Chat.find(chat.id)
  end

  it 'stores queued messages in their own table, oldest first' do
    sender = Chat.create!(model: model_for(:openai))

    first = chat.queue('Use the EU file', sender:)
    second = chat.queue('Then email it', steer: false)

    expect(first).to be_a(RubyLLM::ActiveRecord::QueuedMessage)
    expect(first).to have_attributes(chat:, sender:, content: 'Use the EU file', steer?: true)
    expect(second.steer?).to be(false)
    expect(first.queued_at).to eq(first.created_at)
    expect(chat.queued_messages.to_a).to eq([first, second])
    expect(chat.messages_association.count).to eq(0)
  end

  it 'takes a message another process queued at the next boundary of its run' do
    responses.push(tool_call, answer('Echoed'))
    job = job_for(chat)
    job.ask_later('Echo hello')
    during_request << -> { elsewhere(chat).queue('Use the EU file') }

    job.complete

    expect(requests.last).to eq([[:user, 'Echo hello'], [:assistant, ''], [:tool, 'hello'],
                                 [:user, 'Use the EU file']])
    expect(transcript(chat)).to eq([[:user, 'Echo hello'], [:assistant, ''], [:tool, 'hello'],
                                    [:user, 'Use the EU file'], [:assistant, 'Echoed']])
    expect(chat.queued_messages).to be_empty
  end

  it 'starts another loop for a steering message queued as the run releases the chat' do
    job = job_for(chat)
    job.ask_later('Hello')
    queued = false
    allow(job.to_llm).to receive(:complete).and_wrap_original do |original, *args, &block|
      original.call(*args, &block).tap do
        next if queued

        queued = true
        elsewhere(chat).queue('Wait for the turn', steer: false)
        elsewhere(chat).queue('Steer')
      end
    end

    job.complete

    expect(transcript(chat)).to eq([[:user, 'Hello'], [:assistant, 'Done'], [:user, 'Steer'],
                                    [:assistant, 'Done']])
    expect(chat.queued_messages.map(&:content)).to eq(['Wait for the turn'])
    expect(job).to be_complete
  end

  describe 'a message sent with ask_later while a run holds the chat' do
    it 'waits in the queue mid-reply, and the same run answers it next' do
      job = job_for(chat)
      job.ask_later('Hello')
      during = []
      during_request << lambda {
        elsewhere(chat).ask_later('And Q4')
        during << [transcript(chat), chat.queued_messages.map(&:content)]
      }

      job.complete

      expect(during).to eq([[[[:user, 'Hello']], ['And Q4']]])
      expect(transcript(chat)).to eq([[:user, 'Hello'], [:assistant, 'Done'], [:user, 'And Q4'],
                                      [:assistant, 'Done']])
      expect(chat.queued_messages).to be_empty
    end

    it 'queues a message when another job claims the chat after the busy check' do
      job = job_for(chat)
      job.ask_later('First')
      submission = elsewhere(chat)
      checked = Queue.new
      can_submit = Queue.new
      allow(submission).to receive(:running?).and_wrap_original do |running|
        running.call.tap do |busy|
          checked << busy
          raise 'Timed out waiting for the request' unless can_submit.pop(timeout: 10)
        end
      end

      sender = Thread.new { submission.ask_later('Second', with: image_path) }
      expect(checked.pop(timeout: 10)).to be(false)
      during_request << lambda {
        can_submit << true
        raise 'Timed out waiting for the submission' unless sender.join(10)

        expect(chat.queued_messages.pluck(:content)).to eq(['Second'])
      }

      job.complete
      job_for(chat).complete

      expect(requests).to eq([[[:user, 'First']], [[:user, 'First'], [:assistant, 'Done'], [:user, 'Second']]])
      expect(chat.messages_association.find_by!(content: 'Second').attachments.sole.filename.to_s).to eq('ruby.png')
      expect(chat.queued_messages).to be_empty
    ensure
      sender&.kill if sender&.alive?
      sender&.join
    end

    it 'joins after the tool round it was sent during' do
      responses.push(tool_call, answer('Echoed'))
      job = job_for(chat, tool: sending_tool('Use the EU file'))
      job.ask_later('Echo hello')

      job.complete

      expect(requests.last).to eq([[:user, 'Echo hello'], [:assistant, ''], [:tool, 'hello'],
                                   [:user, 'Use the EU file']])
      expect(transcript(chat).last).to eq([:assistant, 'Echoed'])
    end

    it 'is answered by the run when it arrives as the run lets the chat go, while a job that found the chat ' \
       'running leaves it' do
      job = job_for(chat)
      job.ask_later('Hello')
      bounced = nil
      allow(job).to receive(:release_run_claim).and_wrap_original do |release, *args|
        if bounced.nil?
          elsewhere(chat).ask_later('Sent as the reply ends')
          other = job_for(chat)
          other.complete
          bounced = other.running?
        end
        release.call(*args)
      end

      job.complete

      expect(bounced).to be(true)
      expect(requests.size).to eq(2)
      expect(transcript(chat)).to eq([[:user, 'Hello'], [:assistant, 'Done'], [:user, 'Sent as the reply ends'],
                                      [:assistant, 'Done']])
    end

    it 'is answered once the claim of a run that died expires' do
      chat.ask_later('Hello')
      Chat.where(id: chat.id).update_all(claim_token: 'died', claimed_until: 1.minute.from_now)
      elsewhere(chat).ask_later('Are you there?')
      bounced = job_for(chat)

      bounced.complete

      expect(bounced).to be_running
      expect(requests).to be_empty
      travel 1.minute + 1.second do
        job_for(chat).complete
      end
      expect(transcript(chat)).to eq([[:user, 'Hello'], [:user, 'Are you there?'], [:assistant, 'Done']])
    end
  end

  it 'keeps a waiting message queued while a job answers the question ask_later staged' do
    chat.ask_later('Summarize Q3')
    elsewhere(chat).queue('Then email it', steer: false)

    job_for(chat).complete

    expect(transcript(chat)).to eq([[:user, 'Summarize Q3'], [:assistant, 'Done']])
    expect(chat.queued_messages.map(&:content)).to eq(['Then email it'])
  end

  it 'checks for pending calls with the transcript another job just saved' do
    submission = elsewhere(chat)
    submission.to_llm
    job = job_for(chat)
    job.ask_later('Echo hello')
    responses << tool_call
    job.generate

    expect { submission.ask_later('Another question') }.to raise_error(RubyLLM::PendingToolCallsError)
    expect(transcript(chat).map(&:first)).to eq(%i[user assistant])
  end

  it 'leaves an interrupted run discoverable when staging fails' do
    job = job_for(chat)
    job.ask_later('Echo hello')
    responses << tool_call
    job.generate
    Chat.where(id: chat.id).update_all(claim_token: 'died', claimed_until: 1.minute.ago)

    expect { chat.ask_later('Another question') }.to raise_error(RubyLLM::PendingToolCallsError)
    expect(Chat.interrupted).to include(chat)
  end

  it 'restores the transcript and queue when staging fails after a queued message joins' do
    chat.queue('First')
    job = job_for(chat)
    allow(job).to receive(:add_message).with(role: :user, content: 'Second', attachments: nil)
                                       .and_raise(IOError, 'storage is down')

    expect { job.ask_later('Second') }.to raise_error(IOError, 'storage is down')
    expect(transcript(chat)).to be_empty
    expect(job.to_llm.messages).to be_empty
    expect(chat.queued_messages.pluck(:content)).to eq(['First'])
  end

  it 'restores the queue when a caller rescues a failed staging inside its own transaction' do
    chat.queue('First')
    job = job_for(chat)
    allow(job).to receive(:add_message).with(role: :user, content: 'Second', attachments: nil)
                                       .and_raise(IOError, 'storage is down')

    Chat.transaction do
      job.ask_later('Second')
    rescue IOError
      nil
    end

    expect(transcript(chat)).to be_empty
    expect(chat.queued_messages.pluck(:content)).to eq(['First'])
  end

  it 'keeps a queued message queued when its around_join rolls back as ask_later stages' do
    chat.queue('First')
    job = job_for(chat)
    job.around_join { |_queued, _join| raise ActiveRecord::Rollback }

    job.ask_later('Second')

    expect(chat.queued_messages.pluck(:content)).to eq(['First'])
    expect(transcript(chat)).to eq([[:user, 'Second']])
  end

  it 'takes the chat row before a queued row when joining, in the order staging takes them' do
    chat.queue('First')
    Chat.where(id: chat.id).update_all(cancelled: true)

    writes = QueryHelpers.matching(/\A\s*(UPDATE "chats"|DELETE FROM "ruby_llm_queued_messages")/) do
      elsewhere(chat).join_queued_messages
    end

    expect(writes.first).to start_with('UPDATE "chats"')
    expect(writes).to include(start_with('DELETE FROM "ruby_llm_queued_messages"'))
  end

  it 'refuses attachments with an MCP prompt before saving anything' do
    prompt = RubyLLM::MCP::Prompt.new(nil, { 'name' => 'review' },
                                      messages: [RubyLLM::Message.new(role: :user, content: 'Review')])

    expect { chat.ask_later(prompt, with: image_path) }.to raise_error(ArgumentError, /takes no attachments/)
    expect(transcript(chat)).to be_empty
  end

  %i[ask_later queue].each do |verb|
    it "stores no message from #{verb} when its attachment cannot be read" do
      url = 'https://files.example.com/report.txt'
      stub_request(:get, url).to_return(status: 503)

      expect { chat.public_send(verb, 'Summarize', with: url) }.to raise_error(/503/)
      expect(transcript(chat)).to be_empty
      expect(chat.to_llm.messages).to be_empty
      expect(chat.queued_messages).to be_empty
    end
  end

  it 'takes every queued message at the next complete, waiting ones included' do
    chat.queue('Wait', steer: false)
    chat.queue('Steer')

    job_for(chat).complete

    expect(transcript(chat)).to eq([[:user, 'Wait'], [:user, 'Steer'], [:assistant, 'Done']])
  end

  it 'persists queued messages before the question ask_later adds' do
    chat.queue('Queued first')

    job_for(chat).ask('Then this')

    expect(transcript(chat).first(2)).to eq([[:user, 'Queued first'], [:user, 'Then this']])
  end

  it 'runs after_message with the user message it becomes, leaving the records as they were saved' do
    chat.queue('Hello')
    job = job_for(chat)
    seen = []
    job.after_message { |message| seen << [message.role, message.content] }

    job.complete

    expect(seen).to eq([[:user, 'Hello'], [:assistant, 'Done']])
    expect(transcript(chat)).to eq([[:user, 'Hello'], [:assistant, 'Done']])
  end

  it 'leaves the last assistant record alone when a message joins after it' do
    job = job_for(chat)
    job.ask('Hello')
    chat.queue('Wait', steer: false)

    expect(job.join_queued_messages.map(&:content)).to eq(['Wait'])
    expect(transcript(chat)).to eq([[:user, 'Hello'], [:assistant, 'Done'], [:user, 'Wait']])
  end

  it 'runs after_message for a message that joined before a later one failed' do
    chat.queue('First')
    chat.queue('Second')
    job = job_for(chat)
    joined = []
    job.after_message { |message| joined << message.content }
    allow(job).to receive(:persist_message).and_wrap_original do |persist, attributes, *rest|
      raise IOError, 'storage is down' if attributes[:content] == 'Second'

      persist.call(attributes, *rest)
    end

    expect { job.complete }.to raise_error(IOError)
    expect(joined).to eq(['First'])
    expect(chat.queued_messages.map(&:content)).to eq(['Second'])
  end

  def with_sender_column
    ActiveRecord::Base.transaction do
      ActiveRecord::Base.connection.add_column(:messages, :sender_id, :integer)
      Message.reset_column_information
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    Message.reset_column_information
  end

  describe '#around_join' do
    it 'saves the message with the attributes join is given, merged across nested callbacks' do
      with_sender_column do
        sender = Chat.create!(model: model_for(:openai))
        chat.queue('Hello', sender:)
        job = job_for(chat)
        seen = []
        job.around_join do |queued, join|
          seen << RubyLLM::ActiveRecord::QueuedMessage.exists?(queued.id)
          seen << join.call(sender_id: queued.sender.id).sender_id
        end
        job.around_join { |_queued, join| join.call(cache_until_here: true) }

        job.complete

        message = chat.messages_association.reload.first
        expect(message).to have_attributes(role: 'user', content: 'Hello', sender_id: sender.id)
        expect(message[:cache_until_here]).to be(true)
        expect(seen).to eq([false, sender.id])
      end
    end

    it 'rolls the join back and keeps the message queued when the callback raises' do
      queued = chat.queue('Hello', with: image_path)
      job = job_for(chat)
      job.around_join do |_queued, join|
        join.call
        raise IOError, 'audit failed'
      end

      expect { job.complete }.to raise_error(IOError)
      expect(chat.messages_association.reload).to be_empty
      expect(job.messages_association).to be_empty
      expect(job.to_llm.messages).to be_empty
      expect(chat.queued_messages.to_a).to eq([queued])
      expect(queued.reload.attachments.blobs.size).to eq(1)
      expect(requests).to be_empty
    end

    it 'withdraws a message whose callback never joins it, and the turn goes on' do
      withdrawn = chat.queue('Never mind', with: image_path)
      chat.queue('Keep this')
      job = job_for(chat)
      job.around_join { |queued, join| join.call unless queued.content == 'Never mind' }

      expect(job.complete.content).to eq('Done')
      expect(transcript(chat)).to eq([[:user, 'Keep this'], [:assistant, 'Done']])
      expect(chat.queued_messages).to be_empty
      expect(ActiveStorage::Attachment.where(record_type: withdrawn.class.polymorphic_name, record_id: withdrawn.id))
        .to be_empty
    end
  end

  it 'joins every queued message with join_queued_messages, without calling the model' do
    chat.queue('Steer')
    chat.queue('Wait', steer: false)
    job = job_for(chat)

    joined = job.join_queued_messages

    expect(joined).to eq(chat.messages_association.reload.to_a)
    expect(joined.map(&:content)).to eq(%w[Steer Wait])
    expect(chat.queued_messages).to be_empty
    expect(requests).to be_empty
  end

  it 'takes only steering messages when a turn resumes after an approval' do
    approved_echo = Class.new(echo_tool) { requires_approval }
    responses.push(tool_call, answer('Echoed'))
    job_for(chat).with_tools(nil).with_tools(approved_echo).ask('Echo hello')
    chat.queue('Afterwards', steer: false)
    chat.queue('Steer')

    resumed = job_for(chat).with_tools(nil).with_tools(approved_echo)
    resumed.approve(resumed.pending_questions.first)
    resumed.complete

    expect(transcript(chat)).to eq([[:user, 'Echo hello'], [:assistant, ''], [:tool, 'hello'], [:user, 'Steer'],
                                    [:assistant, 'Echoed']])
    expect(chat.queued_messages.map(&:content)).to eq(['Afterwards'])
  end

  it 'reads queued messages outside the query cache' do
    chat.queue('First')
    cached = []
    record = ->(*, payload) { cached << payload[:cached] if payload[:sql].include?('ruby_llm_queued_messages') }

    ActiveSupport::Notifications.subscribed(record, 'sql.active_record') do
      Chat.cache { 2.times { chat.queued_messages.to_a } }
    end

    expect(cached.compact).to be_empty
  end

  it 'moves attachments to the message without uploading them again' do
    queued = chat.queue('What is this?', with: image_path)
    blob = queued.attachments.blobs.sole

    job_for(chat).complete

    message = chat.messages_association.reload.first
    expect(message.attachments.blobs.to_a).to eq([blob])
    expect(blob.reload).to be_persisted
    expect(ActiveStorage::Attachment.where(record_type: queued.class.polymorphic_name, record_id: queued.id))
      .to be_empty
    expect(requests.last.first).to eq([:user, 'What is this?'])
  end

  it 'withdraws a message before the loop takes it, and not after' do
    withdrawn = chat.queue('Never mind', with: image_path)
    kept = chat.queue('Keep this')

    expect(elsewhere(chat).withdraw(withdrawn.id)).to be(true)
    expect(chat.withdraw(withdrawn)).to be(false)
    expect(ActiveStorage::Attachment.where(record_type: withdrawn.class.polymorphic_name, record_id: withdrawn.id))
      .to be_empty

    job_for(chat).complete

    expect(chat.withdraw(kept)).to be(false)
    expect(transcript(chat)).to eq([[:user, 'Keep this'], [:assistant, 'Done']])
  end

  it 'withdraws a queued record found through queued_messages' do
    withdrawn = chat.queue('Never mind', with: image_path)
    kept = chat.queue('Keep this')

    expect(elsewhere(chat).queued_messages.find(withdrawn.id).withdraw).to be(true)
    expect(withdrawn.withdraw).to be(false)
    expect(chat.queued_messages.to_a).to eq([kept])
    expect(ActiveStorage::Attachment.where(record_type: withdrawn.class.polymorphic_name, record_id: withdrawn.id))
      .to be_empty
  end

  it 'leaves a message of another chat alone' do
    other = Chat.create!(model: model_for(:openai))
    queued = other.queue('Not yours')

    expect(chat.withdraw(queued.id)).to be(false)
    expect(other.queued_messages.to_a).to eq([queued])
  end

  it 'goes on with what waits in the queue after a stop ends the run, as the next complete would' do
    job = job_for(chat)
    job.ask_later('Hello')
    during_request << lambda {
      elsewhere(chat).queue('Steer')
      job.cancel
    }

    job.complete

    expect(requests).to eq([[[:user, 'Hello']], [[:user, 'Hello'], [:user, 'Steer']]])
    expect(transcript(chat)).to eq([[:user, 'Hello'], [:user, 'Steer'], [:assistant, 'Done']])
    expect(chat.queued_messages).to be_empty
  end

  it 'answers a message sent right after a stop, while the stopped run still held the chat' do
    stub_const("#{described_class}::CANCELLATION_POLL_INTERVAL", 0.0)
    job = job_for(chat)
    job.ask_later('Hello')
    during_request << lambda {
      elsewhere(chat).cancel
      elsewhere(chat).ask_later('One more thing')
    }

    job.complete

    expect(requests.last.last).to eq([:user, 'One more thing'])
    expect(chat.queued_messages).to be_empty
  end

  it 'raises on a stop with nothing waiting' do
    job = job_for(chat)
    job.ask_later('Hello')
    during_request << -> { job.cancel }

    expect { job.complete }.to raise_error(RubyLLM::CancelledError)
    expect(requests.size).to eq(1)
  end

  it 'stops a chat a tool runs, with messages waiting, when the chat around it is cancelled' do
    child = Chat.create!(model: model_for(:openai))
    child_job = job_for(child)
    child_job.ask_later('Look it up')
    runs = 0
    allow(child_job.to_llm).to receive(:complete).and_wrap_original do |original, *args, &block|
      raise 'retried the cancelled child' if (runs += 1) > 2

      original.call(*args, &block)
    end
    job = job_for(chat, tool: Class.new(RubyLLM::Tool) do
      define_method(:name) { 'echo' }
      define_method(:execute) { |**| child_job.complete.content }
    end)
    job.ask_later('Hello')
    responses.push(tool_call, answer('Found it'))
    during_request.push(nil, lambda {
      elsewhere(child).queue('Steer')
      job.cancel
    })

    expect { job.complete }.to raise_error(RubyLLM::CancelledError)
    expect(requests.size).to eq(2)
    expect(child.queued_messages.map(&:content)).to eq(['Steer'])
  end

  it 'destroys queued messages with their chat' do
    queued = chat.queue('Hello', with: image_path)

    chat.destroy!

    expect(RubyLLM::ActiveRecord::QueuedMessage.where(id: queued.id)).to be_empty
    expect(ActiveStorage::Attachment.where(record_type: queued.class.polymorphic_name, record_id: queued.id))
      .to be_empty
  end

  it 'runs chats on a schema without the queued messages table' do
    connection = ActiveRecord::Base.connection
    ActiveRecord::Base.transaction do
      connection.drop_table(:ruby_llm_queued_messages)
      RubyLLM::ActiveRecord::QueuedMessage.reset_column_information
      chat.add_message(role: :user, content: 'Hello')

      expect(job_for(chat).complete.content).to eq('Done')
      raise ActiveRecord::Rollback
    end
  ensure
    RubyLLM::ActiveRecord::QueuedMessage.reset_column_information
  end
end
