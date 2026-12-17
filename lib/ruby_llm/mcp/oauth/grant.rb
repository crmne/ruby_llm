# frozen_string_literal: true

require 'digest'
require 'json'

module RubyLLM
  class MCP
    class OAuth
      # Compare snapshots from the credential store. A refresh can change
      # the access token without changing the sign-in that owns a session.
      module Grant # :nodoc:
        REFRESH_EARLY = 60

        module_function

        # Older callback writers can keep fields they don't recognize while
        # replacing the tokens. Trust the stored ID only for the tokens that
        # were saved with it. For older credentials the first refresh carries
        # forward the fingerprint, so concurrent refreshes still converge.
        def id(data)
          current = fingerprint(data)
          data['grant_fingerprint'] == current ? data.fetch('grant_id', current) : current
        end

        def fingerprint(data)
          fields = data.values_at('issuer', 'client_id', 'access_token', 'refresh_token')
          Digest::SHA256.hexdigest(JSON.generate(fields))
        end

        def unexpired?(data)
          !data['expires_at'] || data['expires_at'] > Time.now.to_i
        end

        def expiring?(data)
          data['expires_at'] && data['expires_at'] - REFRESH_EARLY < Time.now.to_i
        end

        def token_id(data)
          [id(data), Digest::SHA256.hexdigest(data.fetch('access_token'))]
        end

        def check(data, rejected)
          return data unless rejected && data&.key?('access_token') && token_id(data) == rejected

          data.merge('expires_at' => 0)
        end

        def rejected?(challenge)
          return false unless challenge.is_a?(Hash)

          %w[bearer dpop].any? { |scheme| challenge.dig(scheme, :error) == 'invalid_token' }
        end
      end
    end
  end
end
