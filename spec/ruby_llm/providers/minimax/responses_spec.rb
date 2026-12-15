# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Providers::MiniMax::Responses do
  include_context 'with configured RubyLLM'

  it 'reads a video and cites web sources on Responses', :live do
    chat = RubyLLM.chat(model: 'MiniMax-M4', provider: :minimax, assume_model_exists: true)
    clip = File.expand_path('../../../fixtures/ruby_clip.mp4', __dir__)
    message = chat.with_provider_tools(:web_search).ask(
      'Describe the clip. Search the web for the Ruby programming language and cite the official website.', with: clip
    )

    expect(message.content).not_to be_empty
    expect(message.web_sources).not_to be_empty
  end
end
