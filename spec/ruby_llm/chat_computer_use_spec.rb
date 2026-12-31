# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Chat, :live do
  describe 'computer use' do
    let(:driver) do
      Class.new do
        def initialize
          @state = :empty
        end

        def width = 800
        def height = 600
        def url = 'https://example.test/form'
        def saved? = @state == :saved

        def screenshot
          filename = case @state
                     when :empty, :focused then 'computer_form.png'
                     when :filled then 'computer_filled.png'
                     when :saved then 'computer_saved.png'
                     end
          RubyLLM::Attachment.new(File.expand_path("../fixtures/computer_use/#{filename}", __dir__))
        end

        def perform(action, **options)
          case [action, options]
          in [:click, { x: 200...600, y: 250...310, button: :left }]
            @state = :focused if @state == :empty
          in [:type, { text: 'Luna' }] if @state == :focused
            @state = :filled
          in [:keypress, { keys: [/\A(?:enter|return)\z/i] }] if @state == :filled
            @state = :saved
          in [:move | :wait, _]
            nil
          else
            raise ArgumentError, "Unexpected #{action} while the form is #{@state}: #{options.inspect}"
          end
          nil
        end
      end.new
    end

    each_model(COMPUTER_USE_MODELS) do |provider, model|
      it "#{provider}/#{model} saves a form and reads the confirmation number" do
        skip_without_cassette_or_key("#{provider.to_s.upcase}_API_KEY")

        chat = RubyLLM.chat(model:, provider:)
                      .with_tools(RubyLLM::Computer.new(driver))
                      .with_tool_options(rounds: 8)
        response = chat.ask('Click the pet name field, type Luna and press Enter to save. ' \
                            'Read the confirmation number from the resulting screen and return only that number.',
                            with: driver.screenshot)

        expect(driver).to be_saved
        expect(response.content.strip).to eq('4821')
      end
    end
  end
end
