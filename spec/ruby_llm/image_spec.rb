# frozen_string_literal: true

require 'spec_helper'
require 'tempfile'

def save_and_verify_image(image)
  temp_file = Tempfile.new(['image', '.png'])
  temp_path = temp_file.path
  temp_file.close

  begin
    saved_path = image.save(temp_path)
    expect(saved_path).to eq(temp_path)
    expect(File.exist?(temp_path)).to be(true)

    file_size = File.size(temp_path)
    expect(file_size).to be > 1000 # Any real image should be larger than 1KB
  ensure
    File.delete(temp_path)
  end
end

RSpec.describe RubyLLM::Image, :live do
  def image_path
    File.expand_path('../fixtures/ruby.png', __dir__)
  end

  def audio_path
    File.expand_path('../fixtures/ruby.wav', __dir__)
  end

  def prompt
    'turn the logo to green'
  end

  def model
    model_for(:openai, :image_count)
  end

  def invalid_content_type_url
    'https://rubyllm.com/assets/images/logotype.svg'
  end

  def missing_remote_image_url
    'https://rubyllm.com/some-asset-that-does-not-exist.png'
  end

  describe '#cost' do
    it 'returns a RubyLLM::Cost with the same shape as chat and message costs' do
      model_info = RubyLLM::Model.new(
        id: model,
        name: 'GPT Image 1',
        provider: 'openai',
        pricing: {
          text_tokens: {
            standard: {
              input_per_million: 5.0
            }
          },
          images: {
            standard: {
              input_per_million: 10.0,
              output_per_million: 40.0
            }
          }
        }
      )
      allow(RubyLLM.models).to receive(:find).and_call_original
      allow(RubyLLM.models).to receive(:find).with(model).and_return(model_info)

      image = described_class.new(
        model: model,
        usage: {
          'input_tokens' => 350,
          'input_tokens_details' => {
            'text_tokens' => 100,
            'image_tokens' => 250
          },
          'output_tokens' => 50
        }
      )

      expect(image.tokens.input).to eq(350)
      expect(image.tokens.output).to eq(50)
      expect(image.cost.input).to be_within(0.0000000001).of(0.003)
      expect(image.cost.output).to be_within(0.0000000001).of(0.002)
      expect(image.cost.total).to be_within(0.0000000001).of(0.005)
    end
  end

  describe 'basic functionality' do
    each_model(IMAGE_GENERATION_MODELS) do |provider, model, model_info|
      it "#{provider}/#{model} can paint images" do
        image = RubyLLM.paint('a siamese cat', model: model, provider: provider,
                                               **model_info.slice(:assume_model_exists))

        expect(image.mime_type).to include('image')
        expect(image.model).to eq(model)

        save_and_verify_image image
      end

      next unless model_info[:supports_size]

      it "#{provider}/#{model} supports custom sizes" do
        image = RubyLLM.paint('a siamese cat', size: '1792x1024', model: model, provider: provider,
                                               **model_info.slice(:assume_model_exists))

        expect(image.mime_type).to include('image')
        expect(image.model).to eq(model)

        save_and_verify_image image
      end
    end

    it "openai/#{model_for(:openai, :image_count)} paints several images in one request" do
      images = RubyLLM.paint('a siamese cat', model: model_for(:openai, :image_count), provider: :openai, count: 2)

      expect(images.length).to eq(2)
      expect(images.map(&:mime_type)).to all(include('image'))
      images.each { |image| save_and_verify_image image }
    end

    it 'validates model existence' do
      expect do
        RubyLLM.paint('a cat', model: 'invalid-model')
      end.to raise_error(RubyLLM::ModelNotFoundError)
    end

    it 'supports image edits with multiple images' do
      image = RubyLLM.paint(prompt, model: model, with: [image_path, image_path])

      expect(image.base64?).to be(true)
      expect(image.mime_type).to eq('image/png')
      expect(image.model).to eq(model)
      expect(image.tokens.input).to be > 0

      save_and_verify_image image
    end
  end

  describe 'edit functionality' do
    context 'with local files' do
      it 'supports image edits with a valid local PNG' do
        image = RubyLLM.paint(prompt, with: image_path, model: model)

        expect(image.base64?).to be(true)
        expect(image.data).to be_present
        expect(image.mime_type).to eq('image/png')
        expect(image.model).to eq(model)
        expect(image.tokens.input).to be > 0
        expect(image.to_blob.bytesize).to be_positive
      end

      it 'rejects edits with a non-png local file' do
        expect do
          RubyLLM.paint(prompt, with: audio_path, model: model)
        end.to raise_error(RubyLLM::UnsupportedAttachmentError, %r{Unsupported attachment type: audio/wav})
      end

      it 'customizes image output' do
        image = RubyLLM.paint(
          prompt,
          with: image_path,
          model: model,
          provider_options: { size: '1024x1024', quality: 'low' }
        )

        expect(image.base64?).to be(true)
        expect(image.data).to be_present
        expect(image.mime_type).to eq('image/png')
        expect(image.tokens.output).to be > 0
        expect(image.to_blob.bytesize).to be_positive
      end
    end

    context 'with openrouter reference images' do
      it "openrouter/#{model_for(:openrouter, :image)} edits images passed via with:" do
        image = RubyLLM.paint(prompt, with: image_path,
                                      model: model_for(:openrouter, :image), provider: :openrouter)

        expect(image.base64?).to be(true)
        expect(image.mime_type).to include('image')
        expect(image.tokens.reported_cost).to be_positive
        expect(image.cost.total).to eq(image.tokens.reported_cost)

        save_and_verify_image image
      end
    end

    context 'with remote URLs' do
      it 'rejects edits with a URL having invalid content type' do
        expect do
          RubyLLM.paint(prompt, with: invalid_content_type_url, model: model)
        end.to raise_error(RubyLLM::BadRequestError, /Invalid image data/)
      end

      it 'rejects edits with a URL that returns 404' do
        expect do
          RubyLLM.paint(prompt, with: missing_remote_image_url, model: model)
        end.to raise_error(RubyLLM::BadRequestError, /404/)
      end
    end

    context 'with flexible sizes' do
      it 'gpt-image-2 accepts a 16px-multiple size on edits' do
        image = RubyLLM.paint(
          prompt,
          with: image_path,
          model: model_for(:openai, :image_quality),
          size: '1536x864',
          provider_options: { quality: 'low' }
        )

        expect(image.base64?).to be(true)
        expect(image.mime_type).to eq('image/png')
        expect(image.model).to eq(model_for(:openai, :image_quality))
        expect(image.to_blob.bytesize).to be_positive
      end
    end

    context 'with xAI reference images' do
      it "xai/#{model_for(:xai, :image_quality)} supports image edits with reference images" do
        image = RubyLLM.paint(prompt, model: model_for(:xai, :image_quality), provider: :xai,
                                      with: [image_path, image_path])

        expect(image.url).to be_present
        expect(image.mime_type).to include('image')
        expect(image.model).to eq(model_for(:xai, :image_quality))

        save_and_verify_image image
      end

      it "xai/#{model_for(:xai, :image_quality)} rejects masks" do
        expect do
          RubyLLM.paint(prompt, model: model_for(:xai, :image_quality), provider: :xai,
                                with: image_path, mask: image_path)
        end.to raise_error(RubyLLM::Error, /mask/)
      end
    end
  end

  describe '#to_blob', live: false do
    it 'follows redirects to the image' do
      stub_request(:get, 'https://example.com/owl.png')
        .to_return(status: 302, body: 'Moved', headers: { 'Location' => 'https://cdn.example.com/owl.png' })
      stub_request(:get, 'https://cdn.example.com/owl.png').to_return(body: 'png bytes')

      expect(described_class.new(url: 'https://example.com/owl.png').to_blob).to eq('png bytes')
    end
  end

  describe 'blocked generations', live: false do
    it 'records the tokens Gemini billed when it returns no image' do
      model = model_for(:gemini, :image)
      instrumenter = CaptureInstrumenter.new
      context = RubyLLM.context do |config|
        config.gemini_api_key = 'test'
        config.instrumenter = instrumenter
      end
      stub_request(:post, "https://generativelanguage.googleapis.com/v1beta/models/#{model}:generateContent")
        .to_return(headers: { 'Content-Type' => 'application/json' }, body: {
          candidates: [{ finishReason: 'IMAGE_SAFETY', content: { parts: [{ text: 'I cannot draw that.' }] } }],
          usageMetadata: { promptTokenCount: 12, candidatesTokenCount: 6 }
        }.to_json)

      expect { described_class.paint('A paper boat', model:, provider: :gemini, context:) }
        .to raise_error(RubyLLM::ContentFilterError) { |error| expect(error.error_code).to eq('IMAGE_SAFETY') }

      usage = instrumenter.events.find { |name, _| name == 'usage.ruby_llm' }.last
      expect(usage).to include(operation: :image, status: :failed)
      expect(usage[:tokens].to_h).to eq(input_tokens: 12, output_tokens: 6)
    end

    it 'accounts for cached input and thinking without a Gemini image or modality breakdown', :aggregate_failures do
      model = model_for(:gemini, :image)
      instrumenter = CaptureInstrumenter.new
      rates = { input_per_million: 1.5, output_per_million: 7.5, cache_read_input_per_million: 0.375 }
      RubyLLM.config.price model, provider: :gemini, text_tokens: { standard: rates },
                                  images: { standard: { output_per_million: 30.0 } }
      context = RubyLLM.context do |config|
        config.gemini_api_key = 'test'
        config.instrumenter = instrumenter
      end
      stub_request(:post, "https://generativelanguage.googleapis.com/v1beta/models/#{model}:generateContent")
        .to_return(headers: { 'Content-Type' => 'application/json' }, body: {
          candidates: [{ finishReason: 'IMAGE_SAFETY', content: { parts: [] } }],
          usageMetadata: { promptTokenCount: 100, cachedContentTokenCount: 40, thoughtsTokenCount: 200 }
        }.to_json)

      expect { described_class.paint('A paper boat', model:, provider: :gemini, context:) }
        .to raise_error(RubyLLM::ContentFilterError)

      usage = instrumenter.events.find { |name, _| name == 'usage.ruby_llm' }.last
      expect(usage[:tokens].to_h).to eq(input_tokens: 60, cache_read_tokens: 40, output_tokens: 200)
      expect(usage[:cost].cache_read).to be_within(1e-12).of(0.000015)
      expect(usage[:cost].output).to be_within(1e-12).of(0.0015)
    end

    it 'prices text Gemini billed without an image at the text output rate' do
      model = model_for(:gemini, :image)
      instrumenter = CaptureInstrumenter.new
      RubyLLM.config.price model, provider: :gemini,
                                  text_tokens: { standard: { input_per_million: 1.5, output_per_million: 7.5 } },
                                  images: { standard: { output_per_million: 30.0 } }
      context = RubyLLM.context do |config|
        config.gemini_api_key = 'test'
        config.instrumenter = instrumenter
      end
      stub_request(:post, "https://generativelanguage.googleapis.com/v1beta/models/#{model}:generateContent")
        .to_return(headers: { 'Content-Type' => 'application/json' }, body: {
          candidates: [{ finishReason: 'IMAGE_SAFETY', content: { parts: [{ text: 'I cannot draw that.' }] } }],
          usageMetadata: {
            promptTokenCount: 12,
            candidatesTokenCount: 6,
            candidatesTokensDetails: [{ modality: 'TEXT', tokenCount: 6 }]
          }
        }.to_json)

      expect { described_class.paint('A paper boat', model:, provider: :gemini, context:) }
        .to raise_error(RubyLLM::ContentFilterError)

      usage = instrumenter.events.find { |name, _| name == 'usage.ruby_llm' }.last
      expect(usage[:cost].output).to be_within(1e-12).of(0.000045)
    end
  end
end
