# frozen_string_literal: true

module RubyLLM
  module Providers
    class Hetzner
      # Chat methods of the Hetzner Inference API integration
      module Chat
        module_function

        def render_role(role)
          role.to_s
        end

        # The API accepts cache fields and ignores them; it caches long
        # prompts by itself.
        def openai_prompt_caching?
          false
        end

        def apply_prompt_cache_params(_payload, caching)
          prompt_cache_options(caching) if caching
        end

        # Hetzner reports the prompt tokens it writes to its cache as
        # created_cache_tokens but bills them at the input price.
        def cache_write_tokens(usage)
          0 unless usage.empty?
        end

        def supported_attachment?(attachment)
          Protocols::ChatCompletions::Media.supported_attachment?(
            attachment, document_attachments: :none, audio_attachments: false
          )
        end

        def render_content(content, attachments = [])
          Protocols::ChatCompletions::Media.render_parts(content, attachments) do |attachment|
            if attachment.type == :image && !attachment.provider_file?
              render_inline_image(attachment)
            else
              Protocols::ChatCompletions::Media.render_attachment(
                attachment, document_attachments: :none, image_attachments: true, audio_attachments: false
              )
            end
          end
        end

        # Hetzner's servers can't fetch URLs, so remote images travel inline too.
        def render_inline_image(image)
          { type: 'image_url', image_url: { url: image.for_llm } }
        end
      end
    end
  end
end
