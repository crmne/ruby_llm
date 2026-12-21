# frozen_string_literal: true

module RubyLLM
  module ActiveRecord
    # Streams a chat's reply from a controller action to a JavaScript front
    # end, such as one built with the Vercel AI SDK's +useChat+. Available
    # in every controller of a Rails app.
    #
    #   class MessagesController < ApplicationController
    #     def create
    #       stream_chat ChatAgent.find(params[:chat_id]), format: :ai_sdk
    #     end
    #   end
    #
    # See RubyLLM::UIStream for what the stream carries.
    module ChatStreaming
      # Answers the request's front end with the reply of +chat+, streamed
      # in the protocol +format:+ names. Without a block, it reads what the
      # front end sent from the request body, records the person's answers
      # on the chat, and sends their message, as RubyLLM::UIStream does
      # with its +input:+. A block runs the chat itself, streaming through
      # the block it receives:
      #
      #   stream_chat @chat, format: :ai_sdk do |stream|
      #     @chat.complete(&stream)
      #   end
      #
      # The chat runs as the response streams, after the action returns.
      # Raises ActionController::BadRequest for a request body the
      # protocol does not describe, which Rails answers with a 400.
      def stream_chat(chat, format:, &)
        input = ui_stream_input(format) unless block_given?
        stream = RubyLLM::UIStream.new(chat, format:, input:, &)
        response.headers.merge!(stream.headers)
        self.response_body = stream
      end

      private

      def ui_stream_input(format)
        RubyLLM::UIStream.parse(request.body, format:)
      rescue ArgumentError => e
        raise ActionController::BadRequest, e.message
      end
    end
  end
end
