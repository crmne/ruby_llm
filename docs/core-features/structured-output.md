# Structured Output

<p class="fs-6 fw-300">Get AI responses that match an exact JSON schema with required fields and types</p>

After reading this guide, you will know:

* How JSON mode differs from schema-validated structured output.
* How to define a schema with `Schematist::Schema`.
* How to provide a manual JSON Schema and name it.
* How to build complex nested object and array schemas.
* How to check answers with your own validations and let the model correct them.
* How to check model support and change schemas during a conversation.

## Getting Structured Output

Describe the data your application needs with `with_schema`, then read it through `response.parsed`:

```ruby
class LanguagesSchema < Schematist::Schema
  array :languages do
    object do
      string :name
      integer :year
    end
  end
end

response = RubyLLM.chat.with_schema(LanguagesSchema)
                  .ask "List 3 programming languages with their year created."
response.parsed["languages"]
# => [{"name" => "Ruby", "year" => 1995}, ...]
```

RubyLLM sends the schema in the format the provider expects. `response.content` contains the JSON text; `response.parsed` gives you Ruby Hashes and Arrays. When a model writes commentary before its final answer in the same turn, as OpenAI's Responses API can, `content` holds both and `parsed` reads only the final answer.

### Using Schematist

[Schematist](https://github.com/crmne/schematist) ships with RubyLLM. Add descriptions and optional fields as your schema grows:

```ruby
class PersonSchema < Schematist::Schema
  string :name, description: "Person's full name"
  integer :age, description: "Person's age in years"
  string :city, required: false, description: "City where they live"
end

chat = RubyLLM.chat
response = chat.with_schema(PersonSchema).ask "Generate a person named Alice who is 30 years old"

puts response.parsed # => {"name" => "Alice", "age" => 30}
puts response.content # => '{"name":"Alice","age":30}'
```

> [!NOTE]
> OpenAI's strict mode needs every property in `required`. RubyLLM sends `strict: true` when your schema qualifies and `strict: false` when it has optional properties like `city` above. To keep strict validation with an optional field, make the field required and let its type include `null`.

### Using Manual JSON Schemas

If you prefer not to use Schematist, you can provide a JSON Schema directly:

```ruby
person_schema = {
  type: "object",
  properties: {
    name: { type: "string" },
    age: { type: "integer" },
    hobbies: {
      type: "array",
      items: { type: "string" }
    }
  },
  required: ["name", "age", "hobbies"],
  additionalProperties: false  # Required for OpenAI structured output
}

chat = RubyLLM.chat
response = chat.with_schema(person_schema).ask "Generate a person who likes Ruby"

puts response.parsed
# => {"name" => "Bob", "age" => 25, "hobbies" => ["Ruby programming", "Open source"]}
```

Schematist sets `additionalProperties: false` for you. Include it on each object in a manual schema when using OpenAI.

#### Custom Schema Names

By default, schemas are named 'response' in API requests. You can provide a custom name that can influence model behavior and aid debugging:

```ruby
person_schema = {
  name: "PersonSchema",
  schema: {
    type: "object",
    properties: {
      name: { type: "string" },
      age: { type: "integer" }
    },
    required: ["name", "age"],
    additionalProperties: false
  }
}

chat = RubyLLM.chat
response = chat.with_schema(person_schema).ask "Generate a person"
```

### Complex Nested Schemas

Structured output supports complex nested objects and arrays:

```ruby
class CompanySchema < Schematist::Schema
  string :name, description: "Company name"

  array :employees do
    object do
      string :name
      string :role, enum: ["developer", "designer", "manager"]
      array :skills, of: :string
    end
  end

  object :metadata do
    integer :founded
    string :industry
  end
end

chat = RubyLLM.chat
response = chat.with_schema(CompanySchema).ask "Generate a small tech startup"

response.parsed["employees"].each do |employee|
  puts "#{employee["name"]} - #{employee["role"]}"
end
```

### Streaming Structured Output

Give `ask` a block to stream a structured answer. `chunk.parsed` holds the answer so far, with open objects, arrays, and strings closed where the text ends, so a progressive UI can render fields as they arrive:

```ruby
chat.with_schema(PersonSchema).ask "Generate a person named Alice" do |chunk|
  chunk.parsed # => {}, then {"name" => "Al"}, then {"name" => "Alice"} ...
end
```

See [Streaming Structured Output](streaming.md#streaming-structured-output) for how partial answers grow.

### Validating Answers

A schema fixes the shape of an answer. Your application often has rules a schema can't express: a date in the future, a total that matches its line items, a SKU that exists in your catalog. Pass `validate:` to check every answer against them:

```ruby
chat = RubyLLM.chat.with_schema(PersonSchema, validate: lambda { |person|
  "Age must be at least 18" if person["age"] < 18
})

response = chat.ask "Generate an adult named Alice"
response.parsed # => {"name" => "Alice", "age" => 34}
```

The lambda receives the parsed answer and returns its errors: a String, an Array of Strings, or `nil` when the answer is valid. When it returns errors, RubyLLM sends them back to the model, which answers again. An answer that is not valid JSON fails too, without calling your lambda.

Your Active Model validations work as they are. Pass the class, and the model receives the full messages of an invalid answer:

```ruby
class Booking
  include ActiveModel::Model
  include ActiveModel::Attributes

  attribute :check_in, :date
  attribute :check_out, :date
  validates :check_in, comparison: { greater_than: -> { Date.current } }
  validates :check_out, comparison: { greater_than: :check_in }
end

class BookingSchema < Schematist::Schema
  string :check_in, format: "date"
  string :check_out, format: "date"
end

chat.with_schema(BookingSchema, validate: Booking)
```

RubyLLM builds `Booking.new(answer)` with the parsed answer, a Hash with String keys, and calls `valid?`. When the answer is invalid, it sends `errors.full_messages` back to the model. Any class works when its `new` takes that Hash and its instances respond to `valid?` and `errors`. An answer that is not a JSON object fails without building one.

Keep the attributes of the class in step with the schema. An error `new` raises, such as `ActiveModel::UnknownAttributeError` for a property the class doesn't have, reaches your code as it is, because the model can't fix it by answering again.

Use a lambda for a one-off rule, or when the check needs more than the answer.

The model gets one more attempt by default. Allow more with `retries:`. When the last attempt still fails, `ask` raises `RubyLLM::OutputValidationError`, which carries the errors and the answer that failed:

```ruby
chat.with_schema(BookingSchema, validate: Booking, retries: 2)

begin
  chat.ask "Book two nights in Lisbon from next Friday"
rescue RubyLLM::OutputValidationError => e
  e.errors       # => ["Check out must be greater than 2027-01-08"]
  e.reply.parsed # => {"check_in" => "2027-01-08", "check_out" => "2027-01-08"}
end
```

Validation checks the answers the current `ask` or `complete` produces. It doesn't go back over an answer the chat already had, so a later `complete` with nothing new to answer returns the failed answer as it is. To try again, ask again. The retries count for the whole turn, even when it pauses for an approval and resumes in another job.

Every attempt stays in the conversation. A failed answer is followed by a user message that lists its errors, then by the model's next answer, so the transcript shows what the model saw, and a persisted chat stores each of them as a message. The errors join the turn like a [queued message](../advanced/agentic-workflows.md#queueing-messages) that steers it, so your `around_join` and `after_message` callbacks see them. Each attempt is a request, and `chat.cost` includes all of them. A streaming block receives every attempt, each starting again at `chunk.index` 0.

Agents take the same options:

```ruby
class BookingAgent < RubyLLM::Agent
  schema BookingSchema, validate: Booking, retries: 2
end
```

An agent's lambda runs with the agent's inputs and helper methods in scope, for a check that needs them:

```ruby
class BookingAgent < RubyLLM::Agent
  inputs :hotel
  schema BookingSchema, retries: 2, validate: lambda { |answer|
    "#{hotel.name} is full on #{answer["check_in"]}" unless hotel.available?(answer["check_in"])
  }
end
```

A validation that needs the model again, such as a check by another model, is better as a [judgment](../advanced/judgments.md) after `ask` returns, so it gets its own model and cost.

### Provider Support

Not every model supports structured output. Ask the registry before you rely on it:

```ruby
RubyLLM.models.find("<%= site.models.default_chat %>").supports?(:structured_output) # => true
RubyLLM.models.chat_models.select { |model| model.supports?(:structured_output) }
```

Support varies by model and deployment. A provider can reject a schema or an unsupported JSON Schema keyword. Anthropic document citations cannot be combined with structured output. MiniMax's M3 models ignore a schema, so a request with one raises `ArgumentError` on MiniMax's default Messages protocol.

DeepSeek requires `protocol: :responses` to enforce a schema. Its default Chat Completions protocol raises `ArgumentError`:

```ruby
chat = RubyLLM.chat(model: "<%= site.models.deepseek_chat %>", provider: :deepseek, protocol: :responses)
response = chat.with_schema(PersonSchema).ask "Alice is 30 and lives in Rome."
```

### Multi-turn Conversations with Schemas

You can add or remove schemas during a conversation:

```ruby
chat = RubyLLM.chat
chat.with_schema(PersonSchema)
person = chat.ask "Generate a person"

# Remove the schema for free-form responses
chat.with_schema(nil)
analysis = chat.ask "Tell me about this person's potential career paths"

class CareerPlanSchema < Schematist::Schema
  string :title
  array :steps, of: :string
  integer :years_required
end

chat.with_schema(CareerPlanSchema)
career = chat.ask "Now structure a career plan"

person.parsed
analysis.content
career.parsed
```

## JSON Mode

Use JSON mode when you need valid JSON without a particular schema. This OpenAI example uses the default Responses protocol:

```ruby
chat = RubyLLM.chat.with_provider_options(text: { format: { type: "json_object" } })
response = chat.ask "List three programming languages. Return JSON."
response.parsed
```

JSON mode does not enforce fields or types. Use `with_schema` when your application depends on a particular structure.

## Next Steps

* [Chat](../getting-started/chat.md) - the conversation interface `with_schema` builds on.
* [Tools](../getting-started/tools.md) - let the model call your Ruby code when a schema is not enough.
* [Rails Integration](../getting-started/rails.md) - persist structured responses alongside your conversations.
* [Advanced Request Control](chat-request-control.md) - reach JSON mode and other provider-specific options directly.
