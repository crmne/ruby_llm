# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Protocols::Gemini::Images do
  let(:protocol) do
    Object.new.tap do |object|
      object.extend(RubyLLM::Protocols::Gemini::Chat)
      object.extend(described_class)
    end
  end

  let(:image_path) { File.expand_path('../../../fixtures/ruby.png', __dir__) }
  let(:audio_path) { File.expand_path('../../../fixtures/ruby.wav', __dir__) }

  describe '#render_image_payload' do
    it 'keeps Imagen models on the image API' do
      payload = protocol.render_image_payload('a cat', model: 'imagen-4.0-generate-001', size: nil)

      expect(protocol.images_url).to eq('models/imagen-4.0-generate-001:predict')
      expect(payload).to eq(
        instances: [{ prompt: 'a cat' }],
        parameters: { sampleCount: 1 }
      )
    end

    it 'uses generateContent for Gemini Nano Banana models' do
      payload = protocol.render_image_payload('a red ball', model: 'gemini-nano-banana-2.1', size: nil)

      expect(protocol.images_url).to eq('models/gemini-nano-banana-2.1:generateContent')
      expect(payload).to eq(
        contents: [{ role: 'user', parts: [{ text: 'a red ball' }] }],
        generationConfig: { responseModalities: %w[TEXT IMAGE] }
      )
    end

    it 'reads the image a Gemini Nano Banana model returns' do
      body = {
        'candidates' => [{
          'content' => {
            'parts' => [
              { 'text' => 'Here is an image of a red ball on a grassy field:', 'thoughtSignature' => 'c2ln' },
              { 'inlineData' => { 'mimeType' => 'image/jpeg', 'data' => 'aW1hZ2U=' }, 'thoughtSignature' => 'c2ln' }
            ],
            'role' => 'model'
          },
          'finishReason' => 'STOP',
          'index' => 0
        }],
        'usageMetadata' => {
          'promptTokenCount' => 4, 'candidatesTokenCount' => 1336, 'totalTokenCount' => 1786,
          'promptTokensDetails' => [{ 'modality' => 'TEXT', 'tokenCount' => 4 }],
          'candidatesTokensDetails' => [{ 'modality' => 'IMAGE', 'tokenCount' => 1120 }],
          'thoughtsTokenCount' => 446, 'serviceTier' => 'standard'
        },
        'modelVersion' => 'gemini-nano-banana-2.1',
        'responseId' => 'PPXtaoegD6y4vdIPg-rjsAg'
      }
      response = instance_double(Faraday::Response, body:)

      image = protocol.parse_image_response(response, model: 'gemini-nano-banana-2.1')

      expect(image.mime_type).to eq('image/jpeg')
      expect(image.model).to eq('gemini-nano-banana-2.1')
      expect(image.to_blob).to eq('image')
    end

    it 'turns size into the Imagen aspect ratio' do
      payload = protocol.render_image_payload('a cat', model: 'imagen-4.0-generate-001', size: '1536x864')

      expect(payload.dig(:parameters, :aspectRatio)).to eq('16:9')
    end

    it 'raises for a size Imagen has no field for' do
      expect { protocol.render_image_payload('a cat', model: 'imagen-4.0-generate-001', size: '2k') }
        .to raise_error(ArgumentError, /Imagen takes an aspect ratio/)
    end

    it 'asks Imagen for several samples in one request' do
      payload = protocol.render_image_payload('a cat', model: 'imagen-4.0-generate-001', size: '1024x1024', count: 4)

      expect(payload.dig(:parameters, :sampleCount)).to eq(4)
    end

    it 'asks Gemini image models for several candidates in one request' do
      payload = protocol.render_image_payload('a cat', model: 'gemini-2.5-flash-image', size: '1024x1024', count: 3)

      expect(payload.dig(:generationConfig, :candidateCount)).to eq(3)
    end

    it 'uses generateContent for Gemini image models' do
      payload = protocol.render_image_payload('a cat', model: 'gemini-2.5-flash-image', size: nil)

      expect(protocol.images_url).to eq('models/gemini-2.5-flash-image:generateContent')
      expect(payload).to eq(
        contents: [
          {
            role: 'user',
            parts: [{ text: 'a cat' }]
          }
        ],
        generationConfig: {
          responseModalities: %w[TEXT IMAGE]
        }
      )
    end

    it 'reduces pixel dimensions to the aspect ratio Gemini takes' do
      {
        '1024x1024' => '1:1',
        '1536x1024' => '3:2',
        '1024x1536' => '2:3',
        '1920x1080' => '16:9'
      }.each do |size, ratio|
        payload = protocol.render_image_payload('a cat', model: 'gemini-2.5-flash-image', size: size)

        expect(payload.dig(:generationConfig, :imageConfig)).to eq(aspectRatio: ratio)
      end
    end

    it 'passes an aspect ratio or a resolution through untouched' do
      payload = protocol.render_image_payload('a cat', model: 'gemini-3-pro-image', size: '21:9')
      expect(payload.dig(:generationConfig, :imageConfig)).to eq(aspectRatio: '21:9')

      payload = protocol.render_image_payload('a cat', model: 'gemini-3-pro-image', size: '2k')
      expect(payload.dig(:generationConfig, :imageConfig)).to eq(imageSize: '2K')
    end

    it 'refuses a size it cannot express instead of dropping it' do
      expect do
        protocol.render_image_payload('a cat', model: 'gemini-2.5-flash-image', size: 'large')
      end.to raise_error(ArgumentError, /Gemini cannot generate an image of size "large"/)
    end

    it 'sends no image config when the caller chose no size' do
      payload = protocol.render_image_payload('a cat', model: 'gemini-2.5-flash-image', size: nil)

      expect(payload[:generationConfig]).not_to have_key(:imageConfig)
    end

    it 'uses generateContent for Nano Banana aliases' do
      protocol.render_image_payload('a cat', model: 'nano-banana-pro', size: '1024x1024')

      expect(protocol.images_url).to eq('models/nano-banana-pro:generateContent')
    end

    it 'lets provider_options express Gemini-specific output options' do
      payload = protocol.render_image_payload(
        'a cat',
        model: 'gemini-2.5-flash-image',
        size: '1024x1024',
        provider_options: {
          generationConfig: {
            responseModalities: ['IMAGE'],
            candidateCount: 1,
            imageConfig: { aspectRatio: '16:9', imageSize: '4K' }
          }
        }
      )

      expect(payload[:generationConfig]).to eq(
        responseModalities: ['IMAGE'],
        candidateCount: 1,
        imageConfig: { aspectRatio: '16:9', imageSize: '4K' }
      )
    end

    it 'formats image references for Gemini image models' do
      payload = protocol.render_image_payload('edit this', model: 'gemini-2.5-flash-image', size: '1024x1024',
                                                           with: image_path)
      image_part = payload.dig(:contents, 0, :parts, 1)

      expect(image_part.dig(:inline_data, :mime_type)).to eq('image/png')
      expect(image_part.dig(:inline_data, :data)).to be_present
    end

    it 'rejects non-image references for Gemini image models' do
      expect do
        protocol.render_image_payload('edit this', model: 'gemini-2.5-flash-image', size: '1024x1024',
                                                   with: audio_path)
      end.to raise_error(RubyLLM::UnsupportedAttachmentError, %r{Unsupported attachment type: audio/wav})
    end
  end

  describe '#parse_image_response' do
    it 'parses Imagen image API responses' do
      response = double(
        body: {
          'predictions' => [
            {
              'bytesBase64Encoded' => 'base64-image',
              'mimeType' => 'image/jpeg'
            }
          ]
        }
      )

      image = protocol.parse_image_response(response, model: 'imagen-4.0-generate-001')

      expect(image.data).to eq('base64-image')
      expect(image.mime_type).to eq('image/jpeg')
      expect(image.model).to eq('imagen-4.0-generate-001')
    end

    it 'parses Gemini generateContent image responses' do
      response = double(
        body: {
          'modelVersion' => 'gemini-2.5-flash-image-preview',
          'candidates' => [
            {
              'content' => {
                'parts' => [
                  { 'text' => 'Here is an image.' },
                  {
                    'inlineData' => {
                      'mimeType' => 'image/png',
                      'data' => 'base64-image'
                    }
                  }
                ]
              }
            }
          ],
          'usageMetadata' => {
            'promptTokenCount' => 10,
            'cachedContentTokenCount' => 3,
            'candidatesTokenCount' => 7,
            'thoughtsTokenCount' => 2,
            'candidatesTokensDetails' => [
              { 'modality' => 'TEXT', 'tokenCount' => 2 },
              { 'modality' => 'IMAGE', 'tokenCount' => 5 }
            ]
          }
        }
      )

      image = protocol.parse_image_response(response, model: 'gemini-2.5-flash-image')

      expect(image.data).to eq('base64-image')
      expect(image.mime_type).to eq('image/png')
      expect(image.model).to eq('gemini-2.5-flash-image-preview')
      expect(image.tokens.input).to eq(7)
      expect(image.tokens.output).to eq(9)
      expect(image.tokens.cache_read).to eq(3)

      image.model_info = RubyLLM::Model.new(
        id: 'gemini-2.5-flash-image', name: 'Nano Banana', provider: 'gemini',
        pricing: {
          text_tokens: { standard: { output_per_million: 7.5 } },
          images: { standard: { output_per_million: 30.0 } }
        }
      )
      expect(image.cost.output).to be_within(0.0000000001).of(0.00018)
    end

    it 'returns every Imagen sample the request generated' do
      response = double(
        body: {
          'predictions' => [
            { 'bytesBase64Encoded' => 'first-image' },
            { 'bytesBase64Encoded' => 'second-image' }
          ]
        }
      )

      images = protocol.parse_image_responses(response, model: 'imagen-4.0-generate-001')

      expect(images.map(&:data)).to eq(%w[first-image second-image])
    end

    it 'raises when Gemini generateContent returns no image' do
      response = double(
        body: {
          'candidates' => [
            {
              'content' => {
                'parts' => [{ 'text' => 'No image here.' }]
              }
            }
          ]
        }
      )

      expect { protocol.parse_image_response(response, model: 'gemini-2.5-flash-image') }
        .to raise_error(RubyLLM::Error, 'Gemini returned no image: No image here.') do |error|
        expect(error.response).to equal(response)
        expect(error.provider_message).to eq('No image here.')
      end
    end

    it 'reports cached input and thinking as text when it returns no image or modality breakdown' do
      tracker = instance_double(RubyLLM::Accounting::Usage::Tracker, observe_tokens: nil)
      protocol.instance_variable_set(:@usage_tracker, tracker)
      response = double(
        body: {
          'candidates' => [{ 'finishReason' => 'IMAGE_SAFETY', 'content' => { 'parts' => [] } }],
          'usageMetadata' => { 'promptTokenCount' => 100, 'cachedContentTokenCount' => 40, 'thoughtsTokenCount' => 200 }
        }
      )

      expect { protocol.parse_image_response(response, model: 'gemini-2.5-flash-image') }
        .to raise_error(RubyLLM::ContentFilterError)
      expect(tracker).to have_received(:observe_tokens).with(
        have_attributes(input: 60, cache_read: 40, output: 200),
        output_details: { 'text_tokens' => 200 }
      )
    end

    it 'treats blank text as a missing explanation' do
      parts = [{ 'text' => '' }, { 'text' => ' ' }]
      response = double(body: { 'candidates' => [{ 'content' => { 'parts' => parts } }] })

      expect { protocol.parse_image_response(response, model: 'gemini-2.5-flash-image') }
        .to raise_error(RubyLLM::Error, /Unexpected response format/) do |error|
        expect(error.provider_message).to be_nil
      end
    end

    it 'keeps text and thoughts out of redacted exceptions' do
      RubyLLM.config.redact_error_messages = true
      parts = [{ 'thought' => true, 'text' => 'internal' }, { 'text' => 'private' }]
      response = double(body: { 'candidates' => [{ 'finishReason' => 'STOP', 'content' => { 'parts' => parts } }] })

      expect { protocol.parse_image_response(response, model: 'gemini-2.5-flash-image') }
        .to raise_error(RubyLLM::Error, 'Gemini returned no image (STOP)') do |error|
        expect(error.provider_message).to eq('private')
        expect(error.error_code).to eq('STOP')
      end
    end

    it 'reports a blocked prompt even without candidates' do
      response = double(body: { 'promptFeedback' => { 'blockReason' => 'SAFETY' } })

      expect { protocol.parse_image_response(response, model: 'gemini-2.5-flash-image') }
        .to raise_error(RubyLLM::ContentFilterError) do |error|
        expect(error.response).to equal(response)
        expect(error.error_code).to eq('SAFETY')
      end
    end

    it 'reports a safety block on a later candidate' do
      response = double(body: { 'candidates' => [{ 'finishReason' => 'STOP' }, { 'finishReason' => 'SAFETY' }] })

      expect { protocol.parse_image_response(response, model: 'gemini-2.5-flash-image') }
        .to raise_error(RubyLLM::ContentFilterError, 'Gemini blocked image generation (SAFETY)') do |error|
        expect(error.error_code).to eq('SAFETY')
      end
    end

    it 'reports the finish reason when the model runs out of tokens' do
      response = double(body: { 'candidates' => [{ 'finishReason' => 'MAX_TOKENS' }] })

      expect { protocol.parse_image_response(response, model: 'gemini-2.5-flash-image') }
        .to raise_error(RubyLLM::Error, 'Gemini returned no image (MAX_TOKENS)')
    end

    it 'keeps the response when feedback or candidates have the wrong shape' do
      [{ 'promptFeedback' => 'bad' }, { 'candidates' => [nil] }].each do |body|
        response = double(body:)

        expect { protocol.parse_image_response(response, model: 'gemini-2.5-flash-image') }
          .to raise_error(RubyLLM::Error, /Unexpected response format/) do |error|
          expect(error.response).to equal(response)
          expect(error.cause).to be_nil
        end
      end
    end

    it 'identifies a malformed response without treating it as a safety block' do
      response = double(body: {})

      expect { protocol.parse_image_response(response, model: 'gemini-2.5-flash-image') }
        .to raise_error(RubyLLM::Error, 'Unexpected response format from Gemini image generation API') do |error|
        expect(error).to be_instance_of(RubyLLM::Error)
        expect(error.response).to equal(response)
      end
    end
  end

  describe '#validate_paint_inputs!' do
    it 'rejects masks for Gemini image models' do
      protocol.instance_variable_set(:@model, 'gemini-2.5-flash-image')

      expect do
        protocol.send(:validate_paint_inputs!, with: image_path, mask: image_path)
      end.to raise_error(RubyLLM::UnsupportedAttachmentError, /Unsupported attachment type: image mask/)
    end
  end

  describe RubyLLM::Providers::VertexAI::Gemini do
    let(:vertex_provider) { double }
    let(:vertex_protocol) do
      described_class.allocate.tap do |object|
        object.instance_variable_set(:@provider, vertex_provider)
      end
    end

    it 'uses Vertex model paths for Gemini image models' do
      vertex_protocol.instance_variable_set(:@model, 'gemini-3-pro-image')
      allow(vertex_provider).to receive(:model_path).with('gemini-3-pro-image').and_return(
        'projects/test/locations/us/publishers/google/models/gemini-3-pro-image'
      )

      expect(vertex_protocol.images_url).to eq(
        'projects/test/locations/us/publishers/google/models/gemini-3-pro-image:generateContent'
      )
    end

    it 'uses Vertex model paths for Imagen models' do
      vertex_protocol.instance_variable_set(:@model, 'imagen-4.0-generate-001')
      allow(vertex_provider).to receive(:model_path).with('imagen-4.0-generate-001').and_return(
        'projects/test/locations/us/publishers/google/models/imagen-4.0-generate-001'
      )

      expect(vertex_protocol.images_url).to eq(
        'projects/test/locations/us/publishers/google/models/imagen-4.0-generate-001:predict'
      )
    end
  end

  describe '#gemini_image_output_token_details' do
    it 'counts response tokens without a text modality breakdown as text output' do
      details = protocol.send(
        :gemini_image_output_token_details,
        'usageMetadata' => {
          'candidatesTokenCount' => 7,
          'thoughtsTokenCount' => 2,
          'candidatesTokensDetails' => [{ 'modality' => 'IMAGE', 'tokenCount' => 5 }]
        }
      )

      expect(details).to eq('text_tokens' => 4, 'image_tokens' => 5)
    end
  end

  describe '#gemini_image_parts' do
    let(:image) { { 'inlineData' => { 'mimeType' => 'image/png', 'data' => 'one' } } }
    let(:second) { { 'inlineData' => { 'mimeType' => 'image/jpeg', 'data' => 'two' } } }

    def parts(*content)
      protocol.send(:gemini_image_parts, 'candidates' => [{ 'content' => { 'parts' => content } }]).pluck('data')
    end

    it 'keeps every image in a candidate, between its text' do
      expect(parts(image, { 'text' => 'and' }, second)).to eq(%w[one two])
    end

    it 'leaves out the draft images a model thinks with' do
      expect(parts(image.merge('thought' => true), second)).to eq(['two'])
    end

    it 'leaves out inline data that is no image' do
      expect(parts({ 'inlineData' => { 'mimeType' => 'audio/wav', 'data' => 'x' } }, image)).to eq(['one'])
    end
  end
end
