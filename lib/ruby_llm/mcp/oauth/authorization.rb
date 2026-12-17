# frozen_string_literal: true

module RubyLLM
  class MCP
    class OAuth
      # One RPC, including nonce challenges and stream reconnects. A proof
      # is signed for each send. Only a refresh of the grant we actually
      # sent can replace it, even when that send was anonymous.
      class Authorization # :nodoc:
        attr_reader :grant_id

        def initialize(oauth, grant, url, proofs, grant_id, &connected)
          @connected = connected
          @grant_id = grant_id
          @oauth = oauth
          @grant = grant
          @url = url
          @proofs = proofs
        end

        def current?
          @connected.call && @oauth.sign_in_id == @grant_id
        end

        def headers(verb, cleanup: false)
          raise UnauthorizedError, 'MCP connection was disconnected' unless @connected.call
          return {} unless @grant&.key?('access_token')

          # A known grant that cannot be renewed must not silently become
          # an anonymous request or use a configured Authorization header.
          current = @oauth.for_request(@grant, cleanup:) or raise UnauthorizedError, 'MCP authorization expired'
          @grant = current
          token = current.fetch('access_token')
          return { 'Authorization' => "Bearer #{token}" } unless @grant['token_type'] == 'DPoP'

          proof = @proofs.sign(@grant['dpop_key'], @url, token:, verb:)
          { 'Authorization' => "DPoP #{token}", 'DPoP' => proof }
        end

        def recover(challenge, nonce:, recovered:)
          return unless @connected.call

          @oauth.recover(challenge, nonce:, recovered:, used: @grant) { |updated| @grant = updated }
        end
      end
    end
  end
end
