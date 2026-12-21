# frozen_string_literal: true

module RubyLLM
  # A Voice is a custom voice stored with a provider. Create one from a
  # recording of the speaker with ::create, then pass it to RubyLLM.speak
  # with +voice:+ the way you pass a built-in voice name.
  #
  #   voice = RubyLLM::Voice.create(name: "Narrator", sample: "narrator.wav",
  #                                 provider: :elevenlabs)
  #   RubyLLM.speak "Chapter one.", voice: voice, model: "eleven_multilingual_v2"
  #
  # Voice ids are provider-owned. Persist #provider alongside #id and pass
  # the id back as +voice:+, or to ::find and ::delete, later.
  class Voice
    include Support::Inspectable

    def inspect_attributes # :nodoc:
      { id: id, provider: provider, name: name }
    end

    # The provider-assigned voice identifier, which RubyLLM.speak accepts as
    # +voice:+.
    attr_reader :id

    # The slug of the provider that stores the voice.
    attr_reader :provider

    # The name the voice was created with.
    attr_reader :name

    # The Time the provider created the voice, when it reports one.
    attr_reader :created_at

    # The Time the provider will delete the voice, or +nil+ if it does not
    # expire.
    attr_reader :expires_at

    # The raw provider response data for the voice, as a Hash.
    attr_reader :metadata

    def initialize(id:, **attributes) # :nodoc:
      @id = id
      @provider_instance = attributes[:provider_instance]
      @provider = attributes[:provider] || @provider_instance.slug
      @name = attributes[:name]
      @created_at = attributes[:created_at]
      @expires_at = attributes[:expires_at]
      @metadata = attributes[:metadata] || {}
    end

    # Returns the voice id, so a Voice works wherever a voice name does.
    def to_s
      id.to_s
    end

    # Deletes the voice from the provider and returns +self+.
    def delete
      @provider_instance.delete_voice(id)
      self
    end

    # Creates a custom voice from +sample:+, a recording of the speaker,
    # and returns a Voice. +sample:+ and +consent:+ may be a path, a URL, an
    # IO object, or an Attachment. When +provider:+ is omitted, the provider
    # of <tt>config.default_speech_model</tt> is used.
    #
    #   RubyLLM::Voice.create(name: "Narrator", sample: "narrator.wav", provider: :mistral)
    #
    # Gemini and OpenAI require +consent:+, a recording of the same speaker
    # reading the provider's consent statement, and verify that it matches
    # the sample. OpenAI also needs +language:+, the language the consent
    # statement is read in. +language:+ is the speaker's language on xAI
    # and Mistral. Providers that cannot carry +consent:+ or +language:+
    # raise ArgumentError. +provider_options:+ carries the rest in the
    # provider's own vocabulary and is merged into the request as given.
    def self.create(name:, sample:, consent: nil, language: nil, provider: nil, context: nil, provider_options: {})
      provider_for(provider, context).create_voice(sample, name:, consent:, language:, provider_options:)
    end

    # Fetches the custom voice +id+ and returns a Voice. When +provider:+ is
    # omitted, the provider of <tt>config.default_speech_model</tt> is used.
    #
    #   voice = RubyLLM::Voice.find("c38kUX8pkfYO2kHyqfFy", provider: :elevenlabs)
    #
    def self.find(id, provider: nil, context: nil)
      provider_for(provider, context).find_voice(id)
    end

    # Returns the custom voices created on the provider account, as an Array
    # of Voice objects. Built-in voices are not included. When +provider:+ is
    # omitted, the provider of <tt>config.default_speech_model</tt> is used.
    #
    #   RubyLLM::Voice.all(provider: :xai).map(&:name)
    #
    def self.all(provider: nil, context: nil)
      provider_for(provider, context).list_voices
    end

    # Deletes the custom voice +id+ from the provider and returns +nil+.
    #
    #   RubyLLM::Voice.delete(user.voice_id, provider: :elevenlabs)
    #
    def self.delete(id, provider: nil, context: nil)
      provider_for(provider, context).delete_voice(id)
      nil
    end

    def self.provider_for(provider, context)
      config = context&.config || RubyLLM.config
      return Provider.resolve!(provider).new(config) if provider

      Models.resolve(config.default_speech_model, config:).last
    end
    private_class_method :provider_for
  end
end
