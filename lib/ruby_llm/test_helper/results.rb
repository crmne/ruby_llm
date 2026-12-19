# frozen_string_literal: true

module RubyLLM
  module TestHelper
    module Results # :nodoc:
      FinishedJob = Struct.new(:provider, :config, :video) do
        def download_video(_job) = video
      end

      module_function

      def embedding(vectors, text, model:)
        if text.is_a?(Array)
          vectors = Array.new(text.size) { vectors } if vectors.all?(Numeric)
          unless vectors.size == text.size
            raise ArgumentError, "stub_embed has #{vectors.size} vectors for #{text.size} texts"
          end
        end
        Embedding.new(vectors:, model:)
      end

      def image(files, model:, count: nil)
        images = Support::Utils.to_safe_array(files).map do |file|
          attachment = Attachment.new(file)
          Image.new(data: attachment.encoded, mime_type: attachment.mime_type, model:)
        end
        if files.is_a?(Array)
          return images if count.nil? || count == images.size

          raise ArgumentError, "stub_paint has #{images.size} images for count: #{count}"
        end

        count.to_i > 1 ? Array.new(count, images.first) : images.first
      end

      def speech(file, model:, voice: nil, format: nil)
        speech = Speech.new(data: Attachment.new(file).content, model:, voice:, format:)
        yield SpeechChunk.new(data: speech.data, format: speech.format, mime_type: speech.mime_type) if block_given?
        speech
      end

      def transcription(text, model:, language: nil)
        if block_given?
          text.scan(/\S+\s*|\s+/).each { |word| yield TranscriptionChunk.new(type: TranscriptionChunk::DELTA, delta: word) }
          yield TranscriptionChunk.new(type: TranscriptionChunk::DONE, text:)
        end
        Transcription.new(text:, model:, language:)
      end

      def ocr(pages, model:)
        OCR.new(pages: Array(pages).map.with_index { |markdown, index| { 'index' => index, 'markdown' => markdown } },
                model:)
      end

      def moderation(verdict, input, model:)
        categories = verdict.is_a?(TrueClass) || verdict.is_a?(FalseClass) ? [] : Array(verdict).map(&:to_s)
        flagged = verdict == true || categories.any?
        results = Array.new([Array(input).size, 1].max) do
          Moderation::Result.new(flagged:, categories:, category_scores: categories.to_h { |name| [name, 1.0] })
        end
        Moderation.new(id: "modr-#{SecureRandom.hex(4)}", model:, results:)
      end

      def rerank(scores, documents, model:, top_n: nil)
        unless scores.size == documents.size
          raise ArgumentError, "stub_rerank has #{scores.size} scores for #{documents.size} documents"
        end

        results = documents.each_with_index.map do |document, index|
          Rerank::Result.new(index:, document:, score: scores[index])
        end
        Rerank.new(results: results.sort_by { |result| -result.score }.first(top_n || results.size), model:)
      end

      def judgment(answers, questions, model:, model_info:)
        answers = answers.transform_keys(&:to_s)
        unknown = answers.keys - questions.values.map { |question| question.name.to_s }
        raise ArgumentError, "stub_judge answers questions the judge doesn't ask: #{unknown.join(', ')}" if unknown.any?

        typed = questions.values.to_h { |question| [question.name, answer(answers[question.name.to_s], question)] }
        Judgment.new(answers: typed, model:, model_info:)
      end

      def answer(value, question)
        case question.type
        when :probability then Probability.new(probability: value || 0.0)
        when :choice then choice(value, question)
        else score(value || 0, question)
        end
      end

      def choice(value, question)
        options = question.criteria.keys
        picked = value.nil? ? options.first : options.find { |option| option.to_s == value.to_s }
        raise ArgumentError, "#{value.inspect} is not an option of #{question.name}" if picked.nil?

        Choice.new(choice: picked, probabilities: options.to_h { |option| [option, option == picked ? 1.0 : 0.0] },
                   confidence: 1.0)
      end

      def score(level, question)
        levels = question.criteria
        raise ArgumentError, "#{question.name} has no level #{level.inspect}" unless levels.each_index.include?(level)

        probabilities = levels.each_index.to_h { |index| [index, index == level ? 1.0 : 0.0] }
        Score.new(score: level, levels:, probabilities:, confidence: 1.0)
      end

      def video_job(file, provider:, model:)
        attachment = Attachment.new(file)
        video = Video.new(data: attachment.content, mime_type: attachment.mime_type, model:)
        protocol = FinishedJob.new(provider, provider.config, video)
        VideoJob.new(id: "video_#{SecureRandom.hex(4)}", protocol:, model:, status: :completed)
      end

      def research_job(report, provider:, agent:)
        protocol = FinishedJob.new(provider, provider.config)
        ResearchJob.new(id: "research_#{SecureRandom.hex(4)}", provider: provider.slug, agent:, protocol:,
                        status: :completed, message: Message.new(role: :assistant, content: report))
      end
    end
  end
end
