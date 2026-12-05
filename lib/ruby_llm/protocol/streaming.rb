# frozen_string_literal: true

require 'faraday'
require 'json'

module RubyLLM
  class Protocol
    module Streaming # :nodoc: all
      MAX_JSON_BODY_BYTES = 1024 * 1024

      StreamState = Struct.new(:parser, :buffer, :json_body, :stray_json, :stray_error) do
        def initialize
          super
          reset
        end

        def reset
          self.parser = Transport::EventStreamParser.new(on_unknown_line: method(:keep_stray_line))
          self.buffer = +''
          self.json_body = nil
          self.stray_json = +''
          self.stray_error = nil
        end

        # A provider can answer in the middle of a stream with a bare JSON
        # error, which is not an event. Only a line that starts with "{" can
        # open one, so other lines the stream doesn't understand can't hide it.
        # Each object is read as its last line arrives, because more lines can
        # follow it in the same read.
        def keep_stray_line(line)
          return if stray_error

          self.stray_json = +'' if line.start_with?('{')
          return if stray_json.empty? && !line.start_with?('{')
          if stray_json.bytesize + line.bytesize > MAX_JSON_BODY_BYTES
            raise Error, "Streaming JSON response exceeds #{MAX_JSON_BODY_BYTES} bytes"
          end

          text = line.force_encoding(Encoding::UTF_8).scrub
          stray_json << text << "\n"
          read_stray_json if text.rstrip.end_with?('}')
        end

        private

        # A complete object without an error is a line to ignore, and an
        # incomplete one may finish on a later line.
        def read_stray_json
          self.stray_error = stray_json if JSON.parse(stray_json)['error']
          self.stray_json = +''
        rescue JSON::ParserError
          nil
        end
      end

      module_function

      def stream_response(payload, additional_headers = {}, &block)
        accumulator = StreamAccumulator.new(log: method(:log_stream_debug))
        received = false
        @stream_finished = false

        response = stream_events(stream_url, payload, additional_headers) do |data|
          received = true
          chunk = build_chunk(data)
          @stream_finished ||= stream_finished?(data, chunk)
          accumulator.add chunk
          block.call chunk
        end
        require_finished_stream(response, received)

        if (remainder = stream_remainder)
          accumulator.add remainder
          block.call remainder
        end

        message = accumulator.to_message(response)
        log_body_debug { "Stream completed: #{message.content}" }
        message
      end

      # Returns whether an event ends the answer. A connection can close
      # cleanly before one arrives.
      def stream_finished?(_data, chunk)
        chunk.finish_reason || chunk.continuation
      end

      def require_finished_stream(response, received)
        raise Error.new('Provider returned no stream events', response:) unless received
        raise ConnectionError.new('Provider stream ended before completion', response:) unless @stream_finished
      end

      # Returns a last Chunk for text a protocol held back while streaming,
      # or +nil+.
      def stream_remainder
        nil
      end

      # Posts +payload+ to +url+ as a server-sent event stream, yielding each
      # parsed event Hash. Returns the Faraday response.
      def stream_events(url, payload, additional_headers = {}, &)
        progress = {}
        fallback_state = StreamState.new
        on_data = build_on_data_handler(progress, fallback_state: fallback_state, &)
        on_reset = lambda do
          fallback_state.reset
          @stream_finished = false
        end

        post_stream(url, payload, on_data:, progress:, on_reset:, on_failure: stream_failure(fallback_state)) do |req|
          req.headers = additional_headers.merge(req.headers) unless additional_headers.empty?
        end
      end

      private

      def faraday_1?
        Faraday::VERSION.start_with?('1')
      end

      def log_debug(&)
        Transport::LogFormatter.log_debug(config, &)
      end

      # For lines that quote what the provider sent, such as the answer or a
      # JSON parse error, which includes the text it could not parse.
      def log_body_debug(&)
        log_debug(&) unless config.log_bodies == false
      end

      def log_stream_debug(&)
        log_debug(&) if config.log_stream_debug
      end

      def post_stream(url, payload, on_data:, progress:, on_reset:, on_failure: nil)
        @connection.post url, payload, usage: @usage_tracker, stream: true do |request|
          yield request if block_given?
          context = (request.options.context ||= {})
          context[Transport::Connection::STREAM_PROGRESS_KEY] = progress
          context[Transport::ErrorMiddleware::STREAM_RESET_KEY] = on_reset
          context[Transport::ErrorMiddleware::STREAM_FAILURE_KEY] = on_failure if on_failure
          request.options.on_data = on_data
        end
      end

      def stream_failure(fallback_state)
        ->(env) { raise_stream_failure(env[:streaming_state] || fallback_state, env) }
      end

      # Some adapters omit the env, so ErrorMiddleware also resets the
      # request's fallback state before each attempt.
      def build_on_data_handler(progress = {}, fallback_state: StreamState.new, &handler)
        FaradayHandlers.build(
          faraday_v1: faraday_1?,
          on_chunk: lambda { |chunk, env|
            process_stream_chunk(chunk, stream_state(env, fallback_state), env, progress, &handler)
          },
          on_failed_response: lambda { |chunk, env|
            handle_failed_response(chunk, stream_state(env, fallback_state).buffer, env)
          }
        )
      end

      def stream_state(env, fallback_state)
        return fallback_state unless env.respond_to?(:[]=)

        env[:streaming_state] ||= StreamState.new
      end

      def process_stream_chunk(chunk, state, env, progress, &)
        log_stream_debug { "Received chunk: #{chunk}" }

        if json_body?(chunk, state)
          handle_json_body(chunk, state, env)
        else
          keep_for_failure(chunk, state)
          handle_sse(chunk, state.parser, env, progress, &)
          raise_stray_error(state, env)
        end
      end

      def raise_stray_error(state, env)
        raise_stream_error(state.stray_error, JSON.parse(state.stray_error), env) if state.stray_error
      end

      # Faraday 1 knows the status only once the response ends, so a failure
      # body that is not JSON has to be kept until then.
      def keep_for_failure(chunk, state)
        state.buffer << chunk if faraday_1? && state.buffer.bytesize + chunk.bytesize <= MAX_JSON_BODY_BYTES
      end

      # Adapters cut reads anywhere, so a read inside an event can start with
      # "{". Only the first bytes of a body can open a bare JSON error.
      def json_body?(chunk, state)
        state.json_body = chunk.lstrip.start_with?('{') if state.json_body.nil? && !chunk.strip.empty?
        state.json_body
      end

      # Faraday 1 knows the status only once the response ends, so the error
      # waits in the buffer until the error middleware reports it.
      def handle_json_body(chunk, state, env)
        if state.buffer.bytesize + chunk.bytesize > MAX_JSON_BODY_BYTES
          raise Error, "Streaming JSON response exceeds #{MAX_JSON_BODY_BYTES} bytes"
        end

        state.buffer << chunk
        raise_buffered_error(state, env) unless faraday_1?
      end

      def raise_buffered_error(state, env)
        parsed = JSON.parse(state.buffer)
        raise_stream_error(state.buffer, parsed, env) if stream_error?(parsed)
      rescue JSON::ParserError
        log_debug { 'Waiting for the remaining JSON response bytes' }
      end

      # Runs once the response has ended, when a body that never parsed as
      # JSON is the only account of the failure.
      def raise_stream_failure(state, env)
        state.parser.finish
        raise_stray_error(state, env)
        raise_buffered_error(state, env)
        return unless failed_http_status(env) && !state.buffer.empty?

        env[:streaming_error_response] = build_stream_error_response(state.buffer.dup, env, nil)
      end

      def handle_failed_response(chunk, buffer, env)
        return if buffer.bytesize + chunk.bytesize > MAX_JSON_BODY_BYTES

        buffer << chunk
        error_data = JSON.parse(buffer)
        raise_stream_error(buffer, error_data, env)
      rescue JSON::ParserError
        log_stream_debug { "Accumulating error chunk: #{chunk}" }
      end

      # Marking progress just before a chunk reaches the user lets the retry
      # middleware know this stream already delivered, so a mid-stream failure
      # must not be retried into the same accumulator and user block. An error
      # event raises out of handle_data first, leaving the stream retriable.
      def handle_sse(chunk, parser, env, progress, &)
        parser.feed(chunk) do |type, data|
          case type.to_sym
          when :error
            handle_error_event(data, env)
          else
            if data == '[DONE]'
              @stream_finished = true
              next
            end

            parsed = handle_data(data, env)
            next unless parsed.is_a?(Hash)

            deliver_stream_data(parsed, progress, &)
          end
        end
      end

      # Marks the stream started and hands +data+ to the caller's block. An
      # error the block raises is recorded so ErrorMiddleware reraises it as
      # it is, instead of reporting a connection failure and retrying.
      def deliver_stream_data(data, progress)
        progress[:started] = true
        yield data
      rescue StandardError => e
        progress[:callback_error] = e
        raise
      end

      def handle_data(data, env)
        parsed = JSON.parse(data)
        return parsed unless stream_error?(parsed)

        raise_stream_error(data, parsed, env)
      rescue JSON::ParserError => e
        log_body_debug { "Failed to parse data chunk: #{e.message}" }
      end

      def stream_error?(data)
        data.is_a?(Hash) && data['error']
      end

      def handle_error_event(data, env)
        parse_error_from_json(data, env, 'Failed to parse error event')
      end

      def parse_streaming_error(data)
        error_data = JSON.parse(data)
        message = error_data.is_a?(Hash) ? error_data['message'] : error_data.to_s
        [500, message || 'Unknown streaming error']
      rescue JSON::ParserError => e
        log_body_debug { "Failed to parse streaming error: #{e.message}" }
        [500, "Failed to parse error: #{data}"]
      end

      def raise_stream_error(raw_data, parsed_data, env)
        status, _message = parse_streaming_error(raw_data)
        error_response = build_stream_error_response(parsed_data, env, status)
        env[:streaming_error_response] = error_response if env.respond_to?(:[]=)
        Transport::ErrorMiddleware.parse_error(provider: self, response: error_response)
      end

      def parse_error_from_json(data, env, error_message)
        parsed_data = JSON.parse(data)
        raise_stream_error(data, parsed_data, env)
      rescue JSON::ParserError => e
        log_body_debug { "#{error_message}: #{e.message}" }
      end

      def build_stream_error_response(parsed_data, env, status)
        error_status = failed_http_status(env) || status || 500

        if faraday_1? || env.nil?
          Struct.new(:body, :status, :response_headers).new(parsed_data, error_status, env&.response_headers)
        else
          # Faraday writes body into the request until a status is set.
          env.merge(status: error_status, body: parsed_data)
        end
      end

      def failed_http_status(env)
        status = env&.status
        return status if status&.>= 400

        nil
      end

      module FaradayHandlers # :nodoc:
        module_function

        def build(faraday_v1:, on_chunk:, on_failed_response:)
          if faraday_v1
            v1_on_data(on_chunk)
          else
            v2_on_data(on_chunk, on_failed_response)
          end
        end

        def v1_on_data(on_chunk)
          proc do |chunk, _size|
            on_chunk.call(chunk, nil)
          end
        end

        def v2_on_data(on_chunk, on_failed_response)
          proc do |chunk, _bytes, env|
            # Some adapters do not expose response status during on_data.
            status = env&.status

            if status && !status.between?(200, 299)
              on_failed_response.call(chunk, env)
            else
              on_chunk.call(chunk, env)
            end
          end
        end
      end
    end
  end
end
