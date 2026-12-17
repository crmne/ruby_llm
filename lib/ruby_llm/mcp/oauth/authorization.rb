# frozen_string_literal: true

module RubyLLM
  class MCP
    class OAuth
      # One RPC, including nonce challenges and stream reconnects. A proof
      # is signed for each send. Only a refresh of the grant we actually
      # sent can replace it, even when that send was anonymous.
      class Authorization # :nodoc:
        def initialize(oauth, grant, url, proofs)
          @oauth = oauth
          @grant = grant
          @url = url
          @proofs = proofs
        end

        def headers(verb)
          return {} unless @grant

          token = @grant['access_token']
          return { 'Authorization' => "Bearer #{token}" } unless @grant['token_type'] == 'DPoP'

          proof = @proofs.sign(@grant['dpop_key'], @url, token:, verb:)
          { 'Authorization' => "DPoP #{token}", 'DPoP' => proof }
        end

        def recover(challenge, nonce:, recovered:)
          @oauth.recover(challenge, nonce:, recovered:, used: @grant) { |updated| @grant = updated }
        end
      end
    end
  end
end
