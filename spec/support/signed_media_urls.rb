# frozen_string_literal: true

module SignedMediaUrls
  AZURE_BLOB_URL = %r{https?://[a-z0-9.-]+\.blob\.core\.windows\.net/[^\s"'<>\\]+}i
  MINIMAX_CDN_URL = %r{https?://[a-z0-9.-]+\.minimax\.io/[^\s"'<>\\]+}i

  def self.sanitize(value)
    value.gsub(Regexp.union(AZURE_BLOB_URL, MINIMAX_CDN_URL)) do |url|
      url.gsub(/([?&](?:sig|auth_key)=)[^&]*/i, '\1FILTERED_SIGNATURE')
    end
  end

  def self.filter(interaction)
    interaction.request.uri = sanitize(interaction.request.uri)
    [interaction.request, interaction.response].each do |message|
      message.body = sanitize(message.body) if message.body&.valid_encoding?
      message.headers.each do |key, values|
        message.headers[key] = values.map { |value| sanitize(value) } if key.casecmp?('location')
      end
    end
  end
end
