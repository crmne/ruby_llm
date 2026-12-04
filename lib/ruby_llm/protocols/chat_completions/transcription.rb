# frozen_string_literal: true

module RubyLLM
  module Protocols
    class ChatCompletions
      # Audio transcription methods for the OpenAI API integration
      module Transcription
        STREAM_TYPES = {
          'transcript.text.delta' => RubyLLM::TranscriptionChunk::DELTA,
          'transcript.text.partial' => RubyLLM::TranscriptionChunk::PARTIAL,
          'transcript.text.segment' => RubyLLM::TranscriptionChunk::SEGMENT,
          'transcript.text.done' => RubyLLM::TranscriptionChunk::DONE
        }.freeze
        LANGUAGE_LIST_MODEL = /\Agpt-transcribe(-\d{4}-\d{2}-\d{2})?\z/

        module_function

        def transcription_url
          'audio/transcriptions'
        end

        def render_transcription_options(timestamps:, format:, streaming:)
          return {} if timestamps.nil?

          values = Array(timestamps).map(&:to_s)
          unless values.any? && (values - %w[word segment]).empty?
            raise ArgumentError, 'Transcription timestamps must be word or segment'
          end
          if streaming || (format && format != 'verbose_json')
            raise ArgumentError, 'Transcription timestamps require a non-streaming verbose_json response'
          end

          { response_format: 'verbose_json', timestamp_granularities: values }
        end

        def render_transcription_payload(file_part, model:, language:, format: nil, speaker_names: nil,
                                         speaker_references: nil, provider_options: {}, prompt: nil,
                                         temperature: nil)
          {
            model: model,
            file: file_part,
            **render_transcription_language(language, model:),
            response_format: format || default_response_format(model),
            prompt: prompt,
            temperature: temperature,
            known_speaker_names: speaker_names,
            known_speaker_references: encode_speaker_references(speaker_references)
          }.compact.merge(provider_options)
        end

        def render_transcription_language(language, model:)
          return { language: language } unless model.match?(LANGUAGE_LIST_MODEL)

          { languages: language && Array(language) }
        end

        def encode_speaker_references(references)
          return nil unless references

          references.map do |ref|
            (ref.is_a?(Attachment) ? ref : Attachment.new(ref, config: @config)).for_llm
          end
        end

        def reported_cost(_usage)
          nil
        end

        # Diarization models return plain text with no segments unless the
        # response format asks for them.
        def default_response_format(model)
          'diarized_json' if model.include?('diarize')
        end

        # OpenAI streams transcriptions as server-sent events carrying text
        # deltas, completed segments on diarization models, and a final
        # event with the whole transcript and its usage.
        def stream_transcription(payload, model:, &block)
          chunks = []

          response = stream_events(transcription_url, payload.merge(stream: 'true')) do |data|
            chunk = build_transcription_chunk(data)
            chunks << chunk
            block.call chunk
          end

          final = chunks.reverse.find(&:done?)
          if @provider&.transcription_done_event_required? && !final
            raise Error.new('OpenAI transcription ended before its final event', response:)
          end

          build_streamed_transcription(chunks, model:, final:)
        end

        def build_transcription_chunk(data)
          type = STREAM_TYPES[data['type']]

          RubyLLM::TranscriptionChunk.new(
            type: type,
            delta: data['delta'],
            text: (data['text'] if type == RubyLLM::TranscriptionChunk::DONE),
            segment: (data.except('type') if type == RubyLLM::TranscriptionChunk::SEGMENT),
            raw: data
          )
        end

        def build_streamed_transcription(chunks, model:, final:)
          data = final&.raw || {}
          usage = data['usage'] || {}

          RubyLLM::Transcription.new(
            text: final&.text || streamed_transcript_text(chunks),
            model: model,
            language: data['language'],
            duration: transcription_duration(usage),
            segments: streamed_transcription_segments(chunks, data),
            audio_seconds: billed_audio_seconds(usage),
            reported_cost: reported_cost(usage),
            **transcription_tokens(usage)
          )
        end

        # Diarization models stream segments instead of deltas, so the
        # transcript is rebuilt from whichever the provider sent.
        def streamed_transcript_text(chunks)
          deltas = chunks.filter_map(&:delta)
          return deltas.join if deltas.any?

          chunks.filter_map { |chunk| chunk.segment&.fetch('text', nil) }.join(' ')
        end

        def streamed_transcription_segments(chunks, data)
          segments = data['segments'] || chunks.filter_map(&:segment)
          segments.empty? ? nil : segments
        end

        def parse_transcription_response(response, model:)
          data = response.body

          return RubyLLM::Transcription.new(text: data, model: model) if data.is_a?(String)

          usage = data['usage'] || {}

          RubyLLM::Transcription.new(
            text: data['text'],
            model: model,
            language: data['language'],
            duration: data['duration'] || transcription_duration(usage),
            segments: data['segments'],
            words: data['words'],
            audio_seconds: billed_audio_seconds(usage, data['duration']),
            reported_cost: reported_cost(usage),
            **transcription_tokens(usage)
          )
        end

        def transcription_tokens(usage)
          {
            input_tokens: usage['input_tokens'] || usage['prompt_tokens'],
            output_tokens: usage['output_tokens'] || usage['completion_tokens']
          }
        end

        def transcription_duration(usage)
          usage['seconds']
        end

        def billed_audio_seconds(usage, duration = nil)
          return usage['seconds'] if usage['type'] == 'duration'

          duration if transcription_tokens(usage).values.all?(&:nil?)
        end
      end
    end
  end
end
