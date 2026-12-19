# Music and Sound Generation

<p class="fs-6 fw-300">Generate songs, instrumentals, and sound effects from a prompt</p>

After reading this guide, you will know:

*   How to generate music from a prompt.
*   How to save generated audio files.
*   How to generate sound effects.
*   How to choose models, lengths, and formats.
*   How to guide a piece with reference images or audio.
*   How to stream music as it is generated.
*   How to read lyrics and track costs.

## Basic Music Generation

Give your application a soundtrack. Describe the piece and save the audio:

```ruby
RubyLLM.compose("An upbeat surf rock instrumental with twangy guitar").save("surf.mp3")
```

The return value is a `RubyLLM::Composition`:

```ruby
song = RubyLLM.compose "A gentle lo-fi beat with soft piano"

song.model
# => "<%= site.models.default_composition %>"

song.format
# => "mp3"

song.mime_type
# => "audio/mpeg"

song.to_blob
# => raw audio bytes
```

Write lyrics, structure, tempo, and instrumentation into the prompt. Models that sing read section tags such as `[Verse]` and `[Chorus]`:

```ruby
RubyLLM.compose(<<~PROMPT).save("anthem.mp3")
  An energetic pop anthem at 120 BPM.

  [Verse]
  We ship on Fridays, we test on Mondays

  [Chorus]
  Green builds all the way
PROMPT
```

Ask for "Instrumental only." in the prompt when you want no vocals.

## Lyrics and Descriptions

Some models write text alongside the audio, such as the lyrics they sang or a description of the piece. `text` holds it, or `nil` when the model wrote none:

```ruby
song = RubyLLM.compose "A short folk song about a lighthouse keeper"
song.text
# => "[Verse 1]\nThe lamp is lit at half past four..."
```

## Sound Effects

Pick a sound effect model and describe the sound:

```ruby
RubyLLM.compose(
  "A heavy wooden door creaking open in a stone hallway",
  model: "<%= site.models.sound_effect_elevenlabs %>",
  duration: 3
).save("door.mp3")
```

## Choosing Models

Pass `model:` to choose a music or sound model:

```ruby
RubyLLM.compose("A heroic orchestral theme", model: "<%= site.models.composition_elevenlabs %>")
```

Set `default_composition_model` in [Configuration](configuration.md#default-models) to change the default. Vertex AI serves Lyria on your Google Cloud project:

```ruby
RubyLLM.compose(
  "A calm ambient pad",
  model: "<%= site.models.composition_vertexai %>",
  provider: :vertexai
)
```

## Length

Pass `duration:` in seconds to ask for a length:

```ruby
RubyLLM.compose("A 30 second jingle for a coffee shop", model: "<%= site.models.composition_elevenlabs %>",
                                                       duration: 30)
```

`duration:` raises `ArgumentError` for Lyria models. Lyria 2 (`<%= site.models.composition_vertexai %>`) always returns a 30-second clip. For Lyria 3 models, describe the length you want in the prompt, such as "a two minute song".

`composition.duration` is the length you asked for, or `nil` when the model chose it.

## Formats

Choose an output format with `format:`:

```ruby
song = RubyLLM.compose("A gentle lo-fi beat", format: "wav")
song.save("beat.wav")
```

Available formats depend on the model. `composition.format` and `composition.mime_type` describe the returned audio. ElevenLabs also accepts formats with an explicit sample rate, such as `"mp3_44100_192"`. Lyria 2 on Vertex AI returns WAV only.

## Reference Images and Audio

Pass images or audio with `with:` on models that take them. Lyria 3.5 composes from images:

```ruby
RubyLLM.compose("A soundtrack for this scene", with: "sunset.jpg")
```

ElevenLabs and Lyria 2 have no way to receive files, so `with:` raises `ArgumentError` for them.

## Streaming Music

Pass a block to receive audio before the whole piece is ready, on models that stream:

```ruby
song = RubyLLM.compose("A heroic orchestral theme", model: "<%= site.models.composition_elevenlabs %>") do |chunk|
  player.write(chunk.data)
end

song.save "theme.mp3"
```

Here, `player` is your application's audio player or output stream. Each `RubyLLM::CompositionChunk` has `data`, `format`, `mime_type`, and `to_blob`. Chunks are consecutive bytes of one recording. The call returns a complete `RubyLLM::Composition`, so you can save the piece after playing its chunks.

ElevenLabs music streams. Lyria models and ElevenLabs sound effects return the whole piece at once, so a block raises `RubyLLM::Error` for them.

## Provider Options

Use `provider_options:` for controls specific to a provider. ElevenLabs music takes `force_instrumental`:

```ruby
RubyLLM.compose(
  "A driving synthwave track",
  model: "<%= site.models.composition_elevenlabs %>",
  duration: 60,
  provider_options: { force_instrumental: true }
)
```

Lyria 2 takes a `negative_prompt` and a `seed`:

```ruby
RubyLLM.compose(
  "A calm ambient pad",
  model: "<%= site.models.composition_vertexai %>",
  provider: :vertexai,
  provider_options: { negative_prompt: "drums, vocals" }
)
```

## Usage and Cost

Every call reports its usage like the other operations, and Rails applications record it in the [usage ledger](../core-features/cost-and-usage-tracking.md):

```ruby
effect = RubyLLM.compose("Rain on a tin roof", model: "<%= site.models.sound_effect_elevenlabs %>",
                                               duration: 10)

effect.tokens.audio_seconds
# => 10
effect.cost.total
# => nil
```

ElevenLabs bills music and sound effects by the second, so RubyLLM prices the `duration:` you asked for. The registry has no per-second price for these models, so `cost.total` is `nil` until you set what you pay with [`config.price`](../core-features/cost-and-usage-tracking.md). Sound effects cost $0.12 a minute, which is $2,000 per million seconds:

```ruby
RubyLLM.configure do |config|
  config.price "<%= site.models.sound_effect_elevenlabs %>", provider: :elevenlabs,
               audio_seconds: { standard: { input_per_million: 2_000 } }
end

RubyLLM.compose("Rain on a tin roof", model: "<%= site.models.sound_effect_elevenlabs %>", duration: 10).cost.total
# => 0.02
```

Without `duration:`, the model picks the length and `cost.total` stays `nil`. Pass `owner:` to attribute the usage to a record, as with the other operations.

## Rails

`compose` waits for the audio, which can take a minute or more for a full song. Call it from a background job and attach the result with Active Storage:

```ruby
class ComposeJingleJob < ApplicationJob
  def perform(episode)
    jingle = RubyLLM.compose(episode.jingle_prompt, owner: episode.account)
    episode.jingle.attach(io: StringIO.new(jingle.to_blob), filename: "jingle.#{jingle.format}",
                          content_type: jingle.mime_type)
  end
end
```

For retries and provider errors, see [Error Handling](../advanced/error-handling.md).

## Next Steps

*   [Text to Speech](text-to-speech.md): Generate spoken audio.
*   [Model Resolution](../reference/model-resolution.md): Learn how `model:` and `provider:` are resolved.
*   [Instrumentation and Observability](../advanced/instrumentation.md): Track music generation events in production.
