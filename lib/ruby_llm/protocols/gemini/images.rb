# frozen_string_literal: true

module RubyLLM
  module Protocols
    class Gemini
      # Image generation methods for the Gemini API implementation
      module Images
        IMAGE_SIZES = %w[512 512P 512PX 1K 2K 4K].freeze
        ASPECT_RATIO = /\A\d+:\d+\z/
        PIXEL_DIMENSIONS = /\A(\d+)\s*[x×]\s*(\d+)\z/i

        def images_url(**)
          id = model_id(@model)

          "models/#{id}:#{image_endpoint_action(id)}"
        end

        def render_image_payload(prompt, model:, size:, count: nil, with: nil, provider_options: {}, **)
          @model = model
          payload = if gemini_image_model?(model)
                      render_gemini_image_payload(prompt, with:, count:, size:)
                    else
                      render_imagen_payload(prompt, count:, size:)
                    end

          Support::Utils.deep_merge(payload, provider_options)
        end

        def parse_image_response(response, model:)
          parse_image_responses(response, model:).first
        end

        def parse_image_responses(response, model:)
          data = response.body
          return parse_gemini_image_responses(response, model:) if gemini_image_model?(model)

          parse_imagen_responses(data, model:)
        end

        private

        def validate_paint_inputs!(with:, mask:)
          if gemini_image_model?(@model)
            raise UnsupportedAttachmentError, 'image mask' if mask

            return
          end

          return if with.nil? && mask.nil?

          raise UnsupportedAttachmentError, 'image reference'
        end

        def render_imagen_payload(prompt, count: nil, size: nil)
          image_config = build_image_config(size) || {}
          raise ArgumentError, "Imagen takes an aspect ratio, got size #{size.inspect}" if image_config.key?(:imageSize)

          {
            instances: [
              {
                prompt: prompt
              }
            ],
            parameters: {
              sampleCount: count || 1
            }.merge(image_config)
          }
        end

        def render_gemini_image_payload(prompt, with:, count: nil, size: nil)
          generation_config = { responseModalities: %w[TEXT IMAGE] }
          generation_config[:candidateCount] = count if count && count > 1
          image_config = build_image_config(size)
          generation_config[:imageConfig] = image_config if image_config

          {
            contents: [
              {
                role: 'user',
                parts: Media.render_content(prompt, image_attachments(with))
              }
            ],
            generationConfig: generation_config
          }
        end

        # Gemini sizes an image by aspect ratio and resolution tier rather
        # than by pixel dimensions, so WxH becomes the ratio it reduces to.
        def build_image_config(size)
          value = size.to_s.strip
          return nil if value.empty?
          return { imageSize: value.upcase } if IMAGE_SIZES.include?(value.upcase)
          return { aspectRatio: value } if value.match?(ASPECT_RATIO)

          match = value.match(PIXEL_DIMENSIONS)
          raise ArgumentError, unsupported_size_message(size) unless match

          { aspectRatio: aspect_ratio(match[1].to_i, match[2].to_i) }
        end

        def aspect_ratio(width, height)
          raise ArgumentError, unsupported_size_message("#{width}x#{height}") unless width.positive? && height.positive?

          divisor = width.gcd(height)
          "#{width / divisor}:#{height / divisor}"
        end

        def unsupported_size_message(size)
          "Gemini cannot generate an image of size #{size.inspect}. Give pixel dimensions such as " \
            '"1024x1024", an aspect ratio such as "16:9", or a resolution ' \
            "such as #{IMAGE_SIZES.join(', ')}."
        end

        def parse_imagen_responses(data, model:)
          predictions = Array(data['predictions']).select { |prediction| prediction['bytesBase64Encoded'] }
          raise Error, 'Unexpected response format from Gemini image generation API' if predictions.empty?

          predictions.map do |image_data|
            Image.new(
              data: image_data['bytesBase64Encoded'],
              mime_type: image_data['mimeType'] || 'image/png',
              model: model
            )
          end
        end

        def parse_gemini_image_responses(response, model:)
          data = response.body
          parts = gemini_image_parts(data)
          raise_missing_image(response) if parts.empty?

          parts.map.with_index do |image_data, index|
            Image.new(
              data: image_data['data'],
              mime_type: image_data['mimeType'] || 'image/png',
              model: data['modelVersion'] || model,
              usage: index.zero? ? gemini_image_usage(data) : {}
            )
          end
        rescue NoMethodError, TypeError
          raise Error.new('Unexpected response format from Gemini image generation API', response:), cause: nil
        end

        def raise_missing_image(response)
          data = response.body
          usage = gemini_image_usage(data)
          @usage_tracker&.observe_tokens(
            Tokens.new(input: usage['input_tokens'], output: usage['output_tokens'],
                       cache_read: usage['cache_read_tokens']),
            output_details: usage['output_tokens_details'] || { 'text_tokens' => usage['output_tokens'] }
          )

          reasons = Array(data['candidates']).filter_map { |candidate| candidate['finishReason'] }
          block = image_block_reason(data, reasons)
          reason = block || reasons.first
          error = block ? ContentFilterError : Error
          text = gemini_image_text(data)
          message = missing_image_message(block, reason, text)
          raise error.new(message, response:, error_code: reason, provider_message: text,
                                   redact: @config&.redact_error_messages)
        end

        def missing_image_message(block, reason, text)
          return 'Unexpected response format from Gemini image generation API' unless reason || text

          message = block ? 'Gemini blocked image generation' : 'Gemini returned no image'
          Error::ERROR_CODE.match?(reason.to_s) ? "#{message} (#{reason})" : message
        end

        def image_block_reason(data, reasons)
          data.dig('promptFeedback', 'blockReason') ||
            reasons.find { |reason| normalize_finish_reason(reason) == :content_filter }
        end

        def gemini_image_text(data)
          texts = Array(data['candidates']).flat_map do |candidate|
            parts = candidate.dig('content', 'parts') || []
            parts.reject { |part| part['thought'] }.filter_map { |part| part['text'] }
          end
          text = texts.join
          text unless text.strip.empty?
        end

        def gemini_image_parts(data)
          Array(data['candidates']).flat_map do |candidate|
            parts = candidate.dig('content', 'parts') || []
            parts.reject { |part| part['thought'] }.filter_map { |part| part['inlineData'] }.select do |inline_data|
              image_mime_type?(inline_data['mimeType']) && inline_data['data']
            end
          end
        end

        def image_mime_type?(mime_type)
          mime_type.nil? || mime_type.start_with?('image/')
        end

        def gemini_image_usage(data)
          {
            'input_tokens' => input_tokens(data),
            'output_tokens' => calculate_output_tokens(data),
            'cache_read_tokens' => data.dig('usageMetadata', 'cachedContentTokenCount'),
            'output_tokens_details' => gemini_image_output_token_details(data)
          }.compact
        end

        def gemini_image_output_token_details(data)
          usage = data['usageMetadata'] || {}
          details = Array(usage['candidatesTokensDetails'])
          return if details.empty?

          counts = details.each_with_object(Hash.new(0)) do |detail, totals|
            totals[detail['modality']] += detail['tokenCount'].to_i
          end
          unclassified_text = usage['candidatesTokenCount'].to_i - counts.values.sum
          text_tokens = counts['TEXT'] + [unclassified_text, 0].max + usage['thoughtsTokenCount'].to_i

          { 'text_tokens' => text_tokens, 'image_tokens' => counts['IMAGE'] }
        end

        def image_attachments(sources)
          Attachment.wrap(sources, config: @config).each do |attachment|
            raise UnsupportedAttachmentError, attachment.mime_type unless attachment.image?
          end
        end

        def gemini_image_model?(model)
          id = model_id(model).downcase
          return true if id.start_with?('nano-banana', 'nanobanana', 'gemini-nano-banana')

          id.start_with?('gemini-') && id.include?('-image')
        end

        def image_endpoint_action(model)
          gemini_image_model?(model) ? 'generateContent' : 'predict'
        end

        def model_id(model)
          model.respond_to?(:id) ? model.id : model.to_s
        end
      end
    end
  end
end
