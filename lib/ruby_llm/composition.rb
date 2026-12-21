# frozen_string_literal: true

module RubyLLM
  # A Composition is music or a sound effect generated from a prompt.
  # RubyLLM.compose returns one. It holds the raw audio bytes along with the
  # model and format used, and any text the model wrote, such as lyrics.
  #
  #   song = RubyLLM.compose "An upbeat surf rock instrumental"
  #   song.save "surf.mp3"
  #
  class Composition
    include Support::Inspectable
    include Files::Saving
    include Accounting::Usage::Result
    include Accounting::Usage::ModelInfo

    # The raw audio bytes returned by the provider.
    attr_reader :data

    # The id of the model that generated the audio.
    attr_reader :model

    # The audio format name, such as <tt>"mp3"</tt> or <tt>"wav"</tt>.
    attr_reader :format

    # The MIME type of the audio, such as <tt>"audio/mpeg"</tt>.
    attr_reader :mime_type

    # The length in seconds the request asked for, or +nil+ when the model
    # chose it.
    attr_reader :duration

    # The text the model returned with the audio, such as lyrics or a
    # description of the piece, or +nil+ when it returned none.
    attr_reader :text

    def initialize(data:, model:, format: nil, mime_type: nil, duration: nil, text: nil, # :nodoc:
                   input_tokens: nil, output_tokens: nil)
      @data = data
      @model = model
      @format = (format || format_for(mime_type) || 'mp3').to_s
      @mime_type = mime_type || Speech::MIME_TYPES.fetch(@format, "audio/#{@format}")
      @duration = duration
      @text = text
      @input_tokens = input_tokens
      @output_tokens = output_tokens
    end

    # Generates music or a sound effect for +prompt+ and returns a
    # Composition holding the audio. Uses
    # <tt>config.default_composition_model</tt> unless +model:+ is given.
    #
    # +duration:+ asks for a length in seconds, on models that take one.
    # +format:+ picks the audio format, such as <tt>"mp3"</tt> or
    # <tt>"wav"</tt>. +with:+ passes reference images or audio on models
    # that accept them. +provider_options:+ takes options in the provider's
    # request vocabulary and merges them into the request as-is. Pass
    # +provider:+ and <tt>assume_model_exists: true</tt> to use a model that
    # is not in the registry. +owner:+ attributes the usage to a record,
    # such as a user, and wins over RubyLLM.with_owner.
    #
    #   song = RubyLLM.compose "A gentle lo-fi beat with soft piano"
    #   song.save "lofi.mp3"
    #   song.text # => "[Verse 1]\n..."
    #
    #   RubyLLM.compose "Thunder rolling over a valley",
    #                   model: "eleven_text_to_sound_v2", duration: 5
    #
    # Given a block, yields CompositionChunk objects as audio arrives and
    # still returns the complete Composition. Chunks contain consecutive
    # bytes of the recording and are not separate audio files.
    #
    #   File.open("theme.mp3", "wb") do |file|
    #     RubyLLM.compose("A heroic orchestral theme", model: "music_v1") { |chunk| file.write(chunk.data) }
    #   end
    #
    # Raises ArgumentError when the model's API has no way to carry
    # +duration:+ or +with:+, RubyLLM::Error when the selected protocol
    # cannot stream, or RubyLLM::ModelNotFoundError if +model:+ is not in
    # the registry.
    def self.compose(prompt,
                     model: nil,
                     provider: nil,
                     assume_model_exists: false,
                     duration: nil,
                     format: nil,
                     with: nil,
                     context: nil,
                     provider_options: {},
                     metadata: nil,
                     owner: nil,
                     &block)
      Accounting::Operation.new(
        'composition', model, default: :default_composition_model, category: :audio_tokens, provider:,
                              assume_model_exists:, context:, owner:,
                              details: lambda { |event, result|
                                event[:format] = result.format
                                event[:audio_bytes] = result.to_blob.bytesize
                              }
      ).run(prompt:, duration:, format:, provider_options:, metadata:, streaming: !block.nil?) do |instance, model|
        instance.compose(prompt, model:, duration:, format:, with:, provider_options:, &block)
      end
    end

    ##
    # :method: save
    # :call-seq:
    #   save(path)
    #
    # Writes the audio to +path+ in binary mode and returns +path+.
    #
    #   composition.save "theme.mp3"

    # Returns the raw audio bytes. Alias for #data.
    def to_blob
      data
    end

    # Returns provider-reported usage across every attempt, with the
    # requested #duration as its +audio_seconds+. Its fields are +nil+ when
    # the provider did not report any.
    def tokens
      return ruby_llm_usage_tokens unless ruby_llm_usage_entries.empty?

      Tokens.new(input: @input_tokens, output: @output_tokens, audio_seconds: duration)
    end

    # Returns the composition cost across every provider attempt.
    def cost
      return ruby_llm_usage_cost unless ruby_llm_usage_entries.empty?

      Cost.new(tokens:, model: model_info, category: :audio_tokens)
    end

    def inspect_attributes # :nodoc:
      { model: model, format: format, duration: duration, data: data && "#{data.bytesize} bytes" }
    end

    private

    def format_for(mime_type)
      return unless mime_type

      Speech::MIME_TYPES.key(mime_type) || mime_type.split('/').last.delete_prefix('x-')
    end
  end
end
