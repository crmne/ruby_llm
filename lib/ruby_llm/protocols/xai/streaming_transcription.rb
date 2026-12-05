# frozen_string_literal: true

module RubyLLM
  module Protocols
    module XAI
      module StreamingTranscription # :nodoc: all
        ENCODINGS = { [1, 16] => 'pcm', [6, 8] => 'alaw', [7, 8] => 'mulaw' }.freeze

        def stream_transcription(payload, model:, &block)
          audio = RubyLLM::Transcription::WavAudio.new(payload.fetch(:file).io.read)
          url = streaming_transcription_url(payload, audio:)
          segments = []
          completed = []
          @usage_tracker.start
          Transport::WebsocketConnection.open(url, headers: @provider.request_headers, config: @config) do |socket|
            receive_streamed_transcription(socket, audio, segments, completed, &block)
          end
          unless completed.size == audio.channels
            raise ConnectionError, 'xAI transcription ended before its final transcript'
          end

          result = build_streamed_transcription(segments, completed, model:, language: payload[:language])
          block.call(TranscriptionChunk.new(type: TranscriptionChunk::DONE, text: result.text, raw: completed.last))
          result
        ensure
          payload[:file]&.io&.close
        end

        def receive_streamed_transcription(socket, audio, segments, completed, &block)
          ready = Queue.new
          write = lambda do |connection|
            ready.pop
            send_transcription_audio(connection, audio)
          end
          socket.each_message(write:) do |message|
            process_transcription_event(JSON.parse(message), segments, completed, ready, &block)
            socket.close if completed.size == audio.channels
          end
        end

        def process_transcription_event(event, segments, completed, ready, &)
          case event['type']
          when 'transcript.created'
            ready << true
          when 'transcript.partial'
            process_transcription_segment(event, segments, &)
          when 'transcript.done'
            process_transcription_segment(event, segments, &)
            completed << event unless completed.any? { |item| item['channel_index'] == event['channel_index'] }
          when 'error'
            raise_transcription_error(event['message'])
          end
        end

        def raise_transcription_error(message)
          raise Error.new('xAI transcription failed', provider: @provider.slug) unless message

          raise Error.new(provider_message: message, provider: @provider.slug, redact: @config.redact_error_messages)
        end

        def streaming_transcription_url(payload, audio:)
          encoding = ENCODINGS[[audio.encoding, audio.bits_per_sample]]
          raise ArgumentError, 'xAI streaming requires 16-bit PCM or 8-bit G.711 WAV audio' unless encoding

          params = payload.except(:file).merge(encoding:, sample_rate: audio.sample_rate, interim_results: true)
          params[:channels] = audio.channels
          params[:multichannel] = audio.channels > 1
          pairs = params.flat_map { |key, value| Array(value).map { |item| [key, item] } }
          uri = URI.join("#{@provider.api_base.sub(%r{/+\z}, '')}/", "stt?#{URI.encode_www_form(pairs)}")
          uri.scheme = uri.scheme == 'https' ? 'wss' : 'ws'
          uri.to_s
        end

        def send_transcription_audio(socket, audio)
          offset = 0
          bytes = [audio.sample_rate * audio.channels * audio.bits_per_sample / 8 / 10, 1].max
          while offset < audio.data.bytesize
            socket.send_binary(audio.data.byteslice(offset, bytes))
            offset += bytes
            sleep 0.1
          end
          socket.send_text(JSON.generate(type: 'audio.done'))
        end

        def process_transcription_segment(event, segments)
          text = event['text'].to_s
          return if text.empty?

          unless event['is_final'] || event['type'] == 'transcript.done'
            yield TranscriptionChunk.new(type: TranscriptionChunk::PARTIAL, text:, raw: event)
            return
          end

          segment = new_transcription_segment(event, segments)
          return unless segment

          delta = segments.empty? ? segment['text'] : " #{segment['text']}"
          segments << segment
          yield TranscriptionChunk.new(type: TranscriptionChunk::SEGMENT, delta:, segment:, raw: event)
        end

        def new_transcription_segment(event, segments)
          segment = parse_transcription_segment(event)
          return if segments.any? { |previous| duplicate_transcription_segment?(previous, segment) }

          event['speech_final'] ? unlocked_transcription_segment(segment, segments) : segment
        end

        def parse_transcription_segment(event)
          { 'text' => event['text'], 'start' => event['start'],
            'end' => event['start'] && (event['start'] + event['duration'].to_f),
            'channel' => event['channel_index'], 'words' => event['words'], 'language' => event['language'] }.compact
        end

        def duplicate_transcription_segment?(previous, segment)
          same_text = previous.values_at('text', 'channel', 'words') == segment.values_at('text', 'channel', 'words')
          same_time = previous.values_at('start', 'end') == segment.values_at('start', 'end')
          same_text && (segment['start'].nil? || same_time)
        end

        # The final of an utterance restates the chunks of it locked before.
        def unlocked_transcription_segment(segment, segments)
          words = Array(segment['words'])
          return segment if words.empty?

          restated = segments.select { |previous| within_utterance?(previous, segment) }
          locked = restated.flat_map { |previous| Array(previous['words']) }
          return segment if locked.empty?

          unlocked = words.select { |word| word['start'] >= locked.last['end'] }
          return if unlocked.empty?

          segment.merge('text' => unlocked.map { |word| word['text'] }.join(' '),
                        'start' => unlocked.first['start'], 'words' => unlocked)
        end

        def within_utterance?(previous, utterance)
          previous['channel'] == utterance['channel'] && previous['start'].to_f >= utterance['start'].to_f
        end

        def build_streamed_transcription(segments, completed, model:, language:)
          duration = completed.filter_map { |event| event['duration'] }.max

          RubyLLM::Transcription.new(
            text: segments.map { |segment| segment.fetch('text') }.join(' '), model:,
            language: language || segments.filter_map { |segment| segment['language'] }.last,
            duration:, audio_seconds: duration,
            segments:, words: segments.flat_map { |segment| segment['words'] || [] }
          )
        end
      end
    end
  end
end
