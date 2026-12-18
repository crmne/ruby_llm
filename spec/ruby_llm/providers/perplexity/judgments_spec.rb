# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::Perplexity::Judgments do
  include_context 'with configured RubyLLM'

  let(:model_id) { model_for(:perplexity, :judgment) }
  let(:decisions_url) { 'https://api.perplexity.ai/v1/decisions' }
  let(:fixtures) { File.expand_path('../../../fixtures', __dir__) }
  let(:protocol) do
    provider = RubyLLM::Providers::Perplexity.new(RubyLLM.config)
    RubyLLM::Providers::Perplexity::Decisions.new(provider, RubyLLM::Model.new(id: model_id, provider: 'perplexity'))
  end
  let(:question_objects) do
    { 'defect' => RubyLLM::Judge::Question.new(:defect, type: :probability, instructions: 'Defect?') }
  end

  def render(input, with: [], provider_options: {})
    protocol.send(:render_judgment_payload, input, questions: question_objects, model: model_id, with:,
                                                   provider_options:)
  end

  def documented_answer
    {
      model: 'pplx-decider-latest',
      answers: {
        defect: { type: 'noul', noul: 0.9424522889347015 },
        sentiment: {
          type: 'choice', choice: 'mixed', confidence: 0.9255246944002182,
          probabilities: { positive: 0.020649883775315993, mixed: 0.9503497962668123, negative: 0.02900031995787183 }
        },
        severity: {
          type: 'score', score: 1.7838686319784252, confidence: 0.7838686319784252,
          legend: { '0' => 'Cosmetic', '1' => 'Inconvenient', '2' => 'Product unusable' },
          probabilities: { '0' => 0.008423954913615923, '1' => 0.199283458194343, '2' => 0.7922925868920411 }
        }
      },
      usage: { input_tokens: 367, output_tokens: 3 }
    }
  end

  def json_response(body, status: 200)
    { status:, headers: { 'Content-Type' => 'application/json' }, body: body.to_json }
  end

  it 'routes judgments through Decisions and chats through the Agent API' do
    provider = RubyLLM::Providers::Perplexity.new(RubyLLM.config)

    expect(provider.resolve_protocol(nil, nil, operation: :judge).ancestors)
      .to include(RubyLLM::Providers::Perplexity::Decisions)
    expect(provider.resolve_protocol(nil, nil).ancestors).to include(RubyLLM::Protocols::Perplexity::Agent)
  end

  it 'answers all three question types from the documented Decisions response' do
    stub = stub_request(:post, decisions_url)
           .with(headers: { 'Authorization' => "Bearer #{RubyLLM.config.perplexity_api_key}" }, body: {
                   model: model_id,
                   state: 'The headphones sound great, but the battery stopped charging after two weeks.',
                   questions: {
                     defect: { type: 'noul', instructions: 'Does the review report a product defect?' },
                     sentiment: { type: 'choice', instructions: 'What is the overall sentiment of the review?',
                                  criteria: { positive: 'Mostly satisfied', mixed: 'Praise and complaints',
                                              negative: 'Mostly dissatisfied' } },
                     severity: { type: 'score', instructions: 'How severe is the reported problem?',
                                 criteria: ['Cosmetic', 'Inconvenient', 'Product unusable'] }
                   }
                 })
           .to_return(json_response(documented_answer))

    result = RubyLLM.judge(
      'The headphones sound great, but the battery stopped charging after two weeks.',
      model: model_id, provider: :perplexity, assume_model_exists: true,
      questions: {
        defect: { type: :probability, instructions: 'Does the review report a product defect?' },
        sentiment: { type: :choice, instructions: 'What is the overall sentiment of the review?',
                     options: { positive: 'Mostly satisfied', mixed: 'Praise and complaints',
                                negative: 'Mostly dissatisfied' } },
        severity: { type: :score, instructions: 'How severe is the reported problem?',
                    levels: ['Cosmetic', 'Inconvenient', 'Product unusable'] }
      }
    )

    expect(stub).to have_been_requested.once
    expect(result.defect.probability).to eq(0.9424522889347015)
    expect(result.sentiment.choice).to eq(:mixed)
    expect(result.sentiment.probabilities.keys).to eq(%i[positive mixed negative])
    expect(result.severity.score).to eq(1.7838686319784252)
    expect(result.severity.levels).to eq(['Cosmetic', 'Inconvenient', 'Product unusable'])
    expect(result.severity.probabilities[2]).to eq(0.7922925868920411)
    expect(result.model).to eq('pplx-decider-latest')
    expect(result.tokens.input).to eq(367)
    expect(result.tokens.output).to eq(3)
  end

  it 'judges through Decisions even when chat uses a configured protocol' do
    context = RubyLLM.context { |config| config.perplexity_protocol = :chat_completions }
    answer = { model: model_id, answers: { defect: { type: 'noul', noul: 0.94 } },
               usage: { input_tokens: 40, output_tokens: 1 } }
    stub = stub_request(:post, decisions_url).to_return(json_response(answer))

    result = context.judge('Broken after a week', model: model_id, provider: :perplexity,
                                                  assume_model_exists: true, questions: {
                                                    defect: { type: :probability, instructions: 'Defect?' }
                                                  })

    expect(result.defect.probability).to eq(0.94)
    expect(stub).to have_been_requested.once
  end

  it 'puts images in the state as data URL parts' do
    image = RubyLLM::Attachment.new(File.join(fixtures, 'ruby.png'))
    part = { type: 'image_url', image_url: { url: image.for_llm } }

    expect(image.for_llm).to start_with('data:image/png;base64,')
    expect(render('Which color is the square?', with: [image])[:state]).to eq(['Which color is the square?', part])
    expect(render(nil, with: [image])[:state]).to eq([part])
    expect(render({ title: 'Logo' }, with: [image])[:state]).to eq([{ title: 'Logo' }, part])
    expect(render('Help')[:state]).to eq('Help')
    expect(render('Help', provider_options: { mode: 'web_grounding' })[:mode]).to eq('web_grounding')
  end

  it 'inlines remote images, which Decisions accepts only as data URLs' do
    png = File.binread(File.join(fixtures, 'ruby.png'))
    stub_request(:get, 'https://example.com/ruby.png').to_return(body: png, headers: { 'Content-Type' => 'image/png' })

    state = render('Look', with: [RubyLLM::Attachment.new('https://example.com/ruby.png')])[:state]

    expect(state).to eq(
      ['Look', { type: 'image_url', image_url: { url: "data:image/png;base64,#{Base64.strict_encode64(png)}" } }]
    )
  end

  it 'rejects attachments other than images, and uploaded files' do
    pdf = RubyLLM::Attachment.new(File.join(fixtures, 'sample.pdf'))
    uploaded = RubyLLM::Attachment.new(
      RubyLLM::UploadedFile.new(id: 'file-123', filename: 'receipt.png', mime_type: 'image/png')
    )

    expect { render('Read', with: [pdf]) }.to raise_error(RubyLLM::UnsupportedAttachmentError, %r{application/pdf})
    expect { render('Read', with: [uploaded]) }.to raise_error(RubyLLM::UnsupportedAttachmentError, %r{image/png})
  end

  it 'reports normalized Perplexity errors' do
    stub_request(:post, decisions_url).to_return(json_response(
                                                   { error: { message: "Invalid model 'pplx-decidr-latest'.",
                                                              type: 'invalid_request_error', param: nil, code: nil } },
                                                   status: 400
                                                 ))

    expect do
      RubyLLM.judge('Help', model: 'pplx-decidr-latest', provider: :perplexity, assume_model_exists: true,
                            questions: { defect: { type: :probability, instructions: 'Defect?' } })
    end.to raise_error(RubyLLM::BadRequestError, "Invalid model 'pplx-decidr-latest'.")
  end

  context 'with the Decisions API', :live do
    before { skip_without_cassette_or_key('PERPLEXITY_API_KEY') }

    it 'judges all three question types through the compact DSL' do
      id = model_id
      triage = Class.new(RubyLLM::Judge) do
        model id, provider: :perplexity, assume_model_exists: true
        probability :urgent, 'Does the customer explicitly need action today?' do
          yes 'Explicitly asks for action today'
          no 'No deadline or a later deadline'
        end
        choice :department, 'Which team should handle this message?' do
          billing 'Payments and refunds'
          technical 'Bugs and integrations'
          other nil
        end
        score :frustration, 'How frustrated is the customer?',
              ['Calm and polite', 'Expresses frustration', 'Angry or hostile']
      end

      result = triage.judge do
        message 'I was charged twice. Please refund the duplicate charge today.'
      end

      expect(result[:urgent].probability).to be_between(0, 1)
      expect(result[:department].choice).to be_in(%i[billing technical other])
      expect(result[:department].probabilities.keys).to contain_exactly(:billing, :technical, :other)
      expect(result[:frustration].score).to be_between(0, 2)
      expect(result[:frustration].probabilities.keys).to eq([0, 1, 2])
      expect(result.tokens.input).to be_positive
      expect(result.model).to eq(model_id)
    end

    it 'judges an image without text input' do
      result = RubyLLM.judge(with: File.join(fixtures, 'ruby.png'), model: model_id, provider: :perplexity,
                             assume_model_exists: true, questions: {
                               logo: { type: :probability, instructions: 'Is this image a logo?' },
                               color: { type: :choice, instructions: 'What is the dominant color?',
                                        options: { red: nil, blue: nil, green: nil } }
                             })

      expect(result.logo.probability).to be_between(0, 1)
      expect(result.color.choice).to be_in(%i[red blue green])
      expect(result.tokens.input).to be_positive
    end
  end
end
