# frozen_string_literal: true

require 'spec_helper'
require 'active_model'
require 'ruby_llm/test_helper'

RSpec.describe RubyLLM::Chat do
  include RubyLLM::TestHelper

  let(:schema) do
    { type: 'object', properties: { name: { type: 'string' }, age: { type: 'integer' } },
      required: %w[name age], additionalProperties: false }
  end
  let(:adult) { ->(person) { 'Age must be at least 18' if person['age'] < 18 } }
  let(:chat) { RubyLLM.chat(model: model_for(:anthropic), provider: :anthropic, assume_model_exists: true) }

  around do |example|
    key = RubyLLM.config.anthropic_api_key
    RubyLLM.config.anthropic_api_key = nil
    example.run
  ensure
    RubyLLM.config.anthropic_api_key = key
  end

  describe '#with_schema with validate:' do
    it 'returns an answer that passes on the first attempt' do
      stub_replies '{"name":"Alice","age":30}'

      reply = chat.with_schema(schema, validate: adult).ask('Generate an adult')

      expect(reply.parsed).to eq('name' => 'Alice', 'age' => 30)
      expect(chat.messages.map(&:role)).to eq(%i[user assistant])
    end

    it 'sends the errors back and returns the corrected answer' do
      stub_replies '{"name":"Alice","age":12}', '{"name":"Alice","age":30}'

      reply = chat.with_schema(schema, validate: adult).ask('Generate an adult')

      expect(reply.parsed['age']).to eq(30)
      expect(chat.messages.map(&:role)).to eq(%i[user assistant user assistant])
      expect(chat.messages[2].content).to include('- Age must be at least 18')
    end

    it 'counts every attempt in the chat cost' do
      stub_replies '{"name":"Alice","age":12}', '{"name":"Alice","age":30}', cost: 0.25

      chat.with_schema(schema, validate: adult).ask('Generate an adult')

      expect(chat.cost.total).to eq(0.5)
    end

    it 'counts every attempt toward the cost limit and checks it before each retry' do
      stub_replies '{"name":"Alice","age":12}', cost: 0.25

      expect { chat.with_tool_options(cost: 0.5).with_schema(schema, validate: adult, retries: 5).ask('Generate') }
        .to raise_error(RubyLLM::CostLimitError, /after spending \$0.5/)
      expect(chat.messages.map(&:role)).to eq(%i[user assistant user assistant])
    end

    it 'raises OutputValidationError with the errors and the last answer once the retries are spent' do
      stub_replies '{"name":"Alice","age":12}'

      expect { chat.with_schema(schema, validate: adult, retries: 2).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /after 2 retries: Age must be at least 18/) { |error|
          expect(error.errors).to eq(['Age must be at least 18'])
          expect(error.reply).to equal(chat.messages.last)
        }
      expect(chat.messages.map(&:role)).to eq(%i[user assistant user assistant user assistant])
    end

    it 'says one retry in the message' do
      stub_replies '{"name":"Alice","age":12}'

      expect { chat.with_schema(schema, validate: adult).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /after 1 retry: /)
    end

    it 'has nothing to validate on an empty chat' do
      stub_replies 'unused'

      expect(chat.with_schema(schema, validate: adult).complete).to be_nil
    end

    it 'waits for an approval before validating' do
      tool = Class.new(RubyLLM::Tool) do
        def self.name = 'Lookup'
        description 'Looks up a person'
        requires_approval
        def execute = 'Alice is 30'
      end
      stub_replies tool_call(:lookup), '{"name":"Alice","age":12}', '{"name":"Alice","age":30}'

      chat.with_tools(tool).with_schema(schema, validate: adult).ask('Look up Alice')
      expect(chat).to be_waiting

      chat.approve(chat.pending_questions.first)
      expect(chat.complete.parsed['age']).to eq(30)
    end

    it 'raises without retrying when retries is 0' do
      stub_replies '{"name":"Alice","age":12}'

      expect { chat.with_schema(schema, validate: adult, retries: 0).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /after 0 retries/)
      expect(chat.messages.length).to eq(2)
    end

    it 'takes an Array of errors' do
      stub_replies '{"name":"","age":12}', '{"name":"Alice","age":30}'
      validator = ->(person) { [('Name is blank' if person['name'].empty?), ('Age is low' if person['age'] < 18)] }

      chat.with_schema(schema, validate: validator).ask('Generate an adult')

      expect(chat.messages[2].content).to include("- Name is blank\n- Age is low")
    end

    it 'takes errors that respond to full_messages' do
      stub_replies '{"name":"Alice","age":12}', '{"name":"Alice","age":30}'
      errors = Struct.new(:full_messages).new(['Age must be at least 18'])

      chat.with_schema(schema, validate: ->(person) { errors if person['age'] < 18 }).ask('Generate an adult')

      expect(chat.messages[2].content).to include('- Age must be at least 18')
    end

    it 'retries an answer that is not valid JSON without calling the validator' do
      stub_replies 'Sure! Here is a person.', '{"name":"Alice","age":30}'
      calls = 0

      validator = lambda do |_person|
        calls += 1
        nil
      end

      chat.with_schema(schema, validate: validator).ask('Generate an adult')

      expect(chat.messages[2].content).to include('- The answer is not valid JSON.')
      expect(calls).to eq(1)
    end

    it 'retries an empty answer' do
      stub_replies '', '{"name":"Alice","age":30}'

      reply = chat.with_schema(schema, validate: adult).ask('Generate an adult')

      expect(chat.messages[2].content).to include('- The answer is empty.')
      expect(reply.parsed['age']).to eq(30)
    end

    it 'streams every attempt to the block' do
      stub_replies '{"name":"Alice","age":12}', '{"name":"Alice","age":30}'
      indexes = []

      chat.with_schema(schema, validate: adult).ask('Generate an adult') { |chunk| indexes << chunk.index }

      expect(indexes.count(0)).to eq(2)
    end

    it 'parses each streamed attempt on its own' do
      stub_replies '{"name":"Alice","age":12}', '{"name":"Alice","age":30}'
      chunks = []

      chat.with_schema(schema, validate: adult).ask('Generate an adult') { |chunk| chunks << chunk }

      attempts = chunks.slice_when { |_, later| later.index.zero? }.map { |attempt| attempt.last.parsed }
      expect(attempts).to eq([{ 'name' => 'Alice', 'age' => 12 }, { 'name' => 'Alice', 'age' => 30 }])
    end

    it 'validates the answer after the tool round' do
      tool = Class.new(RubyLLM::Tool) do
        def self.name = 'Lookup'
        description 'Looks up a person'
        def execute = 'Alice is 30'
      end
      stub_replies tool_call(:lookup), '{"name":"Alice","age":12}', '{"name":"Alice","age":30}'

      reply = chat.with_tools(tool).with_schema(schema, validate: adult).ask('Look up Alice')

      expect(reply.parsed['age']).to eq(30)
      expect(chat.messages.map(&:role)).to eq(%i[user assistant tool assistant user assistant])
    end

    it 'keeps messages that do not steer queued while it retries' do
      stub_replies '{"name":"Alice","age":12}', '{"name":"Alice","age":30}'
      validator = lambda do |person|
        chat.queue('And then a poem', steer: false) if chat.queued_messages.empty? && person['age'] < 18
        adult.call(person)
      end

      chat.with_schema(schema, validate: validator).ask('Generate an adult')

      expect(chat.queued_messages.map(&:content)).to eq(['And then a poem'])
    end

    it 'raises without spending a retry when the errors never join the conversation' do
      stub_replies '{"name":"Alice","age":12}'
      calls = 0
      chat.around_join { |_queued, _join| nil }
      validator = lambda do |person|
        calls += 1
        adult.call(person)
      end

      expect { chat.with_schema(schema, validate: validator, retries: 2).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /after 0 retries/)
      expect(chat.messages.length).to eq(2)
      expect(calls).to eq(1)
    end

    it 'keeps counting retries across a pause for an approval' do
      tool = Class.new(RubyLLM::Tool) do
        def self.name = 'Lookup'
        description 'Looks up a person'
        requires_approval
        def execute = 'Alice is 30'
      end
      stub_replies '{"name":"Alice","age":12}', tool_call(:lookup), '{"name":"Alice","age":12}'

      chat.with_tools(tool).with_schema(schema, validate: adult).ask('Generate an adult')
      expect(chat).to be_waiting

      chat.approve(chat.pending_questions.first)
      expect { chat.complete }.to raise_error(RubyLLM::OutputValidationError, /after 1 retry/)
      expect(chat.messages.count { |message| message.role == :user }).to eq(2)
    end

    it 'keeps counting retries when steering joins beside the errors' do
      stub_replies '{"name":"Alice","age":12}'
      validator = lambda do |person|
        chat.queue('Use her passport')
        adult.call(person)
      end

      expect { chat.with_schema(schema, validate: validator, retries: 2).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /after 2 retries/)
      expect(chat.messages.count { |message| message.role == :assistant }).to eq(3)
    end

    it 'keeps counting retries when steering joins after a tool round' do
      tool = Class.new(RubyLLM::Tool) do
        def self.name = 'Lookup'
        description 'Looks up a person'
        def execute = 'Alice is 30'
      end
      stub_replies '{"name":"Alice","age":12}', tool_call(:lookup), '{"name":"Alice","age":12}'
      chat.after_tool_result { chat.queue('Use her passport') }

      expect { chat.with_tools(tool).with_schema(schema, validate: adult).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /after 1 retry/)
      expect(chat.messages.count { |message| message.role == :user }).to eq(3)
    end

    it 'raises once the errors are withdrawn while other steering joins' do
      stub_replies '{"name":"Alice","age":12}'
      chat.around_join { |queued, join| join.call if queued.content == 'Use her passport' }
      validator = lambda do |person|
        chat.queue('Use her passport')
        adult.call(person)
      end

      expect { chat.with_schema(schema, validate: validator, retries: 2).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /after 0 retries/)
      expect(chat.messages.count { |message| message.role == :assistant }).to eq(2)
    end

    it 'gives the question after a halted tool its own retries' do
      tool = Class.new(RubyLLM::Tool) do
        def self.name = 'Lookup'
        description 'Looks up a person'
        def execute = halt('Alice is 30')
      end
      stub_replies '{"name":"Alice","age":12}', tool_call(:lookup), '{"name":"Alice","age":12}',
                   '{"name":"Alice","age":30}'
      chat.with_tools(tool).with_schema(schema, validate: adult)
      chat.ask('Generate an adult')

      expect(chat.ask('Generate her again').parsed['age']).to eq(30)
    end

    it 'raises CancelledError for a cancel during the answer instead of validating it' do
      stub_replies '{"name":"Alice","age":12}', '{"name":"Alice","age":30}'
      calls = 0
      cancel_once = true
      chat.after_message do |message|
        next unless message.role == :assistant && cancel_once

        cancel_once = false
        chat.cancel
      end
      validator = lambda do |person|
        calls += 1
        adult.call(person)
      end

      expect { chat.with_schema(schema, validate: validator, retries: 0).ask('Generate an adult') }
        .to raise_error(RubyLLM::CancelledError)
      expect(calls).to eq(0)
      expect(chat.ask('Try again').parsed['age']).to eq(30)
    end

    it 'leaves an earlier answer alone on a later complete' do
      stub_replies '{"name":"Alice","age":12}'
      chat.ask('Generate a child')
      chat.with_schema(schema, validate: adult)

      expect(chat.complete.parsed['age']).to eq(12)
      expect(chat.messages.length).to eq(2)
    end

    it 'stops validating once the schema is set without a validator' do
      stub_replies '{"name":"Alice","age":12}'

      reply = chat.with_schema(schema, validate: adult).with_schema(schema).ask('Generate a child')

      expect(reply.parsed['age']).to eq(12)
    end

    it 'drops the validator with the schema' do
      stub_replies 'Plain text'

      expect(chat.with_schema(schema, validate: adult).with_schema(nil).ask('Hi').content).to eq('Plain text')
    end

    it 'rejects a validator that is neither a class nor responds to call' do
      stub_replies 'unused'

      expect { chat.with_schema(schema, validate: 'adult') }
        .to raise_error(ArgumentError, /a class or an object that responds to call/)
    end

    it 'keeps the schema, validator and retries it had when an option is rejected' do
      stub_replies '{"name":"Alice","age":12}'
      chat.with_schema(schema, validate: adult, retries: 0)

      expect { chat.with_schema({ type: 'object' }, validate: 'adult') }.to raise_error(ArgumentError)
      expect { chat.with_schema({ type: 'object' }, retries: -1) }.to raise_error(ArgumentError)

      expect(chat.schema[:schema]).to eq(schema)
      expect { chat.ask('Generate an adult') }.to raise_error(RubyLLM::OutputValidationError, /after 0 retries/)
    end

    it 'still takes a JSON Schema written as keywords' do
      stub_replies '{"name":"Alice","age":12}', '{"name":"Alice","age":30}'

      chat.with_schema(type: 'object', properties: { age: { type: 'integer' } }, validate: adult)

      expect(chat.schema[:schema]).to eq(type: 'object', properties: { age: { type: 'integer' } })
      expect(chat.ask('Generate an adult').parsed['age']).to eq(30)
    end

    it 'rejects a schema given both ways' do
      stub_replies 'unused'

      expect { chat.with_schema(schema, type: 'object') }.to raise_error(ArgumentError, /one argument/)
    end

    it 'rejects negative retries' do
      stub_replies 'unused'

      expect { chat.with_schema(schema, validate: adult, retries: -1) }.to raise_error(ArgumentError, /0 or more/)
    end
  end

  describe '#with_schema with validate: as a class' do
    let(:person_class) do
      Class.new do
        attr_reader :errors

        def initialize(attributes)
          @age = attributes.fetch('age')
          @errors = []
        end

        def valid?
          @errors = @age < 18 ? ['Age must be at least 18'] : []
          @errors.empty?
        end
      end
    end

    it 'returns an answer whose instance is valid' do
      stub_replies '{"name":"Alice","age":30}'

      reply = chat.with_schema(schema, validate: person_class).ask('Generate an adult')

      expect(reply.parsed['age']).to eq(30)
      expect(chat.messages.map(&:role)).to eq(%i[user assistant])
    end

    it 'sends the errors of an invalid instance back and returns the corrected answer' do
      stub_replies '{"name":"Alice","age":12}', '{"name":"Alice","age":30}'

      reply = chat.with_schema(schema, validate: person_class).ask('Generate an adult')

      expect(reply.parsed['age']).to eq(30)
      expect(chat.messages[2].content).to include('- Age must be at least 18')
    end

    it 'raises OutputValidationError with the errors once the retries are spent' do
      stub_replies '{"name":"Alice","age":12}'

      expect { chat.with_schema(schema, validate: person_class, retries: 2).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /after 2 retries: Age must be at least 18/) { |error|
          expect(error.errors).to eq(['Age must be at least 18'])
        }
    end

    it 'ignores the errors of an instance that is valid' do
      lenient = Class.new(person_class) { def valid? = true }
      lenient.define_method(:errors) { ['Left over'] }
      stub_replies '{"name":"Alice","age":12}'

      expect(chat.with_schema(schema, validate: lenient).ask('Generate a child').parsed['age']).to eq(12)
    end

    it 'retries an answer that is not a JSON object without building an instance' do
      stub_replies '[1, 2]', '{"name":"Alice","age":30}'

      reply = chat.with_schema(schema, validate: person_class).ask('Generate an adult')

      expect(chat.messages[2].content).to include('- The answer is not a JSON object.')
      expect(reply.parsed['age']).to eq(30)
    end

    it 'calls a class that responds to call instead of building it' do
      callable = Class.new { def self.call(person) = ('Too young' if person['age'] < 18) }
      stub_replies '{"name":"Alice","age":12}'

      expect { chat.with_schema(schema, validate: callable, retries: 0).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /Too young/)
    end

    context 'with an Active Model class' do
      let(:booking_class) do
        Class.new do
          include ActiveModel::Model
          include ActiveModel::Attributes

          def self.name = 'Booking'

          attribute :name, :string
          attribute :age, :integer
          validates :name, presence: { message: "can't be blank" }
          validates :age, numericality: { greater_than_or_equal_to: 18, message: 'must be at least 18' }
        end
      end

      it 'sends the full messages back to the model' do
        stub_replies '{"name":"","age":12}', '{"name":"Alice","age":30}'

        reply = chat.with_schema(schema, validate: booking_class).ask('Generate an adult')

        expect(reply.parsed['age']).to eq(30)
        expect(chat.messages[2].content)
          .to include("- Name can't be blank\n- Age must be at least 18")
      end

      it 'raises the error new raises for an attribute the class does not have' do
        stub_replies '{"name":"Alice","age":30,"city":"Lisbon"}'

        expect { chat.with_schema(schema, validate: booking_class).ask('Generate an adult') }
          .to raise_error(ActiveModel::UnknownAttributeError)
        expect(chat.messages.length).to eq(2)
      end
    end
  end

  describe 'Agent.schema with validate:' do
    let(:agent_class) do
      model_id = model_for(:anthropic)
      Class.new(RubyLLM::Agent) do
        model model_id, provider: :anthropic
        inputs :min_age
        schema({ type: 'object', properties: { age: { type: 'integer' } } },
               retries: 2, validate: ->(person) { "Age must be at least #{min_age}" if person['age'] < min_age })
      end
    end

    it 'runs the validator in the agent runtime' do
      stub_replies '{"age":12}', '{"age":21}'

      reply = agent_class.new(min_age: 21).ask('Generate an adult')

      expect(reply.parsed['age']).to eq(21)
    end

    it 'passes retries to the chat' do
      stub_replies '{"age":12}'

      expect { agent_class.new(min_age: 21).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /after 2 retries: Age must be at least 21/)
    end

    it 'calls a validator that is not a Proc as it is' do
      validator = Class.new { def self.call(person) = ('Too young' if person['age'] < 18) }
      subclass = Class.new(agent_class) { schema validate: validator, retries: 0 }
      stub_replies '{"age":12}'

      expect { subclass.new(min_age: 21).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /Too young/)
    end

    it 'runs the validator with the agent helper methods' do
      helper_agent = Class.new(agent_class) do
        schema validate: ->(person) { age_errors(person) }

        def age_errors(person) = ("Age must be at least #{min_age}" if person['age'] < min_age)
      end
      stub_replies '{"age":12}', '{"age":21}'

      expect(helper_agent.new(min_age: 21).ask('Generate an adult').parsed['age']).to eq(21)
    end

    it 'runs the validator with the helpers on a chat the agent class builds' do
      helper_agent = Class.new(agent_class) do
        schema validate: ->(person) { age_errors(person) }

        def age_errors(person) = ("Age must be at least #{min_age}" if person['age'] < min_age)
      end
      stub_replies '{"age":12}', '{"age":21}'

      expect(helper_agent.chat(min_age: 21).ask('Generate an adult').parsed['age']).to eq(21)
    end

    it 'takes a class and builds it with the answer' do
      person = Class.new do
        def initialize(attributes) = @age = attributes.fetch('age')
        def valid? = @age >= 18
        def errors = ['Age must be at least 18']
      end
      subclass = Class.new(agent_class) { schema validate: person, retries: 2 }
      stub_replies '{"age":12}'

      expect { subclass.new(min_age: 21).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /after 2 retries: Age must be at least 18/)
    end

    it 'keeps an inherited validator when a subclass changes only the retries' do
      subclass = Class.new(agent_class) { schema retries: 0 }
      stub_replies '{"age":12}'

      expect { subclass.new(min_age: 21).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /after 0 retries: Age must be at least 21/)
    end

    it 'rejects a schema given both ways' do
      expect { Class.new(RubyLLM::Agent) { schema({ type: 'object' }, type: 'array') } }
        .to raise_error(ArgumentError, /one argument/)
      expect { Class.new(RubyLLM::Agent) { schema(type: 'array') { string :name } } }
        .to raise_error(ArgumentError, /one argument/)
    end

    it 'still takes a JSON Schema written as keywords' do
      json_agent = Class.new(RubyLLM::Agent) { schema type: 'object', properties: { age: { type: 'integer' } } }

      expect(json_agent.schema).to eq(type: 'object', properties: { age: { type: 'integer' } })
    end

    it 'adds validation to an inherited schema' do
      subclass = Class.new(agent_class) { schema validate: ->(_person) { 'Always wrong' }, retries: 0 }
      stub_replies '{"age":30}'

      expect { subclass.new(min_age: 21).ask('Generate an adult') }
        .to raise_error(RubyLLM::OutputValidationError, /Always wrong/)
      expect(subclass.schema).to eq(agent_class.schema)
    end
  end
end
