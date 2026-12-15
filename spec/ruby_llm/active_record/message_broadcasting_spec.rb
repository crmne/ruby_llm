# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RubyLLM::ActiveRecord::MessageBroadcasting do
  include_context 'with configured RubyLLM'

  let(:broadcasts) { [] }
  let(:refresh) { '<turbo-stream action="refresh"></turbo-stream>' }

  def define_models(broadcasts:)
    stub_const('BroadcastChat', Class.new(ApplicationRecord) do
      self.table_name = 'chats'
      acts_as_chat message_class: 'BroadcastMessage', messages_foreign_key: :chat_id
    end)
    stub_const('BroadcastMessage', Class.new(ApplicationRecord) do
      self.table_name = 'messages'
      acts_as_message chat_class: 'BroadcastChat', chat_foreign_key: :chat_id, broadcasts:
    end)
  end

  # The dummy app loads turbo-rails without Action Cable, so the models
  # record the Turbo broadcasts they would send. A refresh records the tag
  # turbo-rails would render: 2.0.21 and later pass broadcast_refresh_to's
  # keywords to the tag, 2.0.20 and earlier take no keywords.
  def record_broadcasts(refresh_keywords: true)
    sent = broadcasts
    view = ActionView::Base.empty.extend(Turbo::Streams::ActionHelper)
    recorder = Module.new do
      %i[broadcast_append_to broadcast_replace_to broadcast_remove_to].each do |action|
        define_method(action) { |*streamables, **options| sent << [action, streamables, options] }
      end
      if refresh_keywords
        define_method(:broadcast_refresh_to) do |*streamables, **attributes|
          sent << [:broadcast_refresh_to, streamables, view.turbo_stream_refresh_tag(**attributes)]
        end
      else
        define_method(:broadcast_refresh_to) do |*streamables|
          sent << [:broadcast_refresh_to, streamables, view.turbo_stream_refresh_tag]
        end
      end
    end
    BroadcastChat.prepend(recorder)
    BroadcastMessage.prepend(recorder)
  end

  def stream_reply(chat, *texts)
    allow(chat.to_llm.provider).to receive(:complete) do |*, **, &block|
      texts.each { |text| block.call(RubyLLM::Chunk.new(role: :assistant, content: text)) }
      RubyLLM::Message.new(role: :assistant, content: texts.join)
    end
  end

  context 'when broadcasting' do
    before do
      define_models(broadcasts: true)
      record_broadcasts
    end

    it 'only refreshes the page for a compaction message, which people do not see' do
      chat = BroadcastChat.create!(model: model_for(:openai))

      message = chat.messages.create!(role: 'assistant', content: '',
                                      raw_content: { RubyLLM::Message::COMPACTION => {} })
      message.update!(content: 'Summary')
      message.destroy!

      expect(broadcasts.map(&:first).uniq).to eq([:broadcast_refresh_to])
    end

    it 'never appends a blank row for a summary RubyLLM writes' do
      chat = BroadcastChat.create!(model: model_for(:openai))
      6.times do |turn|
        chat.add_message(role: :user, content: "Question #{turn}")
        chat.add_message(role: :assistant, content: "Answer #{turn}")
      end
      stream_reply(chat, 'The summary.')
      broadcasts.clear

      summary = chat.compact(instructions: 'Keep names.')

      expect(summary.compaction?).to be(true)
      expect(chat.messages.last.compaction?).to be(true)
      expect(broadcasts.map(&:first).uniq).to eq([:broadcast_refresh_to])
    end

    it 'appends the empty reply, then numbered chunks, then replaces the finished message' do
      chat = BroadcastChat.create!(model: model_for(:openai))
      stream_reply(chat, 'Hel', '', 'lo <b>')
      streamed = []

      chat.ask('Say hello') do |chunk|
        streamed << chunk.message
        chunk.broadcast
      end

      reply = chat.messages.last
      chunks = broadcasts.select { |action, _, options| action == :broadcast_append_to && options[:content] }
      expect(streamed.uniq).to eq([reply])
      expect(broadcasts).to include([:broadcast_append_to, [chat], {}])
      expect(chunks.map { |_, streamables, options| [streamables, options[:target], options[:content]] }).to eq(
        [[[chat], "broadcast_message_#{reply.id}_stream", '<span data-seq="0">Hel</span>'],
         [[chat], "broadcast_message_#{reply.id}_stream", '<span data-seq="2" data-after="0">lo &lt;b&gt;</span>']]
      )
      expect(broadcasts.map(&:first)).to include(:broadcast_replace_to)
      expect(broadcasts.last).to eq([:broadcast_refresh_to, [chat], refresh])
    end

    it 'broadcasts, streams, and persists split think tags the same way' do
      allow(RubyLLM.config).to receive(:split_think_tags).and_return(true)
      events = ['<thi', 'nk>reas', 'oning</th', "ink>\nAns", 'wer <think>'].map do |piece|
        "data: #{JSON.generate(model: model_for(:deepseek), choices: [{ delta: { content: piece } }])}\n\n"
      end
      stub_request(:post, 'https://api.deepseek.com/chat/completions')
        .to_return(body: "#{events.join}data: [DONE]\n\n", headers: { 'Content-Type' => 'text/event-stream' })
      chat = BroadcastChat.create!(model: model_for(:deepseek), provider: :deepseek)
      streamed = []

      reply = chat.ask('Think first') do |chunk|
        streamed << chunk
        chunk.broadcast
      end

      record = chat.messages.last.reload
      sent = broadcasts.filter_map { |action, _, options| options[:content] if action == :broadcast_append_to }
      expect([reply.content, reply.thinking.text]).to eq(['Answer <think>', 'reasoning'])
      expect([record.content, record.thinking_text]).to eq(['Answer <think>', 'reasoning'])
      expect(streamed.filter_map(&:content).join).to eq('Answer <think>')
      expect(streamed.filter_map { |chunk| chunk.thinking&.text }.join).to eq('reasoning')
      expect(sent.join).to include('Ans').and include('wer &lt;think&gt;')
      expect(sent.join).not_to include('reas')
    end

    it 'broadcasts a chunk a record builds for a test' do
      chat = BroadcastChat.create!(model: model_for(:openai))
      message = chat.messages.create!(role: :assistant, content: '')
      broadcasts.clear

      chunk = message.chunk('Hel', index: 0)
      chunk.broadcast

      expect([chunk.role, chunk.content, chunk.index, chunk.message]).to eq([:assistant, 'Hel', 0, message])
      expect(broadcasts).to eq([[:broadcast_append_to, [chat],
                                 { target: "broadcast_message_#{message.id}_stream",
                                   content: '<span data-seq="0">Hel</span>' }]])
    end

    it 'removes a destroyed message' do
      chat = BroadcastChat.create!(model: model_for(:openai))
      message = chat.messages.create!(role: :user, content: 'Hi')
      broadcasts.clear

      message.destroy!

      expect(broadcasts.map(&:first)).to include(:broadcast_remove_to)
    end
  end

  { 'turbo-rails 2.0.21 and later' => true, 'turbo-rails 2.0.20 and earlier' => false }.each do |turbo, keywords|
    context "with the broadcast_refresh_to of #{turbo}" do
      before do
        define_models(broadcasts: true)
        record_broadcasts(refresh_keywords: keywords)
      end

      it 'refreshes the chat stream for the page whose request saved the message too' do
        chat = BroadcastChat.create!(model: model_for(:openai))
        broadcasts.clear

        Turbo.with_request_id('the-page-that-sent-it') { chat.add_message(role: :user, content: 'Hi') }

        expect(broadcasts).to eq([[:broadcast_refresh_to, [chat], refresh]])
      end

      it 'refreshes the chat stream without a request id after a run' do
        chat = BroadcastChat.create!(model: model_for(:openai))
        stream_reply(chat, 'Hello')

        Turbo.with_request_id('the-page-that-sent-it') { chat.ask('Say hello', &:broadcast) }

        refreshes = broadcasts.select { |action, *| action == :broadcast_refresh_to }
        expect(refreshes.size).to be > 1
        expect(refreshes).to all(eq([:broadcast_refresh_to, [chat], refresh]))
        expect(broadcasts.last).to eq([:broadcast_refresh_to, [chat], refresh])
      end
    end
  end

  context 'with turbo-rails and Action Cable loaded' do
    before { allow(described_class).to receive(:available?).and_return(true) }

    it 'broadcasts nothing by default, and chunk.broadcast says how to turn it on' do
      define_models(broadcasts: nil)
      record_broadcasts
      chat = BroadcastChat.create!(model: model_for(:openai))
      stream_reply(chat, 'Hello')

      expect { chat.ask('Say hello', &:broadcast) }
        .to raise_error(RubyLLM::ConfigurationError, /config.broadcast_messages = true/)
      expect(broadcasts).to be_empty
    end

    it 'broadcasts when the configuration turns it on' do
      allow(RubyLLM.config).to receive(:broadcast_messages).and_return(true)
      define_models(broadcasts: nil)
      record_broadcasts
      chat = BroadcastChat.create!(model: model_for(:openai))
      stream_reply(chat, 'Hello')

      chat.ask('Say hello', &:broadcast)

      expect(broadcasts.map(&:first)).to include(:broadcast_append_to, :broadcast_replace_to, :broadcast_refresh_to)
    end

    it 'lets the model turn it off over the configuration' do
      allow(RubyLLM.config).to receive(:broadcast_messages).and_return(true)
      define_models(broadcasts: false)
      record_broadcasts
      chat = BroadcastChat.create!(model: model_for(:openai))
      stream_reply(chat, 'Hello')

      chat.ask('Say hello') { |chunk| expect(chunk.message).to eq(chat.messages.last) }

      expect(broadcasts).to be_empty
    end
  end

  it 'raises the same clear error for a chunk a record builds when broadcasting is off' do
    define_models(broadcasts: false)
    message = BroadcastChat.create!(model: model_for(:openai)).messages.create!(role: :assistant, content: '')

    expect { message.chunk('Hel', index: 0).broadcast }
      .to raise_error(RubyLLM::ConfigurationError, /config.broadcast_messages = true/)
  end

  it 'raises the same clear error when turbo-rails or Action Cable is missing' do
    define_models(broadcasts: nil)
    chat = BroadcastChat.create!(model: model_for(:openai))
    stream_reply(chat, 'Hello')

    expect { chat.ask('Say hello', &:broadcast) }
      .to raise_error(RubyLLM::ConfigurationError, /config.broadcast_messages = true/)
  end

  it 'logs a warning instead of declaring attachments when Active Storage is not loaded' do
    model = Class.new(ApplicationRecord) do
      self.table_name = 'messages'

      def self.name = 'PlainMessage'
    end
    allow(model).to receive(:respond_to?).and_call_original
    allow(model).to receive(:respond_to?).with(:has_many_attached).and_return(false)
    allow(RubyLLM.logger).to receive(:warn)

    model.acts_as_message chat_class: 'Chat', chat_foreign_key: :chat_id

    expect(RubyLLM.logger).to have_received(:warn).with(/PlainMessage has no attachments.*active_storage:install/)
    expect(model.reflect_on_attachment(:attachments)).to be_nil
  end

  it 'declares the attachments itself' do
    expect(Message.reflect_on_attachment(:attachments)).to be_present
  end
end
