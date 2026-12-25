# frozen_string_literal: true

module StreamingErrorHelpers
  ERROR_HANDLING_CONFIGS = {
    anthropic: {
      url: 'https://api.anthropic.com/v1/messages',
      error_response: {
        type: 'error',
        error: {
          type: 'overloaded_error',
          message: 'Overloaded'
        }
      },
      chunk_status: 529,
      expected_error: RubyLLM::OverloadedError
    },
    openai: {
      url: 'https://api.openai.com/v1/responses',
      error_response: {
        error: {
          message: 'The server is temporarily overloaded. Please try again later.',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    gemini: {
      url: 'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse',
      error_response: {
        error: {
          code: 529,
          message: 'Service overloaded - please try again later',
          status: 'RESOURCE_EXHAUSTED'
        }
      },
      chunk_status: 529,
      expected_error: RubyLLM::OverloadedError
    },
    deepseek: {
      url: 'https://api.deepseek.com/chat/completions',
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    xai: {
      url: 'https://api.x.ai/v1/responses',
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    openrouter: {
      url: 'https://openrouter.ai/api/v1/chat/completions',
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    ollama: {
      url: lambda {
        base = RubyLLM.config.ollama_api_base.to_s
        "#{base.sub(%r{/+\z}, '')}/chat/completions"
      },
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    ollama_cloud: {
      url: lambda {
        base = RubyLLM::Providers::OllamaCloud.new(RubyLLM.config).api_base.to_s
        "#{base.sub(%r{/+\z}, '')}/chat/completions"
      },
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    hetzner: {
      url: lambda {
        base = RubyLLM::Providers::Hetzner.new(RubyLLM.config).api_base.to_s
        "#{base.sub(%r{/+\z}, '')}/chat/completions"
      },
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    meta: {
      url: 'https://api.meta.ai/v1/responses',
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    moonshot: {
      url: 'https://api.moonshot.ai/v1/chat/completions',
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    minimax: {
      url: 'https://api.minimax.io/anthropic/v1/messages',
      error_response: {
        type: 'error',
        error: {
          type: 'overloaded_error',
          message: 'Overloaded'
        }
      },
      chunk_status: 529,
      expected_error: RubyLLM::OverloadedError
    },
    qwencloud: {
      url: 'https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1/chat/completions',
      error_response: {
        error: {
          message: 'An internal error has occurred, please try again later',
          type: 'internal_error',
          param: nil,
          code: 'internal_error'
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    zai: {
      url: 'https://api.z.ai/api/paas/v4/chat/completions',
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    bedrock: {
      url: %r{\Ahttps://bedrock-runtime\.us-west-2\.amazonaws\.com/model/.+/converse-stream\z},
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error'
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    gpustack: {
      url: lambda {
        base = RubyLLM.config.gpustack_api_base.to_s
        "#{base.sub(%r{/+\z}, '')}/chat/completions"
      },
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    perplexity: {
      url: 'https://api.perplexity.ai/v1/agent',
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    cohere: {
      url: 'https://api.cohere.com/v2/chat',
      error_response: {
        id: '04b1d243-9671-4333-9dac-b6c746947671',
        message: 'Service overloaded - please try again later'
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    mistral: {
      url: 'https://api.mistral.ai/v1/chat/completions',
      error_response: {
        error: {
          message: 'Service overloaded - please try again later',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    },
    vertexai: {
      url: lambda {
        project_id = ENV.fetch('GOOGLE_CLOUD_PROJECT', 'test-project')
        "https://aiplatform.googleapis.com/v1beta1/projects/#{project_id}/locations/global/publishers/google/models/gemini-2.5-flash:streamGenerateContent?alt=sse"
      },
      error_response: {
        error: {
          code: 529,
          message: 'Service overloaded - please try again later',
          status: 'RESOURCE_EXHAUSTED'
        }
      },
      chunk_status: 529,
      expected_error: RubyLLM::OverloadedError
    },
    azure: {
      url: lambda {
        provider = RubyLLM::Providers::Azure.new(RubyLLM.config)
        base = provider.api_base.to_s.sub(/\?.*\z/, '').sub(%r{/+\z}, '')
        path = RubyLLM::Providers::Azure::ChatCompletions.new(provider).completion_url
        next path if path.start_with?('http')
        next base if path.empty?

        "#{base}/#{path}"
      },
      error_response: {
        error: {
          message: 'The server is temporarily overloaded. Please try again later.',
          type: 'server_error',
          param: nil,
          code: nil
        }
      },
      chunk_status: 500,
      expected_error: RubyLLM::ServerError
    }
  }.freeze

  def error_handling_supported?(provider)
    ERROR_HANDLING_CONFIGS.key?(provider)
  end

  def expected_error_for(provider)
    ERROR_HANDLING_CONFIGS[provider][:expected_error]
  end

  def stub_error_response(provider, type)
    config = ERROR_HANDLING_CONFIGS[provider]
    return unless config

    url = config[:url].respond_to?(:call) ? config[:url].call : config[:url]

    body = case type
           when :chunk
             "#{config[:error_response].to_json}\n\n"
           when :event
             "event: error\ndata: #{config[:error_response].to_json}\n\n"
           end

    status = type == :chunk ? config[:chunk_status] : 200

    stub_request(:post, url)
      .to_return(
        status: status,
        body: body,
        headers: { 'Content-Type' => 'text/event-stream' }
      )
  end
end
