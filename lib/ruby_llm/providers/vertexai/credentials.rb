# frozen_string_literal: true

require 'digest'
require 'stringio'

module RubyLLM
  module Providers
    class VertexAI
      # Google credentials shared by every Vertex AI provider in the process.
      # googleauth keeps the access token on the credentials object and
      # refreshes it a minute before it expires, so sharing the object shares
      # the token. With a token timeout, token requests go through the
      # middleware and adapter of Faraday's default connection, as googleauth's
      # own would, with that timeout and its proxy. Faraday 1 drops a
      # builder's adapter when it duplicates a builder without middleware, so
      # the builder is shared, not duplicated. The connection is built for
      # each token fetch, so it takes the proxy the default connection would
      # use at that moment, from its settings or the environment.
      class Credentials # :nodoc:
        CACHE = Support::ProcessCache.new
        # These make googleauth call a URL of the JSON's choice, or run a command.
        REFUSED_SOURCE_KEYS = %w[executable url region_url imdsv2_session_token_url].freeze

        attr_reader :authorizer

        def self.for(config)
          json, kind = json_for(config)
          timeout = config.vertexai_token_timeout
          CACHE.fetch([kind, source(json), SCOPES, timeout]) { new(json, kind:, token_timeout: timeout) }
        end

        def self.json_for(config)
          key = config.vertexai_service_account_key
          credentials = config.vertexai_credentials
          if key && credentials
            raise ConfigurationError, 'Set only one of vertexai_service_account_key and vertexai_credentials'
          end

          credentials ? [credentials, :credentials] : [key, :service_account_key]
        end
        private_class_method :json_for

        def self.cache
          CACHE
        end

        def self.source(key)
          return Digest::SHA256.hexdigest(key) if key

          [:application_default, ENV.fetch('GOOGLE_APPLICATION_CREDENTIALS', nil)]
        end
        private_class_method :source

        def initialize(json, kind: :service_account_key, token_timeout: nil)
          @token_timeout = token_timeout
          @kind = kind
          @authorizer = build(json)
          @lock = Mutex.new
        end

        # One caller fetches an expiring token while the others wait for it.
        def headers
          @lock.synchronize { @authorizer.apply({}) }
        end

        private

        def build(json)
          authorizer = google_credentials(json)
          return authorizer unless @token_timeout && authorizer.respond_to?(:configure_connection)

          authorizer.configure_connection(connection_builder: method(:token_connection))
          authorizer
        end

        def token_connection
          default = Faraday.default_connection
          connection = Faraday.new(builder: default.builder, headers: default.headers, params: default.params,
                                   ssl: default.ssl, request: default.options.merge(timeout: @token_timeout))
          connection.proxy = default.proxy_for_request(@authorizer.token_credential_uri.to_s)
          connection
        end

        def google_credentials(json)
          require 'googleauth'
          return ::Google::Auth.get_application_default(SCOPES) unless json

          credentials_class(json).make_creds(json_key_io: StringIO.new(json), scope: SCOPES)
        rescue LoadError
          raise Error,
                'The googleauth gem ~> 1.15 is required for Vertex AI. Please add it to your Gemfile: gem "googleauth"'
        end

        def credentials_class(json)
          return ::Google::Auth::ServiceAccountCredentials if @kind == :service_account_key

          fields = json_fields(json)
          case fields['type']
          when 'service_account' then ::Google::Auth::ServiceAccountCredentials
          when 'authorized_user' then ::Google::Auth::UserRefreshCredentials
          when 'external_account' then external_account_class(fields)
          else
            raise ConfigurationError, "vertexai_credentials type #{fields['type'].inspect} is not supported. " \
                                      'Use service_account, authorized_user or external_account'
          end
        end

        def json_fields(json)
          fields = JSON.parse(json)
          return fields if fields.is_a?(Hash)

          raise ConfigurationError, 'vertexai_credentials must be a JSON object'
        rescue JSON::ParserError
          raise ConfigurationError, 'vertexai_credentials is not valid JSON'
        end

        # googleauth sends the subject token to token_url and the access token
        # to service_account_impersonation_url, so both must be Google APIs.
        def external_account_class(fields)
          source = fields['credential_source']
          refused = source.is_a?(Hash) ? REFUSED_SOURCE_KEYS & source.keys : []
          unless refused.empty?
            raise ConfigurationError, 'vertexai_credentials does not accept an external_account with ' \
                                      "credential_source #{refused.join(', ')}"
          end
          check_google_api_url('token_url', fields['token_url'])
          impersonation_url = fields['service_account_impersonation_url']
          check_google_api_url('service_account_impersonation_url', impersonation_url) if impersonation_url
          if @token_timeout
            raise ConfigurationError, 'vertexai_token_timeout does not apply to external_account credentials. ' \
                                      'Unset one of them'
          end

          ::Google::Auth::ExternalAccount::Credentials
        end

        def check_google_api_url(name, url)
          return if google_api_url?(url)

          raise ConfigurationError, "vertexai_credentials #{name} must be an https://*.googleapis.com URL"
        end

        def google_api_url?(url)
          uri = URI.parse(url.to_s)
          uri.is_a?(URI::HTTPS) && uri.userinfo.nil? && uri.port == 443 &&
            uri.host.to_s.downcase.end_with?('.googleapis.com')
        rescue URI::InvalidURIError
          false
        end
      end
    end
  end
end
