# frozen_string_literal: true

require 'securerandom'

module RubyLLM
  # A question a tool call waits on until a person answers it: the
  # approval a tool declared with Tool.requires_approval asks before it
  # runs, a question the tool asks itself with Tool#ask, or one an MCP
  # server asks while it works on the call. Chat#pending_questions returns
  # the questions a chat waits on.
  #
  #   question = chat.pending_questions.first
  #   question.message               # => "Window or aisle?"
  #   question.fields.first.choices  # => ["window", "aisle"]
  #   question.answer "window"
  #   chat.complete
  #
  # An approval asks whether its call may run, so it is answered yes or no:
  #
  #   question.approval?      # => true
  #   question.tool_call.name # => "issue_refund"
  #   question.approve        # or question.decline("Not on this account")
  #
  # A server can also ask the person to visit a page, such as to connect an
  # account: #url? is +true+, and answering says they agreed to go. Before
  # a server's question reaches the chat, MCP.before_input_request
  # callbacks can answer it.
  class Question
    include Support::Inspectable

    ACCEPTED = { 'action' => 'accept' }.freeze # :nodoc:
    APPROVAL = 'approval' # :nodoc:
    DECLINED = { 'action' => 'decline' }.freeze # :nodoc:
    BOOLEANS = { 'true' => true, '1' => true, 'yes' => true, 'on' => true,
                 'false' => false, '0' => false, 'no' => false, 'off' => false }.freeze
    TYPES = { 'string' => 'text', 'integer' => 'a whole number', 'number' => 'a number',
              'boolean' => 'true or false', 'array' => 'a list' }.freeze
    CLASSES = { 'string' => [String], 'integer' => [Integer], 'number' => [Numeric],
                'boolean' => [TrueClass, FalseClass], 'array' => [Array] }.freeze
    private_constant :BOOLEANS, :TYPES, :CLASSES

    # A value a question asks for. +choices+ lists the values a field
    # offers, and +choice_titles+ maps each one to the title to show for
    # it, which is the value itself when the field gives it none:
    #
    #   field.choices       # => ["s", "l"]
    #   field.choice_titles # => {"s" => "Small", "l" => "Large"}
    #
    # Both are +nil+ for a field that takes any value.
    Field = Struct.new(:name, :type, :title, :description, :required, :choices, :default, :choice_titles,
                       keyword_init: true) do
      # Returns whether the question needs this value.
      def required?
        required == true
      end
    end

    # The question, or +nil+ for an approval.
    attr_reader :message

    # The page the question asks the person to visit, or +nil+. When an MCP
    # server asks, show the whole address before the person goes, since
    # the server chose it. RubyLLM declines a server's request to visit
    # anything but an +http+ or +https+ address (see MCP.input_requests).
    attr_reader :url

    # The values the question asks for, as Field objects: one for a question
    # Tool#ask asks without a block, none for an approval or a page to visit.
    attr_reader :fields

    # The ToolCall that waits on the question, when it came from a chat.
    attr_reader :tool_call

    attr_reader :key, :response # :nodoc:

    class << self
      # Returns the question Tool#ask asks as its +index+th: one that takes
      # free text or one of +choices+, a visit to +url+, or the fields
      # +schema+ describes.
      def asked(index, message, choices: nil, url: nil, schema: nil) # :nodoc:
        params = { 'mode' => url ? 'url' : 'form', 'message' => message.to_s }
        if url
          params['url'] = url.to_s
        else
          params['requestedSchema'] = schema || answer_schema(choices)
        end
        new("ask_#{index}", JSON.parse(JSON.generate(params)))
      end

      # Returns the approval +chat+ waits on before it runs +tool_call+.
      def approval(tool_call, chat:) # :nodoc:
        new('approval', {}, id: tool_call.id, tool_call:, chat:, approval: true)
      end

      def from_h(data, tool_call: nil, chat: nil) # :nodoc:
        params = data['params']
        nested = nested_call(data['call'])
        new(data['key'], params, id: data['id'] || data['key'], response: data['response'],
                                 tool_call: nested || tool_call, chat:, approval: params['mode'] == APPROVAL,
                                 asked_by: (tool_call if nested))
      end

      # Returns the response that declines a question, keeping +note+ for
      # the model unless it is blank.
      def declined(note) # :nodoc:
        note = note.to_s.strip unless note.is_a?(Hash)
        note.empty? ? DECLINED : DECLINED.merge('note' => note)
      end

      # Returns the call +decision+ approves: the ToolCall of an approval,
      # or +decision+ itself, such as a ToolCall or its id. Raises
      # ArgumentError for any other Question, which takes +instead+.
      def decided_call(decision, instead) # :nodoc:
        return decision unless decision.is_a?(Question)
        raise ArgumentError, "This question is not an approval: #{instead} it instead." unless decision.approval?

        decision.tool_call
      end

      private

      def nested_call(data)
        ToolCall.new(**data.slice('id', 'name', 'namespace', 'arguments').transform_keys(&:to_sym)) if data
      end

      def answer_schema(choices)
        raise ArgumentError, 'choices: needs at least one choice.' if choices && Array(choices).empty?

        answer = { 'type' => 'string', **choice_schema(choices) }
        { 'type' => 'object', 'properties' => { 'answer' => answer }, 'required' => ['answer'] }
      end

      def choice_schema(choices)
        case choices
        when nil then {}
        when Hash then { 'oneOf' => distinct(choices).map { |value, title| choice(value, title) } }
        else { 'enum' => choices.map(&:to_s) }
        end
      end

      def distinct(choices)
        values = choices.keys.map(&:to_s)
        repeated = values.find { |value| values.count(value) > 1 }
        raise ArgumentError, "choices: has more than one choice #{repeated.inspect}." if repeated

        choices
      end

      def choice(value, title)
        { 'const' => value.to_s, 'title' => (title || value).to_s }
      end
    end

    def initialize(key, params, id: SecureRandom.hex(8), response: nil, tool_call: nil, chat: nil, # :nodoc:
                   approval: false, asked_by: nil)
      @key = key
      @params = params
      @nonce = id
      @response = response
      @tool_call = tool_call
      @chat = chat
      @approval = approval
      @asked_by = asked_by
      @message = params['message']
      @url = params['url'] if params['mode'] == 'url'
      @fields = fields_from(params['requestedSchema'] || {})
    end

    # Returns a String that identifies the question among those of its
    # chat. Chat#answer and the other methods that take a question take its
    # id too, so a form can send it. An approval has its tool call's id.
    def id
      return @nonce if recorded_call.nil? || (approval? && !nested?)

      "#{recorded_call.id}/#{@nonce}"
    end

    # Returns whether the question asks whether its call may run: the
    # approval of a tool declared with Tool.requires_approval. Answer it
    # with #approve or #decline.
    def approval?
      @approval
    end

    # Returns whether the question asks the person to visit #url.
    def url?
      !url.nil?
    end

    # Returns whether the question asks for #fields.
    def form?
      !url? && !approval?
    end

    # Returns whether the question has been answered or declined.
    def answered?
      !response.nil?
    end

    # Answers the question and returns +self+. A question with one field,
    # as Tool#ask asks without a block, takes its value. One with several
    # takes them by name, as keywords or a Hash, and a field left out takes
    # the default the question gives it. An approval or a page to visit
    # takes no value: answering an approval approves its call, and
    # answering a page says the person agreed to visit it.
    #
    #   question.answer "window"
    #   question.answer environment: "staging", reason: "Release 2.2"
    #
    # A question from a chat records the answer there, as Chat#answer
    # does, and the next Chat#complete carries the call on.
    #
    # Strings become the integers, numbers, and booleans the fields ask
    # for, the way a form sends them, a Symbol becomes text, text and the
    # items of a list lose the spaces around them, and a blank String
    # counts as left out. The ActionController::Parameters a form sends
    # for several fields work as a Hash, keeping only the fields the
    # question asks for. Raises ArgumentError, with a sentence to show the
    # person, for a value the question does not ask for, a choice it does
    # not offer, a value of the wrong type, or a required value left out.
    def answer(value = nil, **values)
      if @chat
        @chat.answer(self, value, **values)
      else
        respond(response_to(value, values))
      end
      self
    end

    # Declines the question and returns +self+. Declining an approval
    # keeps its call from running. A +note+ tells the model why: an
    # approval's call gets it as its result, in place of a plain refusal,
    # and a tool that asked gets +nil+ from Tool#ask, and the model gets
    # the note after the tool's result. A Hash +note+ is an approval's
    # whole result, as given, and follows a tool's result as JSON. A question from a chat records it
    # there, as Chat#decline does.
    #
    #   question.decline
    #   question.decline("The order shipped already")
    #   question.decline(error: "Denied", reason: "Wrong account")
    #
    def decline(note = nil)
      if @chat
        @chat.decline(self, note)
      else
        respond(self.class.declined(note))
      end
      self
    end

    # Approves the call an approval asks about, as Chat#approve does, and
    # returns +self+. With <tt>remember: true</tt>, later calls to the same
    # tool run without asking for the rest of the chat. With +arguments+,
    # the tool runs with them in place of the model's.
    #
    #   question.approve(arguments: question.tool_call.arguments.merge("amount" => 50))
    #
    # Raises ArgumentError for a question that is not an approval, for
    # +arguments+ on a question no chat asked, or when Chat#approve
    # does not allow remembering the approval or changing the arguments.
    def approve(remember: false, arguments: nil)
      self.class.decided_call(self, 'answer')
      raise ArgumentError, 'Only a chat can run a call with other arguments' unless @chat || arguments.nil?

      @chat ? @chat.approve(self, remember:, arguments:) : respond(ACCEPTED)
      self
    end

    # Returns the response an answer of +value+ and +values+ makes, as
    # #answer describes, raising ArgumentError for one it can't take.
    def response_to(value, values) # :nodoc:
      return response_without(value, values) unless form?

      given = given_values(value, values)
      unknown = given.keys - fields.map { |field| field.name.to_s }
      raise ArgumentError, "The question does not ask for #{listed(unknown, 'or')}." if unknown.any?

      ACCEPTED.merge('content' => content_from(given))
    end

    # Returns what Tool#ask returns for the question's answer: +nil+ when
    # it was declined, +true+ for a page to visit, the values by name when
    # +by_name+ (a block declared the fields), or else the one value.
    def asked_answer(by_name) # :nodoc:
      return unless response && response['action'] == 'accept'
      return true if url?

      content = response['content'].to_h
      by_name ? content.transform_keys(&:to_sym) : content['answer']
    end

    # Returns whether +question+ asks what this one asks, so that an answer
    # to one answers the other: the same message and the same kind of
    # answer, with the same choices or fields, however the keys that
    # describe them are ordered or stored. A page to visit is the same
    # page under another address, since a sign-in link often changes on
    # every run.
    # Returns what approving a program's call records. No row of its own
    # remembers the call, so each is approved one at a time.
    def approval_response(remember:, arguments:) # :nodoc:
      if remember
        raise ArgumentError, "#{tool_call.name} was called from code, where calls are approved one at a time " \
                             'and cannot be remembered'
      end
      return ACCEPTED if arguments.nil?

      ACCEPTED.merge('arguments' => Chat::ToolCallState.approved_arguments(tool_call, arguments))
    end

    def asks?(question) # :nodoc:
      comparable == question.comparable
    end

    # Records +response+ as the question's own, and returns +self+.
    def respond(response) # :nodoc:
      @response = response
      self
    end

    # Returns +input+, the state the question's call paused on, with
    # +response+ as its answer while it still waits for one.
    # Returns the call of the chat whose record keeps the answer: #tool_call,
    # or the +run_code+ call whose program made it.
    def recorded_call # :nodoc:
      @asked_by || tool_call
    end

    # Returns whether a program made #tool_call, so no message holds it.
    def nested? # :nodoc:
      !@asked_by.nil?
    end

    def nested_approval? = nested? && approval? # :nodoc:
    def tool_call_approval? = approval? && !nested? # :nodoc:

    def answered_input(input, response) # :nodoc:
      requests = input['requests'].map do |data|
        waiting = data['response'].nil? && self.class.from_h(data, tool_call: recorded_call).id == id
        waiting ? data.merge('response' => response) : data
      end
      input.merge('requests' => requests)
    end

    def to_h # :nodoc:
      call = tool_call.to_h.slice(:id, :name, :namespace, :arguments).transform_keys(&:to_s) if nested?
      { 'id' => @nonce, 'key' => key, 'params' => @params, 'response' => response, 'call' => call }.compact
    end

    protected

    # The question's params as JSON stores them, without a page's address.
    def comparable
      params = JSON.parse(JSON.generate(@params.to_h))
      params.delete('url') if params['mode'] == 'url'
      params
    end

    private

    def response_without(value, values)
      return ACCEPTED if blank?(value) && values.empty?

      raise ArgumentError, "#{approval? ? 'An approval' : 'A page to visit'} takes no answer."
    end

    def given_values(value, values)
      value = permitted(value) if value.respond_to?(:permit)
      given = case value
              when nil, Hash then value.to_h
              else
                unless fields.one?
                  raise ArgumentError, "The question asks for #{listed(fields.map(&:name), 'and')}: give each by name."
                end

                { fields.first.name => value }
              end
      given.merge(values).transform_keys(&:to_s)
    end

    # The values of +params+, such as the ActionController::Parameters a
    # form sends, that the question asks for.
    def permitted(params)
      params.permit(*fields.map { |field| field.type == 'array' ? { field.name => [] } : field.name }).to_h
    end

    def content_from(given)
      fields.each_with_object({}) do |field, content|
        answer = value_for(field, given[field.name.to_s])
        answer = field.default if answer.nil?
        raise ArgumentError, "#{label(field)} needs an answer." if answer.nil? && field.required?

        content[field.name.to_s] = answer unless answer.nil?
      end
    end

    def value_for(field, value)
      value = trimmed(value)
      return if blank?(value)

      typed(field, value).tap { |typed| offered(field, typed) }
    end

    def typed(field, value)
      value = parsed(field, value) if value.is_a?(String)
      value = typed_items(field, value) if value.is_a?(Array)
      value = value.to_s if value.is_a?(Symbol) && field.type == 'string'
      return value if of_type?(field, value)

      raise ArgumentError, "#{label(field)} takes #{TYPES.fetch(field.type)}."
    end

    def of_type?(field, value)
      return false unless CLASSES.fetch(field.type, [Object]).any? { |kind| value.is_a?(kind) }

      field.type != 'number' || value.finite?
    end

    def typed_items(field, values)
      type = @params.dig('requestedSchema', 'properties', field.name.to_s, 'items', 'type')
      return values if type == 'array'

      item = field.dup
      item.type = type
      values.map { |value| typed(item, value) }
    end

    def parsed(field, text)
      case field.type
      when 'integer' then Integer(text, 10)
      when 'number' then Float(text)
      when 'boolean' then BOOLEANS.fetch(text.downcase, text)
      when 'array' then [text]
      else text
      end
    rescue ArgumentError
      text
    end

    def offered(field, value)
      return unless field.choices

      Array(value).each do |choice|
        next if field.choices.include?(choice)

        raise ArgumentError, "#{choice.inspect} is not one of the choices: #{listed(field.choices, 'or')}."
      end
    end

    def trimmed(value)
      case value
      when String then value.strip
      when Array then value.map { |item| trimmed(item) }.reject { |item| blank?(item) }
      else value
      end
    end

    def blank?(value)
      value.nil? || (value.respond_to?(:empty?) && value.empty?) || (value.is_a?(String) && value.strip.empty?)
    end

    def label(field)
      field.title || (fields.one? ? 'The question' : humanized(field.name))
    end

    def humanized(name)
      words = name.to_s.gsub(/([a-z\d])([A-Z])|([A-Z])([A-Z][a-z])/, '\\1\\3 \\2\\4').split(/[\s_-]+/)
      text = words.map { |word| word == word.upcase ? word : word.downcase }.join(' ')
      text.sub(/\A./, &:upcase)
    end

    def listed(words, conjunction)
      return words.join(" #{conjunction} ") if words.size < 3

      "#{words[0..-2].join(', ')}, #{conjunction} #{words.last}"
    end

    def fields_from(schema)
      required = Array(schema['required'])
      schema.fetch('properties', {}).map do |name, property|
        titled = titled_choices(property)
        Field.new(name: name.to_sym, type: property['type'], title: property['title'],
                  description: property['description'], required: required.include?(name),
                  choices: titled&.map(&:first), default: property['default'], choice_titles: titled&.to_h)
      end
    end

    def titled_choices(property)
      listed = property['enum'] ? property : property['items'].to_h
      titled = listed['enum'] ? named(listed['enum'], Array(listed['enumNames'])) : options(property)
      titled unless titled.empty?
    end

    def named(values, names)
      values.each_with_index.map { |value, index| [value, names[index] || value] }
    end

    def options(property)
      Array(property['oneOf'] || property.dig('items', 'anyOf')).map { |o| [o['const'], o['title'] || o['const']] }
    end

    def inspect_attributes
      { id:, message:, url:, approval: (true if approval?), tool_call: (tool_call.name if approval?),
        fields: fields.map(&:name) }
    end
  end
end
