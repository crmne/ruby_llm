# frozen_string_literal: true

RSpec.shared_context 'with UI streams' do
  include RubyLLM::TestHelper

  around do |example|
    key = RubyLLM.config.anthropic_api_key
    RubyLLM.config.anthropic_api_key = 'test-key'
    example.run
  ensure
    RubyLLM.config.anthropic_api_key = key
  end

  def read_stream(stream, history: nil)
    body = +''
    stream.each { |text| body << text }
    record_ui_stream(body, history)
    body
  end

  def events(body)
    body.split("\n\n").map { |frame| frame.delete_prefix('data: ') }.reject { |data| data == '[DONE]' }
        .map { |data| JSON.parse(data) }
  end

  def record_ui_stream(body, history)
    directory = ENV.fetch('RUBYLLM_UI_STREAM_SAMPLES', nil)
    return unless directory

    sample = { format: format_name, stream: body, messages: history }.compact
    File.write(File.join(directory, "#{SecureRandom.hex(8)}.json"), JSON.generate(sample))
  end
end
