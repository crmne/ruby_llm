# frozen_string_literal: true

module RubyLLM
  module Providers
    # Google Vertex AI implementation
    class VertexAI < Provider
      include Protocols::Gemini::RetryInfo

      protocol :gemini, VertexAI::Gemini, batches: VertexAI::Gemini::Batches
      protocol :anthropic, VertexAI::Anthropic, batches: VertexAI::Anthropic::Batches
      protocol :interactions, VertexAI::Interactions
      protocol :mistral, VertexAI::Mistral
      protocol :meta, VertexAI::Meta
      protocol :chat_completions, VertexAI::ChatCompletions, batches: VertexAI::ChatCompletions::Batches
      protocol :embed_content, VertexAI::EmbedContent
      protocol :embedding_prediction, Protocols::VertexAI::EmbeddingPrediction
      protocol :transcription, VertexAI::Transcription
      protocol :live_transcription, VertexAI::LiveTranscription
      protocol :ranking, Protocols::VertexAI::Ranking
      protocol :text_to_speech, Protocols::VertexAI::TextToSpeech
      protocol :music_prediction, Protocols::VertexAI::MusicPrediction
      protocol :research, Protocols::VertexAI::Research
      protocol :files, Protocols::VertexAI::Files

      SCOPES = [
        'https://www.googleapis.com/auth/cloud-platform',
        'https://www.googleapis.com/auth/generative-language.retriever'
      ].freeze

      class << self
        def capabilities
          VertexAI::Capabilities
        end

        def between_tools_off?(model_id) # :nodoc:
          Providers::Anthropic.between_tools_off?(model_id)
        end

        def thinking_off_control(model_id) # :nodoc:
          { enabled: false } if between_tools_off?(model_id)
        end

        def cache_write_input_multiplier(model_id, ttl) # :nodoc:
          Providers::Anthropic.cache_write_input_multiplier(model_id, ttl) if model_id.to_s.start_with?('claude')
        end

        def models_dev_alias(...)
          VertexAI::Models.models_dev_alias(...)
        end

        # models.dev pins Vertex AI models to a version (claude-haiku-4-5@20251001);
        # Vertex AI serves them by bare name.
        def models_dev_model_id(id)
          id&.split('@')&.first
        end

        def open_telemetry_name # :nodoc:
          'gcp.vertex_ai'
        end

        def models_dev_provider_ids # :nodoc:
          %w[google-vertex]
        end
      end

      def initialize(config) # :nodoc:
        super
        @connection = signed_connection(api_base)
      end

      # Vertex AI hosts models from several publishers, each speaking its
      # native protocol. Publisher-prefixed ids are MaaS models served
      # through the OpenAI-compatible endpoint.
      def protocol_for(model, operation: nil, **)
        return protocols[:ranking] if operation == :rerank

        audio = audio_protocol_for(model.id, operation)
        return audio if audio

        if operation == :embed && %w[gemini-embedding-2 gemini-embedding-2-preview].include?(model.id)
          return protocols[:embed_content]
        end

        case model.id
        when %r{/} then protocols[:chat_completions]
        when /\Aclaude/ then protocols[:anthropic]
        when VertexAI::Mistral::MODELS then protocols[:mistral]
        when VertexAI::Meta::MODELS then protocols[:meta]
        else super
        end
      end

      def location_path
        "projects/#{@config.vertexai_project_id}/locations/#{@config.vertexai_location}"
      end

      def model_path(model, publisher: 'google')
        "#{location_path}/publishers/#{publisher}/models/#{model}"
      end

      def batch_protocol
        batch_protocol_for_name(:gemini)
      end

      def batch_protocol_for(requests)
        kinds = requests.map { |request| request.key?(:text) }.uniq
        raise Error, 'Vertex AI batches take chat or embedding requests, not both' unless kinds.size == 1
        return protocols[:embedding_prediction] if kinds.first

        models = requests.map { |request| request.fetch(:model) }.uniq
        raise Error, 'vertexai batch requests must use one model per submission' unless models.one?

        protocol_name = batch_protocol_name_for(models.first)
        protocol = batch_protocol_for_name(protocol_name)
        return protocol if protocol

        raise Error, 'vertexai batch requests currently support Gemini, Anthropic, and MaaS chat models'
      end
      private :batch_protocol, :batch_protocol_for

      def find_batch(id)
        batch = super
        protocol = batch_protocol_for_model_path(batch[:model])

        protocol ? batch.merge(batch_protocol: protocol) : batch
      end

      def batch_cost_multiplier(model:, component:)
        return if model.id.include?('/')
        return 1 if !model.id.start_with?('claude') && %i[cache_read cache_write].include?(component)

        0.5
      end

      def api_base
        api_base_for(@config.vertexai_location)
      end

      # Uploads are objects in the configured bucket, readable with any
      # credentials the bucket admits.
      def account_identity
        bucket = @config.vertexai_batch_gcs_uri
        account_digest(bucket) if bucket
      end

      def api_base_for(location)
        if @config.vertexai_api_base
          return configured_api_base(:vertexai_api_base, example: 'https://LOCATION-aiplatform.googleapis.com/v1beta1',
                                                         endpoints: %r{/projects/.*\z})
        end

        case location.to_s
        when 'global' then 'https://aiplatform.googleapis.com/v1beta1'
        when 'eu', 'us' then "https://aiplatform.#{location}.rep.googleapis.com/v1beta1"
        else "https://#{location}-aiplatform.googleapis.com/v1beta1"
        end
      end

      def ranking_config # :nodoc:
        @config.vertexai_ranking_config ||
          "projects/#{@config.vertexai_project_id}/locations/global/rankingConfigs/default_ranking_config"
      end

      def ranking_connection # :nodoc:
        base = @config.vertexai_ranking_api_base || 'https://discoveryengine.googleapis.com/v1'
        @ranking_connection ||= signed_connection(
          base, headers: { 'X-Goog-User-Project' => @config.vertexai_project_id }
        )
      end

      # Cloud Text-to-Speech answers at the multi-region or region named by
      # vertexai_location, never at the global endpoint unless asked for it.
      def text_to_speech_connection # :nodoc:
        @text_to_speech_connection ||= signed_connection(
          text_to_speech_api_base, headers: { 'X-Goog-User-Project' => @config.vertexai_project_id }
        )
      end

      # Signs each attempt as it is sent, so a retry never replays an access
      # token that expired while the previous attempt waited.
      def signed_connection(base_url, headers: {}) # :nodoc:
        Transport::Connection.new(self, @config, api_base: base_url, headers:, signer: ->(_env) { self.headers })
      end

      # The rescue can't name Google::Auth::AuthorizationError directly:
      # when googleauth is missing, evaluating the constant would replace
      # the helpful install error with a NameError.
      def headers
        Credentials.for(@config).headers
      rescue StandardError => e
        raise unless defined?(Google::Auth::AuthorizationError) && e.is_a?(Google::Auth::AuthorizationError)

        raise UnauthorizedError, "Invalid Google Cloud credentials for Vertex AI: #{e.message}"
      end

      def google_credentials # :nodoc:
        Credentials.for(@config).authorizer
      end

      class << self
        def configuration_options
          %i[
            vertexai_project_id
            vertexai_location
            vertexai_credentials
            vertexai_api_base
            vertexai_batch_gcs_uri
            vertexai_ranking_api_base
            vertexai_ranking_config
            vertexai_token_timeout
          ]
        end

        def configuration_requirements
          %i[vertexai_project_id vertexai_location]
        end
      end

      private

      def text_to_speech_api_base
        location = @config.vertexai_location.to_s
        host = location == 'global' ? 'texttospeech.googleapis.com' : "#{location}-texttospeech.googleapis.com"
        "https://#{host}/v1"
      end

      def audio_protocol_for(id, operation)
        case operation
        when :transcribe then transcription_protocol_for(id)
        when :speak then protocols[:text_to_speech] if Protocols::VertexAI::TextToSpeech::MODELS.include?(id)
        when :compose then composition_protocol_for(id)
        end
      end

      def composition_protocol_for(id)
        return protocols[:music_prediction] if Protocols::VertexAI::MusicPrediction::MODELS.include?(id)

        protocols[:interactions] if id.start_with?('lyria')
      end

      def transcription_protocol_for(id)
        case id
        when 'gemini-3.5-transcribe-preview' then protocols[:transcription]
        when 'gemini-3.5-transcribe-live-preview' then protocols[:live_transcription]
        end
      end

      def batch_protocol_name_for(model)
        case model
        when %r{/} then :chat_completions
        when /\Aclaude/ then :anthropic
        when VertexAI::Mistral::MODELS then :mistral
        when VertexAI::Meta::MODELS then :meta
        else :gemini
        end
      end

      def batch_protocol_for_model_path(model_path)
        if Protocols::VertexAI::EmbeddingPrediction::MODELS.include?(model_path.to_s.split('/').last)
          return protocols[:embedding_prediction]
        end

        case model_path.to_s
        when %r{/publishers/google/models/}, %r{\Apublishers/google/models/}
          batch_protocol_for_name(:gemini)
        when %r{/publishers/anthropic/models/}, %r{\Apublishers/anthropic/models/}
          batch_protocol_for_name(:anthropic)
        when %r{/publishers/mistralai/models/}, %r{\Apublishers/mistralai/models/}
          nil
        when %r{/publishers/[^/]+/models/}, %r{\Apublishers/[^/]+/models/}
          batch_protocol_for_name(:chat_completions)
        end
      end
    end
  end
end
