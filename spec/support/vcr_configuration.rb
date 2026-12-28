# frozen_string_literal: true

require 'uri'
require_relative 'realtime_credentials'
require_relative 'signed_media_urls'
require_relative 'cohere_vcr_configuration'

def googleapis_host?(uri)
  host = URI.parse(uri).host.to_s.downcase
  host == 'googleapis.com' || host.end_with?('.googleapis.com')
rescue URI::InvalidURIError
  false
end

# VCR Configuration
VCR.configure do |config|
  config.cassette_library_dir = 'spec/fixtures/vcr_cassettes'
  config.hook_into :webmock
  config.configure_rspec_metadata!

  # Don't record new HTTP interactions when running in CI
  config.default_cassette_options = {
    record: ENV['CI'] ? :none : :once
  }

  # Create new cassette directory if it doesn't exist
  FileUtils.mkdir_p(config.cassette_library_dir)

  # Allow HTTP connections when necessary - this will fail PRs by design if they don't have cassettes
  config.allow_http_connections_when_no_cassette = true

  # Filter out API keys from the recorded cassettes
  config.filter_sensitive_data('<ANTHROPIC_API_KEY>') { ENV.fetch('ANTHROPIC_API_KEY', nil) }
  config.filter_sensitive_data('<AZURE_API_KEY>') { ENV.fetch('AZURE_API_KEY', nil) }
  config.filter_sensitive_data('<AZURE_AI_AUTH_KEY>') { ENV.fetch('AZURE_AI_AUTH_KEY', nil) }
  config.filter_sensitive_data('<AWS_ACCESS_KEY_ID>') { ENV.fetch('AWS_ACCESS_KEY_ID', nil) }
  config.filter_sensitive_data('<AWS_REGION>') { 'us-west-2' }
  config.filter_sensitive_data('<AWS_SECRET_ACCESS_KEY>') { ENV.fetch('AWS_SECRET_ACCESS_KEY', nil) }
  config.filter_sensitive_data('<AWS_SESSION_TOKEN>') { ENV.fetch('AWS_SESSION_TOKEN', nil) }
  config.filter_sensitive_data('<COHERE_API_KEY>') { ENV.fetch('COHERE_API_KEY', nil) }
  config.filter_sensitive_data('<DEEPGRAM_API_KEY>') { ENV.fetch('DEEPGRAM_API_KEY', nil) }
  config.filter_sensitive_data('<DEEPSEEK_API_KEY>') { ENV.fetch('DEEPSEEK_API_KEY', nil) }
  config.filter_sensitive_data('<ELEVENLABS_API_KEY>') { ENV.fetch('ELEVENLABS_API_KEY', nil) }
  config.filter_sensitive_data('<GEMINI_API_KEY>') { ENV.fetch('GEMINI_API_KEY', nil) }
  config.filter_sensitive_data('<GOOGLE_CLOUD_LOCATION>') { ENV.fetch('GOOGLE_CLOUD_LOCATION', 'global') }
  config.filter_sensitive_data('<GOOGLE_CLOUD_PROJECT>') { ENV.fetch('GOOGLE_CLOUD_PROJECT', 'test-project') }
  config.filter_sensitive_data('<GPUSTACK_API_BASE>') { ENV.fetch('GPUSTACK_API_BASE', 'http://localhost:11444/v1') }
  config.filter_sensitive_data('<GPUSTACK_API_KEY>') { ENV.fetch('GPUSTACK_API_KEY', nil) }
  config.filter_sensitive_data('<HETZNER_API_KEY>') { ENV.fetch('HETZNER_API_KEY', nil) }
  config.filter_sensitive_data('<META_API_KEY>') { ENV.fetch('META_API_KEY', nil) }
  config.filter_sensitive_data('<MINIMAX_API_KEY>') { ENV.fetch('MINIMAX_API_KEY', nil) }
  config.filter_sensitive_data('<MISTRAL_API_KEY>') { ENV.fetch('MISTRAL_API_KEY', nil) }
  config.filter_sensitive_data('<OLLAMA_API_BASE>') { ENV.fetch('OLLAMA_API_BASE', 'http://localhost:11434/v1') }
  config.filter_sensitive_data('<OLLAMA_API_ORIGIN>') do
    URI.join(ENV.fetch('OLLAMA_API_BASE', 'http://localhost:11434/v1'), '/').to_s.delete_suffix('/')
  end
  config.filter_sensitive_data('<MOONSHOT_API_KEY>') { ENV.fetch('MOONSHOT_API_KEY', nil) }
  config.filter_sensitive_data('<OLLAMA_CLOUD_API_KEY>') { ENV.fetch('OLLAMA_CLOUD_API_KEY', nil) }
  config.filter_sensitive_data('<OPENAI_API_KEY>') { ENV.fetch('OPENAI_API_KEY', nil) }
  config.filter_sensitive_data('<OPENROUTER_API_KEY>') { ENV.fetch('OPENROUTER_API_KEY', nil) }
  config.filter_sensitive_data('<PERPLEXITY_API_KEY>') { ENV.fetch('PERPLEXITY_API_KEY', nil) }
  config.filter_sensitive_data('<QWENCLOUD_API_KEY>') { ENV.fetch('QWENCLOUD_API_KEY', nil) }
  config.filter_sensitive_data('<TYPESAFE_API_KEY>') { ENV.fetch('TYPESAFE_API_KEY', nil) }
  config.filter_sensitive_data('<XAI_API_KEY>') { ENV.fetch('XAI_API_KEY', nil) }
  config.filter_sensitive_data('<XAI_MANAGEMENT_API_KEY>') { ENV.fetch('XAI_MANAGEMENT_API_KEY', nil) }
  config.filter_sensitive_data('<ZAI_API_KEY>') { ENV.fetch('ZAI_API_KEY', nil) }

  # Filter Google OAuth tokens and credentials
  config.filter_sensitive_data('<GOOGLE_REFRESH_TOKEN>') do |interaction|
    interaction.request.body[/refresh_token=([^&]+)/, 1] if interaction.request.body&.include?('refresh_token')
  end

  config.filter_sensitive_data('<GOOGLE_CLIENT_ID>') do |interaction|
    interaction.request.body[/client_id=([^&]+)/, 1] if interaction.request.body&.include?('client_id')
  end

  config.filter_sensitive_data('<GOOGLE_CLIENT_SECRET>') do |interaction|
    interaction.request.body[/client_secret=([^&]+)/, 1] if interaction.request.body&.include?('client_secret')
  end

  config.filter_sensitive_data('<GOOGLE_ACCESS_TOKEN>') do |interaction|
    if interaction.response.body&.include?('"access_token"')
      begin
        JSON.parse(interaction.response.body)['access_token']
      rescue JSON::ParserError
        nil
      end
    end
  end

  config.filter_sensitive_data('<GOOGLE_ID_TOKEN>') do |interaction|
    if interaction.response.body&.include?('"id_token"')
      begin
        JSON.parse(interaction.response.body)['id_token']
      rescue JSON::ParserError
        nil
      end
    end
  end

  # Filter Bearer tokens in Authorization headers for Vertex AI
  config.filter_sensitive_data('Bearer <GOOGLE_BEARER_TOKEN>') do |interaction|
    auth_header = interaction.request.headers['Authorization']&.first
    auth_header if auth_header&.start_with?('Bearer ya29.')
  end

  config.filter_sensitive_data('<OPENAI_ORGANIZATION>') do |interaction|
    interaction.response.headers['Openai-Organization']&.first
  end
  config.filter_sensitive_data('<OPENAI_PROJECT>') do |interaction|
    interaction.response.headers['Openai-Project']&.first
  end
  config.filter_sensitive_data('<ANTHROPIC_ORGANIZATION_ID>') do |interaction|
    interaction.response.headers['Anthropic-Organization-Id']&.first
  end
  config.filter_sensitive_data('<ANTHROPIC_WORKSPACE_ID>') do |interaction|
    interaction.response.headers['Anthropic-Workspace-Id']&.first
  end
  { 'Msh-Uid' => '<MOONSHOT_USER_ID>', 'Msh-Gid' => '<MOONSHOT_GROUP_ID>', 'Msh-Org-Id' => '<MOONSHOT_ORGANIZATION_ID>',
    'Msh-Project-Id' => '<MOONSHOT_PROJECT_ID>' }.each do |header, placeholder|
    config.filter_sensitive_data(placeholder) { |interaction| interaction.response.headers[header]&.first }
  end
  config.filter_sensitive_data('<DEEPGRAM_PROJECT_ID>') do |interaction|
    interaction.response.headers['Dg-Project-Id']&.first
  end

  # Filter large strings used to test "context length exceeded" error handling
  config.filter_sensitive_data('<MASSIVE_TEXT>') { 'a' * 1_000_000 }

  # Filter cookies
  config.before_record do |interaction|
    RealtimeCredentials.filter_elevenlabs(interaction)
    SignedMediaUrls.filter(interaction)

    # Remove auth headers that may include provider secrets or signed credentials
    if interaction.request.headers['Authorization']
      interaction.request.headers['Authorization'] =
        interaction.request.headers['Authorization'].map do |value|
          case value
          when /\AAWS4-HMAC-SHA256 /i
            service = value[%r{/\d{8}/[^/]+/([^/]+)/aws4_request}, 1] || 'bedrock'
            "AWS4-HMAC-SHA256 Credential=<AWS_ACCESS_KEY_ID>/<DATE>/<AWS_REGION>/#{service}/aws4_request, " \
              'SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=<AWS_SIGV4_SIGNATURE>'
          when /\ABearer /i
            'Bearer <AUTH_TOKEN>'
          else
            value
          end
        end
    end

    # Remove security token header when present in signed Bedrock requests
    if interaction.request.headers['X-Amz-Security-Token']
      interaction.request.headers['X-Amz-Security-Token'] = ['<AWS_SESSION_TOKEN>']
    end

    # Normalize signature fragments that may still appear in encoded payloads
    if interaction.request.body
      interaction.request.body =
        interaction.request.body.gsub(/Signature=[0-9a-f]{64}/i, 'Signature=<AWS_SIGV4_SIGNATURE>')
    end

    # Google resource names embed the numeric project id
    if googleapis_host?(interaction.request.uri)
      project_number = %r{projects/\d+}
      interaction.request.uri = interaction.request.uri.gsub(project_number, 'projects/<GOOGLE_CLOUD_PROJECT>')
      [interaction.request, interaction.response].each do |message|
        next unless message.body&.valid_encoding?

        message.body = message.body.gsub(project_number, 'projects/<GOOGLE_CLOUD_PROJECT>')
      end
    end

    # Replace request-tracing headers in the headers only. Some providers reuse the
    # value as a resource ID in the body (xAI returns a job's ID as X-Request-Id),
    # and a global filter would overwrite that ID and break replay.
    { 'X-Request-Id' => '<X_REQUEST_ID>', 'Request-Id' => '<REQUEST_ID>', 'Cf-Ray' => '<CF_RAY>',
      'Proxy-Status' => '<PROXY_STATUS>' }.each do |header, placeholder|
      interaction.response.headers[header] = [placeholder] if interaction.response.headers[header]
    end

    if interaction.response.headers['Set-Cookie']
      interaction.response.headers['Set-Cookie'] = interaction.response.headers['Set-Cookie'].map { '<COOKIE>' }
    end
  end
end
