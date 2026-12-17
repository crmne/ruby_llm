# frozen_string_literal: true

module RubyLLM
  class MCP
    class OAuth
      # An issuer registers a public client for a particular redirect URI.
      # Use a suitable cached registration before considering fresh grants.
      class Registration # :nodoc:
        GRANTS = %w[authorization_code refresh_token].freeze

        def initialize(server, redirect_uri, scope, name)
          @server = server
          @redirect_uri = redirect_uri
          @scope = scope
          @name = name
        end

        def matches?(client)
          return false unless client && client_id?(client)
          return false unless code_grant?(client.fetch('grant_types', ['authorization_code']))

          (@scope.to_s.split - client['scope'].to_s.split).empty?
        end

        def create
          endpoint = @server['registration_endpoint'] or raise Error, "#{@server['issuer']} does not register clients"
          grants = requested_grants
          response = yield endpoint, body(grants)
          raise Error, 'The registration response has no client_id' unless client_id?(response)

          granted = response.fetch('grant_types', grants)
          raise Error, 'The registration response has unusable grant_types' unless code_grant?(granted)

          response.slice('client_id', 'client_secret')
                  .merge('scope' => response.fetch('scope', @scope), 'grant_types' => granted).compact
        end

        private

        def body(grants)
          JSON.generate({
            client_name: @name, redirect_uris: [@redirect_uri], response_types: ['code'],
            grant_types: grants, token_endpoint_auth_method: 'none',
            application_type: HTTP.loopback?(@redirect_uri) ? 'native' : 'web', scope: @scope
          }.compact)
        end

        # Some issuers reject the entire registration for an unsupported
        # refresh grant. Keep requesting both when the grant list is absent.
        def requested_grants
          return GRANTS unless @server.key?('grant_types_supported')

          supported = @server['grant_types_supported']
          raise Error, 'The issuer has no usable grant_types_supported for sign-in' unless code_grant?(supported)

          GRANTS & supported
        end

        def client_id?(client)
          client['client_id'].is_a?(String) && !client['client_id'].strip.empty?
        end

        def code_grant?(types)
          types.is_a?(Array) && types.all?(String) && types.include?('authorization_code')
        end
      end
    end
  end
end
