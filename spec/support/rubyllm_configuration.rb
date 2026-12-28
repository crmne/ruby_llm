# frozen_string_literal: true

RubyLLM.configure do |config|
  config.max_retries = 0
  config.retry_backoff_factor = 0
  config.retry_interval = 0
  config.retry_interval_randomness = 0
end

# Specs tagged :live replay (or record) real provider APIs and get this context
# automatically. Untagged specs that only need configured keys include it by name.
RSpec.shared_context 'with configured RubyLLM' do
  before do
    RubyLLM.configure do |config|
      config.anthropic_api_key = ENV.fetch('ANTHROPIC_API_KEY', 'test')
      config.azure_api_base = 'https://rubyllm.services.ai.azure.com'
      config.azure_api_key = ENV.fetch('AZURE_API_KEY', 'test')
      config.bedrock_api_key = ENV.fetch('AWS_ACCESS_KEY_ID', 'test')
      config.bedrock_region = 'us-west-2'
      config.bedrock_secret_key = ENV.fetch('AWS_SECRET_ACCESS_KEY', 'test')
      config.bedrock_session_token = ENV.fetch('AWS_SESSION_TOKEN', nil)
      config.bedrock_batch_role_arn = ENV.fetch('BEDROCK_BATCH_ROLE_ARN', 'arn:aws:iam::123456789012:role/BedrockBatch')
      config.bedrock_batch_s3_uri = ENV.fetch('BEDROCK_BATCH_S3_URI', 's3://ruby-llm-test/batches')
      config.cohere_api_key = ENV.fetch('COHERE_API_KEY', 'test')
      config.deepgram_api_key = ENV.fetch('DEEPGRAM_API_KEY', 'test')
      config.deepseek_api_base = ENV.fetch('DEEPSEEK_API_BASE', nil)
      config.deepseek_api_key = ENV.fetch('DEEPSEEK_API_KEY', 'test')
      config.elevenlabs_api_key = ENV.fetch('ELEVENLABS_API_KEY', 'test')
      config.gemini_api_key = ENV.fetch('GEMINI_API_KEY', 'test')
      config.gpustack_api_base = ENV.fetch('GPUSTACK_API_BASE', 'http://localhost:11444/v1')
      config.gpustack_api_key = ENV.fetch('GPUSTACK_API_KEY', nil)
      config.hetzner_api_key = ENV.fetch('HETZNER_API_KEY', 'test')
      # Disable retries in tests for deterministic, fast failures.
      config.max_retries = 0
      config.meta_api_key = ENV.fetch('META_API_KEY', 'test')
      config.minimax_api_key = ENV.fetch('MINIMAX_API_KEY', 'test')
      config.mistral_api_key = ENV.fetch('MISTRAL_API_KEY', 'test')
      config.ollama_api_base = ENV.fetch('OLLAMA_API_BASE', 'http://localhost:11434/v1')
      config.moonshot_api_key = ENV.fetch('MOONSHOT_API_KEY', 'test')
      config.ollama_api_key = ENV.fetch('OLLAMA_API_KEY', nil)
      config.ollama_cloud_api_key = ENV.fetch('OLLAMA_CLOUD_API_KEY', 'test')
      config.openai_api_key = ENV.fetch('OPENAI_API_KEY', 'test')
      config.openrouter_api_key = ENV.fetch('OPENROUTER_API_KEY', 'test')
      config.perplexity_api_key = ENV.fetch('PERPLEXITY_API_KEY', 'test')
      config.qwencloud_api_key = ENV.fetch('QWENCLOUD_API_KEY', 'test')
      config.typesafe_api_key = ENV.fetch('TYPESAFE_API_KEY', 'test')
      config.request_timeout = 600
      config.retry_backoff_factor = 0
      config.retry_interval = 0
      config.retry_interval_randomness = 0
      config.vertexai_location = ENV.fetch('GOOGLE_CLOUD_LOCATION', 'global')
      config.vertexai_batch_gcs_uri = ENV.fetch('VERTEXAI_BATCH_GCS_URI', 'gs://ruby-llm-test/batches')
      config.vertexai_project_id = ENV.fetch('GOOGLE_CLOUD_PROJECT', 'test-project')
      config.vertexai_credentials = ENV.fetch('VERTEXAI_CREDENTIALS', nil)
      config.xai_api_key = ENV.fetch('XAI_API_KEY', 'test')
      config.xai_management_api_key = ENV.fetch('XAI_MANAGEMENT_API_KEY', 'test')
      config.zai_api_key = ENV.fetch('ZAI_API_KEY', 'test')
    end
  end
end

RSpec.configure do |config|
  config.include_context 'with configured RubyLLM', :live
end
