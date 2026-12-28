# Text to Speech

<p class="fs-6 fw-300">Convert text into spoken audio</p>

After reading this guide, you will know:

*   How to generate speech from text.
*   How to save generated audio files.
*   How to stream audio as it is generated.
*   How to choose models, voices, and formats.
*   How to create a custom voice from a recording and speak in it.
*   How to access raw audio bytes.

## Basic Speech Generation

Give your application a voice. Generate speech and save the audio:

```ruby
RubyLLM.speak("Hello, welcome to RubyLLM!").save("welcome.mp3")
```

The return value is a `RubyLLM::Speech` object:

```ruby
speech = RubyLLM.speak "Hello, welcome to RubyLLM!"

speech.model
# => "<%= site.models.default_speech %>"

speech.voice
# => "alloy"

speech.format
# => "mp3"

speech.mime_type
# => "audio/mpeg"

speech.to_blob
# => raw audio bytes
```

## Streaming Speech

Pass a block to receive audio before the complete recording is ready:

```ruby
speech = RubyLLM.speak("Hello, welcome to RubyLLM!") do |chunk|
  player.write(chunk.data)
end

speech.save "welcome.mp3"
```

Here, `player` is your application's audio player or output stream. Each `RubyLLM::SpeechChunk` has `data`, `format`, `mime_type`, and `to_blob`. Chunks are consecutive bytes of one recording. The call returns a complete `RubyLLM::Speech`, so you can save the recording after playing its chunks.

Chunks are not retried once delivered to your block.

Chirp 3: HD voices on Vertex AI do not stream. Call `RubyLLM.speak` without a block for them.

## Choosing Models

Pass `model:` to choose a speech model:

```ruby
RubyLLM.speak("Ship it.", model: "<%= site.models.speech_elevenlabs %>")
```

Set `default_speech_model` in [Configuration](configuration.md#default-models) to change the default. For Azure, pass the [deployment name](../reference/configuration-providers.md#azure-deployments) with `provider: :azure`.

## Voices

RubyLLM picks a provider default voice for the simple case. Pass `voice:` when you want a specific one.

```ruby
RubyLLM.speak("Welcome back.", voice: "nova")

RubyLLM.speak(
  "Say warmly: Welcome back.",
  model: "<%= site.models.speech_google %>",
  voice: "Kore"
)
```

ElevenLabs identifies voices by id rather than by name, so pass the voice id from your ElevenLabs voice library, such as Eldrin (`6WwXjDDEMyNmFG95zycZ`). ElevenLabs retires its Default voices on December 31, 2026, including the built-in default RubyLLM uses when `voice:` is omitted, so pass one explicitly. Voice Library voices need a paid plan over the API:

```ruby
RubyLLM.speak(
  "Welcome back.",
  model: "<%= site.models.speech_elevenlabs %>",
  voice: "6WwXjDDEMyNmFG95zycZ"
)
```

Deepgram Aura models include a voice in their model name. Override it with `voice:`:

```ruby
RubyLLM.speak(
  "Welcome back.",
  model: "<%= site.models.speech_deepgram %>",
  voice: "zeus"
)
```

Choose a model in the language you want to speak.

Google's Chirp 3: HD voices on Vertex AI name their language. Pass the full voice name to speak another one:

```ruby
RubyLLM.speak(
  "Willkommen zurück.",
  model: "<%= site.models.speech_vertexai %>",
  voice: "de-DE-Chirp3-HD-Leda"
)
```

A bare name such as `"Leda"` speaks American English. Without `voice:`, Chirp 3: HD uses `"en-US-Chirp3-HD-Charon"`.

## Custom Voices

Some providers can learn a new voice from a recording of the speaker. Create a `RubyLLM::Voice` from the sample, then pass it as `voice:`:

```ruby
voice = RubyLLM::Voice.create(
  name: "Narrator",
  sample: "narrator.mp3",
  language: "en",
  provider: :mistral
)

RubyLLM.speak("Chapter one.", voice: voice, model: "<%= site.models.speech_mistral %>")
```

`sample:` takes a path, a URL, an IO object, or an Active Storage attachment. `language:` is the speaker's language, where the provider records one.

Gemini, OpenAI, ElevenLabs, Mistral, and xAI store custom voices. The voice belongs to the provider account, so keep its id and provider in your own records and pass the id back as `voice:`:

```ruby
user.update!(voice_id: voice.id)

RubyLLM.speak("Welcome back.", voice: user.voice_id, model: "<%= site.models.speech_mistral %>")
```

Look up, list, and delete voices with the same provider:

```ruby
RubyLLM::Voice.find(user.voice_id, provider: :mistral)
RubyLLM::Voice.all(provider: :mistral)
RubyLLM::Voice.delete(user.voice_id, provider: :mistral)
```

`Voice.all` returns the custom voices on the account, not the built-in ones. OpenAI offers neither a lookup nor a list, so `find` and `all` raise `RubyLLM::Error` there.

### Consent

Only clone a voice with the speaker's permission. Gemini and OpenAI verify it: they need `consent:`, a recording of the same speaker reading the provider's consent statement, and they reject a voice whose consent does not match the sample.

```ruby
RubyLLM::Voice.create(
  name: "Narrator",
  sample: "narrator.wav",
  consent: "narrator-consent.wav",
  provider: :gemini
)
```

Read the statement exactly as the provider publishes it, in the speaker's language. See [Gemini voice replication](https://aistudio.google.com/docs/voice-replication) and [OpenAI custom voices](https://developers.openai.com/api/docs/guides/custom-voices) for the statements. OpenAI also needs `language:`, the language the statement is read in. To reuse a consent OpenAI already holds, pass its id in OpenAI's own vocabulary:

```ruby
RubyLLM::Voice.create(
  name: "Narrator",
  sample: "narrator.wav",
  provider: :openai,
  provider_options: { consent: "cons_123abc" }
)
```

OpenAI keeps the consent recording even when it then refuses the voice. The error names the consent id, so pass it as above when you try again instead of recording the consent twice. Give either `consent:` or a consent id, not both.

ElevenLabs, Mistral, and xAI take no consent recording, so `consent:` raises `ArgumentError` there. Their terms still require the speaker's permission, and ElevenLabs may mark a new voice as needing verification in `voice.metadata["requires_verification"]`.

Custom voices are gated on several providers. OpenAI limits voices from recordings to eligible accounts, xAI to Enterprise teams, and ElevenLabs to plans with instant voice cloning. The provider's error tells you when your account cannot create one.

### Speaking From a Sample

Mistral and OpenRouter can speak in the voice of a recording without storing a voice. Pass the recording as `voice_sample:`:

```ruby
RubyLLM.speak(
  "Thanks for calling.",
  voice_sample: "narrator.mp3",
  model: "<%= site.models.speech_mistral %>"
)
```

On OpenRouter, choose a model whose endpoint supports voice cloning. Other providers raise `ArgumentError` for `voice_sample:`.

## Formats

Choose an output format with `format:`:

```ruby
speech = RubyLLM.speak("Save this as a WAV file.", format: "wav")
speech.save("voiceover.wav")
```

Available formats depend on the model. `speech.format` and `speech.mime_type` describe the returned audio.

Gemini's speech endpoint returns raw PCM audio, so any other `format:` raises `ArgumentError`:

```ruby
speech = RubyLLM.speak(
  "Say cheerfully: Have a wonderful day!",
  model: "<%= site.models.speech_google %>"
)

speech.format
# => "pcm"
speech.save "out.pcm"
```

Convert PCM with a tool like ffmpeg when you need a container format:

```bash
ffmpeg -f s16le -ar 24000 -ac 1 -i out.pcm out.wav
```

Chirp 3: HD returns `mp3` by default, and also `wav`, `opus` in an Ogg container, `mulaw`, and `alaw`.

ElevenLabs also accepts formats with an explicit sample rate:

```ruby
RubyLLM.speak("Ship it.", model: "<%= site.models.speech_elevenlabs %>",
              format: "pcm_24000")
```

## Style

Use `provider_options:` for controls specific to a provider. OpenAI accepts delivery instructions and speed:

```ruby
RubyLLM.speak(
  "The build is green.",
  provider_options: {
    instructions: "Speak with calm confidence.",
    speed: 1.1
  }
)
```

ElevenLabs takes `voice_settings` and a `language_code`:

```ruby
RubyLLM.speak(
  "The build is green.",
  model: "<%= site.models.speech_elevenlabs %>",
  provider_options: {
    voice_settings: { stability: 0.4, similarity_boost: 0.8, speed: 1.1 },
    language_code: "en"
  }
)
```

Chirp 3: HD takes Cloud Text-to-Speech's `audioConfig`:

```ruby
RubyLLM.speak(
  "The build is green.",
  model: "<%= site.models.speech_vertexai %>",
  provider_options: { audioConfig: { speakingRate: 1.1 } }
)
```

Gemini handles style through the prompt:

```ruby
RubyLLM.speak(
  "Say in a bright, encouraging voice: The build is green.",
  model: "<%= site.models.speech_google %>",
  voice: "Puck"
)
```

For retries and provider errors, see [Error Handling](../advanced/error-handling.md).

## Next Steps

*   [Audio Transcription](audio-transcription.md): Convert speech back to text.
*   [Model Resolution](../reference/model-resolution.md): Learn how `model:` and `provider:` are resolved.
*   [Instrumentation and Observability](../advanced/instrumentation.md): Track speech generation events in production.
