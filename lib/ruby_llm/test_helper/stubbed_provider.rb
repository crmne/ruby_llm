# frozen_string_literal: true

module RubyLLM
  module TestHelper
    module StubbedProvider # :nodoc:
      STUBS = {
        chat: :stub_replies, embed: :stub_embed, paint: :stub_paint, animate: :stub_animate, speak: :stub_speak,
        transcribe: :stub_transcribe, ocr: :stub_ocr, moderate: :stub_moderate, rerank: :stub_rerank,
        judge: :stub_judge, research: :stub_research
      }.freeze
      INTERNAL_OPTIONS = %i[model before_request usage_recorder progress_recorder protocol].freeze

      # Skips the API key check, which some providers define for themselves.
      def initialize(config)
        if Script.active?
          @config = config
          @connection = Transport::Connection.new(self, config)
        else
          super
        end
      end

      def complete(messages, **options, &)
        reply, settings = scripted(:chat, messages.dup, options) { return super }
        tool_call = reply if reply.is_a?(ToolCall)
        text = tool_call ? '' : reply.to_s
        stream(text, settings, options[:model], &) if block_given?
        Message.new(role: :assistant, content: text, model: options[:model].id,
                    tool_calls: tool_call && { tool_call.id => tool_call }, input_tokens: 1, output_tokens: 1,
                    reported_cost: settings[:cost])
      end

      def embed(text, **options)
        vectors, = scripted(:embed, text, options) { return super }
        Results.embedding(vectors, text, model: model_id_for(options[:model]))
      end

      def paint(prompt, **options)
        files, = scripted(:paint, prompt, options) { return super }
        Results.image(files, model: model_id_for(options[:model]), count: options[:count])
      end

      def animate_later(prompt, **options)
        file, = scripted(:animate, prompt, options) { return super }
        Script.remember(Results.video_job(file, provider: self, model: model_id_for(options[:model])))
      end

      def find_video_job(id, **)
        Script.job(id) || super
      end

      def speak(input, **options, &)
        file, = scripted(:speak, input, options) { return super }
        Results.speech(file, model: model_id_for(options[:model]), voice: options[:voice], format: options[:format], &)
      end

      def transcribe(audio_file, **options, &)
        text, = scripted(:transcribe, audio_file, options) { return super }
        Results.transcription(text.to_s, model: model_id_for(options[:model]), language: options[:language], &)
      end

      def ocr(file, **options)
        pages, = scripted(:ocr, file, options) { return super }
        Results.ocr(pages, model: model_id_for(options[:model]))
      end

      def moderate(input, **options)
        verdict, = scripted(:moderate, input, options) { return super }
        Results.moderation(verdict, input, model: model_id_for(options[:model]))
      end

      def rerank(query, documents, **options)
        scores, = scripted(:rerank, query, options.merge(documents:)) { return super }
        Results.rerank(scores, documents, model: model_id_for(options[:model]), top_n: options[:top_n])
      end

      def judge(input, **options)
        answers, = scripted(:judge, input, options) { return super }
        Results.judgment(answers || {}, options[:questions], model: model_id_for(options[:model]),
                                                             model_info: options[:model])
      end

      def research_later(prompt, **options)
        report, = scripted(:research, prompt, options, model: options[:agent]) { return super }
        Script.remember(Results.research_job(report.to_s, provider: self, agent: options[:agent]))
      end

      def find_research_job(id)
        Script.job(id) || super
      end

      private

      def scripted(operation, input, options, model: model_id_for(options[:model]))
        Script.record(Request.new(operation:, provider: slug, model:, input: snapshot(input),
                                  options: snapshot(options.except(*INTERNAL_OPTIONS))))
        result, settings = Script.next_result(operation)
        unless settings
          raise stray(operation, model) if Script.strays_prevented?

          yield
        end
        raise result if result.is_a?(Exception)

        [result, settings]
      end

      def snapshot(value)
        case value
        when Hash then value.to_h { |key, item| [key, snapshot(item)] }
        when Array then value.map { |item| snapshot(item) }
        when String then value.dup
        else value
        end
      end

      def stray(operation, model)
        StrayRequestError.new("#{operation} would call #{name} (#{model}) in a test that prevents stray " \
                              "requests. Stub it with #{STUBS.fetch(operation)}.")
      end

      def stream(text, settings, model)
        text.scan(/\S+\s*|\s+/).each do |word|
          sleep settings[:interval] if settings[:interval]
          yield Chunk.new(role: :assistant, content: word, model: model.id)
        end
      end
    end

    module StrayGuard # :nodoc:
      %i[post get patch delete].each do |method|
        define_method(method) do |url, *args, **options, &block|
          if Script.strays_prevented?
            raise StrayRequestError, "#{method.upcase} #{StrayGuard.shown(url)} would reach #{provider.name} " \
                                     'in a test that prevents stray requests.'
          end

          super(url, *args, **options, &block)
        end
      end

      def self.shown(url)
        url.to_s.sub(/[?#].*/m, '').sub(%r{\A([a-z][a-z0-9+.-]*://)[^/]*@}i, '\1')
      end
    end

    module StrayBasicGuard # :nodoc:
      def basic(config = RubyLLM.config)
        super do |faraday|
          faraday.use StrayMiddleware
          yield faraday if block_given?
        end
      end
    end

    class StrayMiddleware < Faraday::Middleware # :nodoc:
      def call(env)
        if Script.strays_prevented?
          raise StrayRequestError, "#{env.method.upcase} #{StrayGuard.shown(env.url)} would leave the process " \
                                   'in a test that prevents stray requests.'
        end

        @app.call(env)
      end
    end
  end
end
