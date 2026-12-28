# frozen_string_literal: true

SKIP_LOCAL_PROVIDER_TESTS = ENV['SKIP_LOCAL_PROVIDER_TESTS'].to_s.match?(/\A(1|true|yes)\z/i)
LOCAL_PROVIDER_SLUGS = %i[ollama gpustack].freeze

# Providers with no recorded cassettes yet. Their rows join the live matrix
# only when a key is present to record against, so the suite stays green
# without one.
UNRECORDED_PROVIDER_KEYS = { qwencloud: 'QWENCLOUD_API_KEY' }.freeze

def filter_local_providers(models)
  models = models.reject { |model| LOCAL_PROVIDER_SLUGS.include?(model[:provider]) } if SKIP_LOCAL_PROVIDER_TESTS
  filter_unrecorded_providers(models)
end

def filter_unrecorded_providers(models)
  models.select { |model| provider_recorded?(model[:provider]) }
end

# Whether a provider's live examples can run: either cassettes exist for it, or
# a key is configured to record them with.
def provider_recorded?(provider)
  key = UNRECORDED_PROVIDER_KEYS[provider]
  key.nil? || !ENV[key].to_s.empty?
end

def each_model(models)
  models.each { |model_info| yield model_info[:provider], model_info[:model], model_info }
end

# Skips an example that can neither replay nor record: no cassette on disk
# and no key to make one with. Checking the cassette rather than VCR's
# recording? matters in CI, where record: :none makes recording? false for
# every example, so a recording-only guard never fires and the example
# fails on the missing cassette instead of skipping.
def skip_without_cassette_or_key(env_key)
  return unless ENV.fetch(env_key, nil).to_s.empty?

  cassette = VCR.current_cassette
  return if cassette && File.exist?(cassette.file)

  skip "Set #{env_key} to record this cassette"
end

META_TEST_MODEL = 'muse-spark-1.3'

chat_models = [
  { provider: :anthropic, model: 'claude-haiku-4-5' },
  { provider: :azure, model: 'grok-4-1-fast-non-reasoning' },
  { provider: :bedrock, model: 'amazon.nova-2-lite-v1:0' },
  { provider: :cohere, model: 'command-a-03-2025' },
  { provider: :deepseek, model: 'deepseek-v4-flash' },
  { provider: :gemini, model: 'gemini-2.5-flash' },
  { provider: :gpustack, model: 'qwen3', backend: :llama_cpp },
  { provider: :hetzner, model: 'Aleph-Alpha/Kolibri-1' },
  { provider: :meta, model: META_TEST_MODEL },
  { provider: :minimax, model: 'MiniMax-M3.1-Flash' },
  { provider: :mistral, model: 'mistral-small-latest' },
  { provider: :moonshot, model: 'kimi-k3' },
  { provider: :ollama, model: 'qwen3' },
  { provider: :ollama_cloud, model: 'gpt-oss:120b' },
  { provider: :openai, model: 'gpt-5.6-luna' },
  { provider: :openrouter, model: 'claude-haiku-4-5' },
  { provider: :perplexity, model: 'openai/gpt-5.6-luna' },
  { provider: :qwencloud, model: 'qwen4-max' },
  { provider: :vertexai, model: 'gemini-2.5-flash' },
  { provider: :xai, model: 'grok-4-1-fast-non-reasoning' },
  { provider: :zai, model: 'glm-5.3-flash' }
].freeze
CHAT_MODELS = filter_local_providers(chat_models).freeze

structured_output_models = [
  { provider: :anthropic, model: 'claude-haiku-4-5' },
  { provider: :azure, model: 'grok-4-1-fast-non-reasoning' },
  { provider: :bedrock, model: 'claude-haiku-4-5' },
  { provider: :cohere, model: 'command-a-03-2025' },
  { provider: :gemini, model: 'gemini-3-flash-preview' },
  { provider: :hetzner, model: 'Aleph-Alpha/Kolibri-1' },
  { provider: :meta, model: META_TEST_MODEL },
  { provider: :mistral, model: 'mistral-small-latest' },
  { provider: :moonshot, model: 'kimi-k3' },
  { provider: :openai, model: 'gpt-5.6-luna' },
  { provider: :openrouter, model: 'claude-haiku-4-5' },
  { provider: :qwencloud, model: 'qwen4-max' },
  { provider: :vertexai, model: 'gemini-3-flash-preview' },
  { provider: :xai, model: 'grok-4-1-fast-non-reasoning' },
  { provider: :zai, model: 'glm-5.3-flash' }
]
STRUCTURED_OUTPUT_MODELS = filter_local_providers(structured_output_models).freeze

thinking_models = [
  { provider: :anthropic, model: 'claude-haiku-4-5' },
  { provider: :azure, model: 'gpt-5-nano' },
  { provider: :bedrock, model: 'claude-haiku-4-5' },
  { provider: :cohere, model: 'command-a-reasoning-08-2025' },
  { provider: :gemini, model: 'gemini-3-flash-preview' },
  { provider: :gpustack, model: 'qwen3' },
  { provider: :hetzner, model: 'zai-org/GLM-5.3-Flash' },
  { provider: :meta, model: META_TEST_MODEL },
  { provider: :minimax, model: 'MiniMax-M3.1-Flash' },
  { provider: :mistral, model: 'mistral-small-latest' },
  { provider: :moonshot, model: 'kimi-k3' },
  { provider: :ollama, model: 'qwen3' },
  { provider: :openai, model: 'gpt-5.4' },
  { provider: :openrouter, model: 'claude-haiku-4-5' },
  { provider: :qwencloud, model: 'qwen4-max' },
  { provider: :vertexai, model: 'gemini-3-flash-preview' },
  { provider: :xai, model: 'grok-3-mini' },
  { provider: :zai, model: 'glm-5.3-flash' }
].freeze
THINKING_MODELS = filter_local_providers(thinking_models).freeze

tool_search_models = [
  { provider: :anthropic, model: 'claude-haiku-4-5' },
  { provider: :bedrock, model: 'claude-haiku-4-5' },
  { provider: :openai, model: 'gpt-5.4' }
].freeze
TOOL_SEARCH_MODELS = filter_local_providers(tool_search_models).freeze

MULTIMODAL_TOOL_RESULT_MODELS = [
  { provider: :anthropic, model: 'claude-haiku-4-5' },
  { provider: :azure, model: 'grok-4-1-fast-non-reasoning', pdf: false },
  { provider: :bedrock, model: 'claude-sonnet-4-5' },
  { provider: :gemini, model: 'gemini-3-flash-preview' },
  { provider: :gemini, model: 'gemini-2.5-flash' },
  { provider: :hetzner, model: 'zai-org/GLM-5.3-Flash', pdf: false },
  { provider: :mistral, model: 'mistral-small-latest', pdf: false },
  { provider: :openai, model: 'gpt-5.6-luna' },
  { provider: :openrouter, model: 'gemini-3.7-flash' },
  { provider: :vertexai, model: 'gemini-3-flash-preview' },
  { provider: :vertexai, model: 'gemini-2.5-flash' },
  { provider: :xai, model: 'grok-4-1-fast-non-reasoning', pdf: false }
].freeze

PDF_MODELS = [
  { provider: :anthropic, model: 'claude-haiku-4-5' },
  { provider: :bedrock, model: 'claude-sonnet-4-5' },
  { provider: :gemini, model: 'gemini-2.5-flash' },
  { provider: :moonshot, model: 'kimi-k3' },
  { provider: :openai, model: 'gpt-5.6-luna' },
  { provider: :openrouter, model: 'gemini-3.7-flash' },
  { provider: :perplexity, model: 'openai/gpt-5.4-mini' },
  { provider: :vertexai, model: 'gemini-2.5-flash' }
].freeze

DOCUMENT_URL_MODELS = [
  { provider: :azure, model: 'gpt-5.6-luna', protocol: :responses },
  { provider: :meta, model: META_TEST_MODEL },
  { provider: :openai, model: 'gpt-5.6-luna' },
  { provider: :openrouter, model: 'gemini-3.7-flash', protocol: :responses },
  { provider: :xai, model: 'grok-4-1-fast-non-reasoning' }
].freeze

DOCUMENT_MODELS = [
  { provider: :bedrock, model: 'claude-sonnet-4-5', protocol: :converse },
  { provider: :mistral, model: 'mistral-small-latest' },
  { provider: :openai, model: 'gpt-5.6-luna' }
].freeze

SPREADSHEET_MODELS = [
  { provider: :bedrock, model: 'claude-sonnet-4-5', protocol: :converse },
  { provider: :openai, model: 'gpt-5.6-luna' }
].freeze

vision_models = [
  { provider: :anthropic, model: 'claude-haiku-4-5' },
  { provider: :azure, model: 'grok-4-1-fast-non-reasoning' },
  { provider: :bedrock, model: 'claude-sonnet-4-5' },
  { provider: :cohere, model: 'command-a-plus-05-2026' },
  { provider: :deepseek, model: 'deepseek-flash' },
  { provider: :gemini, model: 'gemini-2.5-flash' },
  { provider: :hetzner, model: 'zai-org/GLM-5.3-Flash' },
  { provider: :meta, model: META_TEST_MODEL },
  { provider: :minimax, model: 'MiniMax-M3.1-Flash' },
  { provider: :mistral, model: 'mistral-medium-latest' },
  { provider: :moonshot, model: 'kimi-k3' },
  { provider: :ollama, model: 'gemma4' },
  { provider: :openai, model: 'gpt-5.6-luna' },
  { provider: :openrouter, model: 'claude-haiku-4-5' },
  { provider: :qwencloud, model: 'qwen4-max' },
  { provider: :vertexai, model: 'gemini-2.5-flash' },
  { provider: :xai, model: 'grok-4-1-fast-non-reasoning' },
  { provider: :zai, model: 'glm-5.3-flash' }
].freeze
VISION_MODELS = filter_local_providers(vision_models).freeze

video_models = [
  { provider: :bedrock, model: 'amazon.nova-2-lite-v1:0' },
  { provider: :gemini, model: 'gemini-2.5-flash' },
  { provider: :meta, model: 'muse-spark-1.2' },
  { provider: :minimax, model: 'MiniMax-M3.1-Flash' },
  { provider: :moonshot, model: 'kimi-k2.6' },
  { provider: :qwencloud, model: 'qwen4-max' },
  { provider: :vertexai, model: 'gemini-2.5-flash' },
  { provider: :zai, model: 'glm-5.3-flash' }
].freeze
VIDEO_MODELS = filter_unrecorded_providers(video_models).freeze

audio_models = [
  { provider: :bedrock, model: 'mistral.voxtral-mini-3b-2507' },
  { provider: :openai, model: 'gpt-audio-mini' },
  { provider: :gemini, model: 'gemini-2.5-flash' },
  { provider: :meta, model: 'muse-spark-1.2' },
  { provider: :mistral, model: 'voxtral-small-latest' },
  { provider: :qwencloud, model: 'qwen3.8-omni-flash' }
].freeze
AUDIO_MODELS = filter_unrecorded_providers(audio_models).freeze

# dimensions: the size to request from a model that accepts one, or nil for
# models that only return their native size.
embedding_models = [
  { provider: :azure, model: 'Cohere-embed-v3-english', dimensions: nil },
  { provider: :bedrock, model: 'amazon.titan-embed-text-v2:0', dimensions: 1024 },
  { provider: :cohere, model: 'embed-v4.0', dimensions: 1024 },
  { provider: :gemini, model: 'gemini-embedding-001' },
  { provider: :hetzner, model: 'BAAI/bge-m3', dimensions: nil },
  { provider: :mistral, model: 'mistral-embed', dimensions: nil },
  { provider: :openai, model: 'text-embedding-3-small' },
  { provider: :openrouter, model: 'openai/text-embedding-3-small' },
  { provider: :vertexai, model: 'text-embedding-004' }
].freeze
EMBEDDING_MODELS = filter_unrecorded_providers(embedding_models).freeze

# Vertex AI TTS models (gemini-2.5-*-tts) 404 on the global and us-central1
# endpoints, so speech is exercised through the Gemini API instead.
speech_models = [
  # Deepgram names the voice inside the model id, so the row carries no
  # voice: asking for one would speak a different model than the row names.
  # Protocols::Deepgram::Speech specs cover that substitution.
  { provider: :deepgram, model: 'aura-2-thalia-en' },
  { provider: :gemini, model: 'gemini-2.5-flash-preview-tts' },
  { provider: :minimax, model: 'speech-2.8-turbo', assume_model_exists: true },
  { provider: :mistral, model: 'voxtral-mini-tts-latest', voice: 'en_paul_neutral' },
  { provider: :ollama, model: 'phonon', assume_model_exists: true },
  { provider: :openai, model: 'gpt-4o-mini-tts' },
  { provider: :openrouter, model: 'hexgrad/kokoro-82m', voice: 'af_bella' },
  { provider: :xai, model: 'grok-tts' }
].freeze
SPEECH_MODELS = filter_local_providers(speech_models).freeze

transcription_models = [
  { provider: :cohere, model: 'cohere-transcribe-03-2026' },
  { provider: :deepgram, model: 'nova-3-general' },
  { provider: :gemini, model: 'gemini-2.5-flash' },
  { provider: :meta, model: 'muse-voice-transcribe-1.0' },
  { provider: :minimax, model: 'asr-1.0', assume_model_exists: true },
  { provider: :mistral, model: 'voxtral-mini-latest' },
  { provider: :openai, model: 'gpt-4o-transcribe-diarize' },
  { provider: :openai, model: 'whisper-1' },
  { provider: :openrouter, model: 'openai/gpt-4o-mini-transcribe' },
  { provider: :vertexai, model: 'gemini-2.5-flash' },
  { provider: :xai, model: 'grok-stt' }
].freeze
TRANSCRIPTION_MODELS = filter_unrecorded_providers(transcription_models).freeze

VIDEO_GENERATION_MODELS = [
  { provider: :gemini, model: 'gemini-omni-1.2-flash', assume_model_exists: true,
    provider_options: { response_format: { duration: '3s', resolution: '360p' } } },
  { provider: :minimax, model: 'MiniMax-H3-Lite', assume_model_exists: true,
    provider_options: { duration: 4, resolution: '480P' } },
  { provider: :xai, model: 'grok-imagine-video',
    provider_options: { duration: 1, resolution: '480p' } }
].freeze

image_generation_models = [
  { provider: :openai, model: 'gpt-image-2.6-flare', supports_size: false },
  { provider: :gemini, model: 'gemini-3.1-flash-lite-image', supports_size: false },
  { provider: :vertexai, model: 'gemini-3.1-flash-lite-image', supports_size: false },
  { provider: :openrouter, model: 'google/gemini-3.1-flash-lite-image', supports_size: false },
  { provider: :minimax, model: 'image-01', supports_size: true, assume_model_exists: true },
  { provider: :xai, model: 'grok-imagine-image', supports_size: false }
].freeze
IMAGE_GENERATION_MODELS = filter_local_providers(image_generation_models).freeze

# Keep individual examples on the same models as the live matrices. Named
# alternatives cover features that need a different model from the default.
# Use the unfiltered rows so unit specs also work with local providers disabled.
TEST_MODELS = {
  judgment: [{ provider: :typesafe, model: 'jev-latest' }, { provider: :openai, model: 'gpt-6-luna' },
             { provider: :openrouter, model: 'typesafe/jev-1.14' }, { provider: :azure, model: 'gpt-6-luna' },
             { provider: :gemini, model: 'gemini-decision-1' },
             { provider: :perplexity, model: 'pplx-decider-latest' }],
  judgment_multimodal: [{ provider: :openrouter, model: 'cloudflare/clef-omni' }],
  azure_cohere_embedding: [{ provider: :azure, model: 'embed-v-4-0' }],
  azure_cohere_rerank: [{ provider: :azure, model: 'Cohere-rerank-v4.0-fast' }],
  titan_multimodal_embedding: [{ provider: :bedrock, model: 'amazon.titan-embed-image-v1' }],
  bedrock_rerank: [{ provider: :bedrock, model: 'amazon.rerank-v1:0' }],
  bedrock_claude: [{ provider: :bedrock, model: 'claude-haiku-4-5' }],
  bedrock_video: [{ provider: :bedrock, model: 'luma.ray-v2:0' }],
  vertexai_rerank: [{ provider: :vertexai, model: 'semantic-ranker-default-004', assume_model_exists: true }],
  vertexai_meta: %w[muse-ember-1.1 muse-ember-1.0 muse-spark-1.3 muse-wonder-1.0].map do |model|
    { provider: :vertexai, model:, assume_model_exists: true }
  end,
  chat: chat_models,
  structured_output: structured_output_models,
  thinking: thinking_models,
  vision: vision_models,
  embedding: embedding_models,
  speech: speech_models,
  transcription: transcription_models,
  diarization: [{ provider: :openrouter, model: 'microsoft/mai-transcribe-2' }],
  image: image_generation_models,
  video: VIDEO_GENERATION_MODELS,
  video_extension: [
    { provider: :xai, model: 'grok-imagine-video' },
    { provider: :gemini, model: 'gemini-omni-1.2-flash', assume_model_exists: true }
  ],
  elevenlabs_image: [{ provider: :elevenlabs, model: 'gemini-3.1-flash-lite-image', assume_model_exists: true }],
  elevenlabs_video: [{ provider: :elevenlabs, model: 'veo-3.1-fast-generate-001', assume_model_exists: true }],
  vertexai_video: [{ provider: :vertexai, model: 'veo-3.1-fast-generate-001' }],
  azure_image: [{ provider: :azure, model: 'gpt-image-2' }],
  bedrock_image: [{ provider: :bedrock, model: 'stability.sd3-5-large-v1:0' }],
  bedrock_image_edit: [{ provider: :bedrock, model: 'us.stability.stable-image-inpaint-v1:0' }],
  bedrock_transcription: [{ provider: :bedrock, model: 'mistral.voxtral-small-24b-2507' }],
  azure_speech: [{ provider: :azure, model: 'gpt-4o-mini-tts' }],
  azure_transcription: [{ provider: :azure, model: 'gpt-4o-mini-transcribe' }],
  parallel_tools: [{ provider: :openrouter, model: 'upstage/solar-mini-4-5' }],
  temperature: [{ provider: :openai, model: 'gpt-5.4-nano' }, { provider: :perplexity, model: 'perplexity/sonar' }],
  alternate_chat: [{ provider: :openai, model: 'gpt-4.1-mini' }],
  alternate_batch: [{ provider: :openai, model: 'gpt-5.6-terra' }],
  alternate_embedding: [{ provider: :openai, model: 'text-embedding-3-large' }],
  batch: [{ provider: :openrouter, model: 'google/gemini-3.7-flash' }],
  batch_embedding: [{ provider: :openrouter, model: 'google/gemini-embedding-001' }],
  alternate_speech: [{ provider: :openai, model: 'tts-1' }],
  reasoning_effort: [{ provider: :openai, model: 'gpt-5.2' }],
  adaptive_thinking: [{ provider: :anthropic, model: 'claude-sonnet-5' }],
  programmatic_tool_calling: [{ provider: :anthropic, model: 'claude-sonnet-5' },
                              { provider: :openai, model: 'gpt-5.6-luna' }],
  compaction: [{ provider: :anthropic, model: 'claude-sonnet-4-6' }],
  citations: [{ provider: :openrouter, model: 'perplexity/sonar' }, { provider: :perplexity, model: 'fast' }],
  router: [{ provider: :perplexity, model: 'perplexity/kimi-k3' }],
  agent: [{ provider: :perplexity, model: 'openai/gpt-5.6-luna' }],
  mcp: [
    { provider: :openrouter, model: 'x-ai/grok-4.3', protocol: :responses, approval: false },
    { provider: :openai, model: 'gpt-5.6-luna', protocol: :responses, approval: true },
    { provider: :azure, model: 'gpt-5.6-luna', protocol: :responses, approval: true },
    { provider: :gemini, model: 'gemini-3.8-flash', protocol: :interactions, approval: false }
  ],
  interactions: [{ provider: :vertexai, model: 'gemini-3.8-flash' }],
  always_thinking: [{ provider: :moonshot, model: 'kimi-k2.7-code' }],
  thinking_signatures: [
    { provider: :gemini, model: 'gemini-3.1-pro-preview' },
    { provider: :vertexai, model: 'gemini-3.1-pro-preview' }
  ],
  multimodal_embedding: [
    { provider: :gemini, model: 'gemini-embedding-2' },
    { provider: :vertexai, model: 'gemini-embedding-2' },
    { provider: :openrouter, model: 'google/gemini-embedding-2' },
    { provider: :bedrock, model: 'us.cohere.embed-v4:0' }
  ],
  document_embedding: [{ provider: :bedrock, model: 'amazon.nova-2-multimodal-embeddings-v1:0' }],
  local_multimodal_embedding: [{ provider: :ollama, model: 'embeddinggemma-2' }],
  passage_embedding: [{ provider: :perplexity, model: 'pplx-embed-v1-0.6b' }],
  ocr: [
    { provider: :mistral, model: 'mistral-ocr-latest' },
    { provider: :cohere, model: 'parse-v5.0' }
  ],
  rerank: [
    { provider: :cohere, model: 'rerank-v3.5' },
    { provider: :openrouter, model: 'voyageai/rerank-2.5-lite' }
  ],
  image_count: [{ provider: :openai, model: 'gpt-image-2' }],
  image_quality: [
    { provider: :openai, model: 'gpt-image-2' },
    { provider: :xai, model: 'grok-imagine-image-2.0' }
  ],
  streaming_transcription: [{ provider: :openai, model: 'gpt-4o-transcribe' }],
  language_list_transcription: [{ provider: :openai, model: 'gpt-transcribe' }],
  dedicated_transcription: [
    { provider: :gemini, model: 'gemini-3.5-transcribe' },
    { provider: :vertexai, model: 'gemini-3.5-transcribe-preview' }
  ],
  timestamp_transcription: [
    { provider: :openai, model: 'whisper-1' },
    { provider: :elevenlabs, model: 'scribe_v2' }
  ],
  live_transcription: [
    { provider: :gemini, model: 'gemini-3.5-transcribe-live' },
    { provider: :vertexai, model: 'gemini-3.5-transcribe-live-preview' }
  ],
  websocket_transcription: [
    { provider: :deepgram, model: 'nova-3-general' },
    { provider: :elevenlabs, model: 'scribe_v2_realtime', assume_model_exists: true }
  ],
  streaming_speech: [
    { provider: :deepgram, model: 'aura-2-thalia-en' },
    { provider: :elevenlabs, model: 'eleven_flash_v2_5' },
    { provider: :mistral, model: 'voxtral-mini-tts-latest', voice: 'en_paul_neutral' },
    { provider: :openai, model: 'gpt-4o-mini-tts' },
    { provider: :openrouter, model: 'hexgrad/kokoro-82m', voice: 'af_bella' },
    { provider: :xai, model: 'grok-tts' }
  ],
  search: [{ provider: :openai, model: 'gpt-5-search-api' }],
  cut_off_tool_call: [
    { provider: :openrouter, model: 'openai/gpt-4o-mini' },
    { provider: :openrouter, model: 'openai/gpt-5.2' }
  ],
  agentic_video: [{ provider: :gemini, model: 'gemini-3.5-flash-lite' }],
  composition: [
    { provider: :gemini, model: 'lyria-3-clip-preview' },
    { provider: :vertexai, model: 'lyria-3-clip-preview', assume_model_exists: true }
  ],
  music: [{ provider: :elevenlabs, model: 'music_v1', assume_model_exists: true }],
  sound_effect: [{ provider: :elevenlabs, model: 'eleven_text_to_sound_v2', assume_model_exists: true }],
  client_toolset: [{ provider: :anthropic, model: 'claude-sonnet-5' }],
  background_tools: [
    { provider: :anthropic, model: 'claude-haiku-5-5' },
    { provider: :openai, model: 'gpt-6.2-astra' }
  ],
  computer_tool: [{ provider: :openai, model: 'gpt-6.2-sol' }],
  native_shell: [{ provider: :openai, model: 'gpt-6.2-sol' }, { provider: :anthropic, model: 'claude-sonnet-5' }],
  tool_namespace: [{ provider: :openai, model: 'gpt-5.4' }],
  provider_tools: [
    { provider: :gemini, model: 'gemini-3.5-flash' },
    { provider: :openrouter, model: 'openai/gpt-5.2' },
    { provider: :xai, model: 'grok-4.3' }
  ]
}.freeze

def model_for(provider, purpose = :chat)
  row = TEST_MODELS.fetch(purpose).find { |model| model[:provider] == provider }
  raise KeyError, "No #{purpose} test model for #{provider}" unless row

  row.fetch(:model)
end
