# frozen_string_literal: true

require 'delegate'
require 'schematist'

module RubyLLM
  class Parameter # :nodoc:
    attr_reader :name, :type, :description, :required

    def initialize(name, type: 'string', description: nil, required: true)
      @name = name
      @type = type
      @description = description
      @required = required
    end
  end

  # A Tool is an action an AI model can call during a chat. Subclasses
  # describe themselves with ::description, declare their arguments, and
  # implement #execute:
  #
  #   class Weather < RubyLLM::Tool
  #     description "Gets current weather for a location"
  #
  #     def execute(latitude:, longitude:)
  #       response = Faraday.get "https://api.open-meteo.com/v1/forecast",
  #                              latitude: latitude, longitude: longitude,
  #                              current: "temperature_2m,wind_speed_10m"
  #       JSON.parse(response.body)
  #     end
  #   end
  #
  #   chat.with_tools(Weather).ask "What's the weather in Berlin?"
  #
  # When no parameters are declared, the argument schema is inferred from
  # #execute's keyword arguments: required keywords become required string
  # parameters and optional keywords become optional ones. Use ::parameter
  # or ::parameters when arguments need explicit types, descriptions, or
  # structure.
  class Tool
    include Support::Rescuable

    KEYWORD_PARAMETER_KINDS = %i[keyreq key].freeze # :nodoc:
    TOOL_CALL_KEYWORD = :tool_call # :nodoc:
    ASKING = :ruby_llm_tool_asking # :nodoc:
    HALT = :ruby_llm_tool_halt # :nodoc:

    # A result that ends the turn, from #halt.
    Halt = Data.define(:content) # :nodoc:

    # The first result of a background call, which says the call is going.
    BackgroundResult = Data.define(:content) # :nodoc:
    RESUMING = :ruby_llm_tool_resuming # :nodoc:

    DUPED_INHERITED_CONFIG = {
      :@declared_parameters => {},
      :@provider_options => {}
    }.freeze
    COPIED_INHERITED_CONFIG = %i[
      @description
      @namespace
      @namespace_description
      @parameters_schema_definition
      @requires_approval
      @approval_resolver
      @deferred
      @exclusive
      @background
      @max_run_time
      @inline_limit
      @timeout
    ].freeze
    HTML_ESCAPES = /\\\\|\\u00(?:26|3c|3e)/i
    private_constant :DUPED_INHERITED_CONFIG, :COPIED_INHERITED_CONFIG, :HTML_ESCAPES

    ##
    # :singleton-method: rescue_from
    # :call-seq: rescue_from(*exception_classes, with: nil, &block)
    #
    # Registers a handler for exceptions a call raises when a chat runs
    # the tool, from #execute, #resume, or a #call the tool overrides. Name
    # the handler with +with:+ or pass a block; either runs on the tool
    # instance. The handler's return value becomes the call's result, as
    # if #execute had returned it, so the model reads it and the chat
    # goes on. Re-raise inside a handler to stop the chat with the
    # exception, as an unhandled one does. Handlers only run for calls a
    # chat makes. Calling #call or #execute yourself is supported and
    # runs without handlers, so exceptions reach you.
    #
    #   class ApplicationTool < RubyLLM::Tool
    #     rescue_from StandardError, with: :report_failure
    #
    #     rescue_from Faraday::Error do |error|
    #       { error: "The service didn't answer (#{error.class.name.split("::").last}). Try again later." }
    #     end
    #
    #     private
    #
    #     def report_failure(error)
    #       Rails.error.report(error, context: { tool: name })
    #       { error: "This tool failed unexpectedly. Trying the same call again won't help." }
    #     end
    #   end
    #
    # Handlers are searched in reverse declaration order, a class's own
    # before its parent's, so the last matching one wins. Subclasses use
    # their parents' handlers, including ones declared after the subclass,
    # so a handler on Tool itself also covers RubyLLM's own tools, such as
    # CodeExecution. Declare handlers for a server's tools on its MCP
    # class. A question from Tool#ask and a cancelled chat never reach a
    # handler.
    #
    # Exception classes may be named as Strings, which defers constant
    # lookup until an exception is raised. A class that can never match a
    # StandardError, such as Interrupt, raises ArgumentError.

    class << self
      attr_reader :parameters_schema_definition, :approval_resolver, :namespace_description # :nodoc:

      # Opens the questions of the call a chat makes of +tool+, with
      # +input+, the answers Chat saved for it, so the call and its
      # ::rescue_from handler ask in turn and each reads its answers when
      # the call runs again.
      def asking(tool, input) # :nodoc:
        previous = Fiber[ASKING]
        Fiber[ASKING] = { 'input' => input, 'asked' => 0, 'tool' => tool }
        yield
      ensure
        Fiber[ASKING] = previous
      end

      def inherited(subclass) # :nodoc:
        super
        DUPED_INHERITED_CONFIG.each do |ivar, default|
          value = instance_variable_defined?(ivar) ? instance_variable_get(ivar) : default
          subclass.instance_variable_set(ivar, value.dup)
        end

        COPIED_INHERITED_CONFIG.each do |ivar|
          subclass.instance_variable_set(ivar, instance_variable_get(ivar))
        end
      end

      # Returns the name the model calls this tool by, derived from the class
      # name: underscored, reduced to ASCII, with a trailing "_tool" removed.
      # Override this method to choose a different name.
      #
      #   WeatherLookup.tool_name  # => "weather_lookup"
      #
      def tool_name
        return @tool_name if @tool_name

        normalized = name.to_s.dup.force_encoding('UTF-8').unicode_normalize(:nfkd)
        ascii_name = normalized.encode('ASCII', replace: '').gsub(/[^a-zA-Z0-9_-]/, '-')
        derived = Support::Utils.underscore(ascii_name).delete_suffix('_tool')
        @tool_name = derived if name
        derived
      end

      # :call-seq:
      #   description(text) -> text
      #   description -> string or nil
      #
      # Sets the description the model sees for this tool, or returns the
      # current description when called without an argument.
      #
      #   class Weather < RubyLLM::Tool
      #     description "Gets current weather for a location"
      #   end
      #
      def description(text = nil)
        return @description unless text

        @description = text
      end

      # Puts the tool in a namespace, or returns its namespace. Tools in
      # different namespaces can share a name. +description:+ tells the
      # model what the namespace's tools are for, on APIs that describe
      # namespaces. Pass +nil+ to remove an inherited namespace.
      #
      #   class CustomerLookup < RubyLLM::Tool
      #     namespace "crm", description: "Customer records and orders"
      #   end
      #
      # A native client toolset, such as Anthropic's computer toolset, calls
      # the tools in its own namespace:
      #
      #   class Screenshot < RubyLLM::Tool
      #     namespace "computer"
      #   end
      def namespace(value = (get = true), description: nil)
        return @namespace if get

        @namespace = value&.to_s
        @namespace_description = description
        @namespace
      end

      # Declares a parameter for the tool. +options+ accepts +type:+
      # (defaults to <tt>'string'</tt>), +description:+, and +required:+
      # (defaults to +true+).
      #
      #   class Distance < RubyLLM::Tool
      #     description "Calculates distance between two cities"
      #     parameter :origin, description: "Origin city name"
      #     parameter :destination, description: "Destination city name"
      #     parameter :units, type: :string, description: "metric or imperial", required: false
      #   end
      #
      def parameter(name, **)
        declared_parameters[name] = Parameter.new(name, **)
      end

      def declared_parameters # :nodoc:
        @declared_parameters ||= {}
      end

      # Sets the JSON Schema for the tool's arguments. Accepts a schema hash,
      # a Schematist::Schema class or instance, or a block written in the
      # schematist DSL. Returns +self+.
      #
      #   class Scheduler < RubyLLM::Tool
      #     description "Books a meeting"
      #
      #     parameters do
      #       object :window, description: "Time window to reserve" do
      #         string :start, description: "ISO8601 start time"
      #         string :finish, description: "ISO8601 end time"
      #       end
      #       array :participants, of: :string
      #     end
      #   end
      #
      # Raises ArgumentError when called without a schema or a block.
      def parameters(schema = nil, &block)
        if schema.nil? && block.nil?
          raise ArgumentError, 'parameters requires a schema or a block; declare single arguments with parameter'
        end

        @parameters_schema_definition = SchemaDefinition.new(schema:, block:)
        self
      end

      # Declares that this tool must be approved before it executes. The
      # conversation loop pauses the tool call until a decision is recorded with
      # Chat#approve or Chat#decline, so Chat#complete returns cleanly and
      # can be called again once the decision exists. In Rails the decision
      # persists on the tool call record and survives process restarts.
      #
      #   class IssueRefund < RubyLLM::Tool
      #     requires_approval
      #
      #     def execute(order_id:)
      #       Refunds.issue!(order_id)
      #     end
      #   end
      #
      # Pass a block to resolve the decision yourself instead of using the
      # recorded one. The block receives the ToolCall and returns +true+ to
      # execute, +false+ to deny, or +nil+ while the decision is pending.
      #
      # The block never runs at class definition. The loop consults it
      # whenever it needs the decision, which can be several times while
      # the call is pending, including after a crashed job resumes, so
      # write it as an idempotent read. If it also creates the approval
      # request, make that a find-or-create.
      #
      #   requires_approval { |tool_call| Approvals.status(tool_call.id) }
      #
      def requires_approval(&resolver)
        @requires_approval = true
        @approval_resolver = resolver
      end

      def requires_approval? # :nodoc:
        @requires_approval || false
      end

      # Declares that this tool runs by itself. When a chat runs a round of
      # tool calls concurrently (see Chat#with_tool_options), an exclusive
      # call waits for the calls before it to finish, and the calls after
      # it wait for it, while the other tools still run in parallel. Use it
      # for tools that share state, such as a browser page. When an
      # exclusive call waits for an approval or a Task, the calls after it
      # stay pending until it finishes.
      #
      #   class BrowserClick < RubyLLM::Tool
      #     exclusive
      #   end
      #
      def exclusive
        @exclusive = true
      end

      # Returns whether this tool was declared with ::exclusive.
      def exclusive?
        @exclusive || false
      end

      # Declares that the model keeps working while a call to this tool
      # runs. When #execute returns a Task, the chat tells the model the
      # call is running and goes on: the model can call other tools, answer
      # the person, or wait. Each later round resumes the call with
      # #resume, and the model gets the result once it has one. On a
      # provider that can't take a call's result later, the call pauses the
      # chat as any Task does. A model the provider doesn't run async tools
      # on rejects the request instead.
      #
      #   class RunTests < RubyLLM::Tool
      #     background
      #     description "Runs the test suite"
      #
      #     def execute(tool_call:)
      #       build = CI.start(key: tool_call.id)
      #       RubyLLM::Task.new(status_message: "Build #{build.id} started", data: { "build_id" => build.id })
      #     end
      #
      #     def resume(task, **)
      #       build = CI.find(task.data["build_id"])
      #       build.finished? ? build.summary : task
      #     end
      #   end
      #
      def background
        @background = true
      end

      # Returns whether this tool was declared with ::background.
      def background?
        @background || false
      end

      # Seconds a run of this tool may take before a persisted chat treats
      # it as crashed, overriding Configuration#max_run_time.
      def max_run_time(seconds = nil) # :nodoc:
        @max_run_time = seconds if seconds
        @max_run_time
      end

      # :call-seq:
      #   provider_options(options) -> self
      #   provider_options -> hash
      #
      # Sets provider-specific metadata, such as Anthropic's +cache_control+
      # hints, merged verbatim into the tool payload sent to the provider.
      # Without an argument, returns the current options.
      #
      #   provider_options cache_control: { type: "ephemeral" }
      #
      # Raises ArgumentError if +options+ is +nil+.
      def provider_options(options = (get = true))
        return @provider_options ||= {} if get
        raise ArgumentError, 'provider_options does not accept nil' if options.nil?

        @provider_options = options.to_h
        self
      end

      # Keeps this tool's definition out of the model's context until the
      # provider's tool search loads it. Pass +defer: false+ to
      # Chat#with_tools to offer it up front in one chat. See
      # Chat#deferred_tools.
      #
      #   class DeepResearch < RubyLLM::Tool
      #     description "Runs a multi-step web investigation"
      #     defer
      #   end
      #
      def defer
        @deferred = true
      end

      def deferred? # :nodoc:
        @deferred || false
      end

      # :call-seq:
      #   inline_limit(characters) -> characters
      #   inline_limit(false) -> false
      #   inline_limit -> characters, false, or nil
      #
      # Sets how many characters this tool's results may have and still go
      # to the model whole. In a chat with a file store, a longer result is
      # saved as a file, and the model gets its start and the file's path.
      # It overrides the chat's own limit (see Chat#with_file_store).
      # +false+ always sends results whole, for tools that already return
      # what they find in pages. Without an argument,
      # returns the declared value, or +nil+.
      #
      #   class ExportOrders < RubyLLM::Tool
      #     inline_limit 50_000
      #   end
      #
      def inline_limit(characters = (get = true))
        return @inline_limit if get
        unless characters == false || (characters.is_a?(Integer) && characters.positive?)
          raise ArgumentError, 'inline_limit takes a positive number of characters or false'
        end

        @inline_limit = characters
      end

      # :call-seq:
      #   timeout(seconds) -> seconds
      #   timeout(false) -> false
      #   timeout -> seconds, false, or nil
      #
      # Sets how many seconds a call to this tool may run when a chat runs
      # it. Past that, the call is stopped the way Chat#cancel stops one,
      # and the model gets an error result saying it timed out and may have
      # partly run, unless a ::rescue_from handler for ToolTimeoutError
      # returns another. It overrides the chat's own timeout (see
      # Chat#with_tool_options); +false+ lets the tool run without one.
      # Without an argument, returns the declared value, or +nil+.
      #
      #   class Weather < RubyLLM::Tool
      #     timeout 10
      #   end
      #
      def timeout(seconds = (get = true))
        return @timeout if get
        unless seconds == false || Tool.timeout?(seconds)
          raise ArgumentError, 'timeout takes a positive number of seconds or false'
        end

        @timeout = seconds
      end

      def timeout?(seconds) # :nodoc:
        seconds.is_a?(Numeric) && seconds.real? && seconds.finite? && seconds.positive?
      end

      def split_result(result) # :nodoc:
        case result
        when Attachment then ['', [result]]
        when Array then split_array_result(result)
        when MCP::Result then split_result(result.content)
        else [result_content(result), []]
        end
      end

      private

      def split_array_result(result)
        parts = result.flatten.compact
        return [result_content(result), []] if parts.none?(Attachment)

        texts, attachments = parts.partition { |part| part.is_a?(String) }
        unless attachments.all?(Attachment)
          raise ArgumentError, 'Tool results mixing attachments can only contain Strings and RubyLLM::Attachments'
        end

        [texts.join("\n\n"), attachments]
      end

      def result_content(result)
        case result
        when String then result
        when Hash, Array, SearchResults then json_without_html_escapes(result)
        else result.to_s
        end
      end

      # Active Support's to_json escapes &, < and > for HTML pages. Turning
      # only those escapes back into characters leaves everything else
      # to_json wrote as it was. An escaped backslash matches first, so the
      # text after it is never read as an escape.
      def json_without_html_escapes(result)
        result.to_json.gsub(HTML_ESCAPES) { |escape| escape == '\\\\' ? escape : escape[2..].hex.chr }
      end
    end

    # Returns the name the model calls this tool by, delegating to
    # ::tool_name. Override either one to choose a different name.
    #
    #   WeatherLookup.new.name  # => "weather_lookup"
    #
    def name
      self.class.tool_name
    end

    # Returns the tool's namespace, or +nil+ when it has none. See
    # ::namespace.
    def namespace
      self.class.namespace
    end

    def namespace_description # :nodoc:
      self.class.namespace_description
    end

    def qualified_name # :nodoc:
      namespace ? "#{namespace}_#{name}" : name
    end

    def computer? # :nodoc:
      false
    end

    # Returns the tool description declared on the class with ::description.
    def description
      self.class.description
    end

    # Returns whether +tool_call+ must be approved before it runs: whether
    # this tool was declared with ::requires_approval. A subclass may
    # override it to decide from the call's arguments.
    def requires_approval?(tool_call = nil) # rubocop:disable Lint/UnusedMethodArgument
      self.class.requires_approval?
    end

    def approval_resolver # :nodoc:
      self.class.approval_resolver
    end

    # Returns whether this tool runs by itself in a concurrent round of
    # tool calls: whether its class was declared with ::exclusive.
    def exclusive?
      self.class.exclusive?
    end

    # Returns whether the model keeps working while a call to this tool
    # runs: whether its class was declared with ::background.
    def background?
      self.class.background?
    end

    # Returns the limit declared on the class with ::inline_limit: a number
    # of characters, +false+, or +nil+ to use the chat's.
    def inline_limit
      self.class.inline_limit
    end

    def max_run_time # :nodoc:
      self.class.max_run_time
    end

    # Returns the timeout declared on the class with ::timeout: a number of
    # seconds, +false+, or +nil+ to use the chat's.
    def timeout
      self.class.timeout
    end

    def declared_parameters # :nodoc:
      self.class.declared_parameters
    end

    # Returns the provider-specific tool metadata declared on the class.
    def provider_options
      self.class.provider_options
    end

    # Keeps this tool, and no other of its class, out of the model's
    # context until tool search loads it, as ::defer does for the class.
    # Returns +self+. Chat#with_tools and Chat#with_mcp take +defer:+ to
    # decide for every tool they register instead.
    #
    #   chat.with_tools(CurrentTime.new, *connector_tools.map(&:defer))
    #
    def defer
      @deferred = true
      self
    end

    # Returns whether this tool waits to be found by tool search: whether
    # it was deferred with #defer, or its class with ::defer.
    def deferred?
      @deferred || self.class.deferred?
    end

    class Deferred < SimpleDelegator # :nodoc:
    end

    class Flattened < SimpleDelegator # :nodoc:
      def self.wrap(tool)
        return Deferred.new(new(tool.__getobj__)) if tool.is_a?(Deferred)

        new(tool)
      end

      def name = __getobj__.qualified_name
      def namespace = nil
      def qualified_name = name
    end

    # Returns the JSON Schema for the tool's arguments, whether declared
    # explicitly or inferred from the +execute+ signature.
    def parameters_schema
      return @parameters_schema if defined?(@parameters_schema)

      @parameters_schema = begin
        definition = self.class.parameters_schema_definition
        if definition&.present?
          definition.json_schema
        elsif declared_parameters.any?
          SchemaDefinition.from_parameters(declared_parameters)&.json_schema
        else
          SchemaDefinition.from_parameters(inferred_parameters, allow_empty: true)&.json_schema
        end
      end
    end

    # Runs the tool with keyword arguments, validating them against the
    # #execute signature before invoking it. RubyLLM supplies +tool_call:+
    # when the call comes from a chat; pass it yourself only when you need
    # the ToolCall in a direct invocation.
    #
    #   Weather.new.call(latitude: 52.52, longitude: 13.405)
    #
    def call(tool_call: nil, **arguments)
      normalized_args = arguments.transform_keys(&:to_sym)
      validation_error = validate_keyword_arguments(normalized_args)
      return { error: "Invalid tool arguments: #{validation_error}" } if validation_error

      RubyLLM.logger.debug { "Tool #{name} called with: #{normalized_args.inspect}" }
      normalized_args[TOOL_CALL_KEYWORD] = tool_call if execute_accepts_tool_call?
      result = asking { halting { execute(**normalized_args) } }
      RubyLLM.logger.debug { "Tool #{name} returned: #{result.inspect}" }
      result
    end

    # Asks the person who runs the chat +message+ while #execute runs, and
    # returns their answer. The call pauses until they answer (see
    # Chat#pending_questions), then #execute runs again from the top, and
    # this time +ask+ returns the answer:
    #
    #   def execute(destination:)
    #     seat = ask("Window or aisle?", choices: %w[window aisle]) or return "No seat chosen."
    #     Flights.book!(destination, seat:)
    #   end
    #
    # Code before +ask+ runs again too, so make it safe to repeat: ask
    # first, then act. A call may ask several questions, one after
    # another, and each run asks them in the same order. An answer
    # reaches only the question it was given to: when a run asks
    # something else in its place, such as after skipping a question or
    # with other choices, the call pauses on the new question, and the
    # questions after it are asked again.
    #
    # Without options, +ask+ takes free text and returns the String. With
    # +choices:+ it returns the one the person picked, as a String: a
    # choice given as +17+ comes back as <tt>"17"</tt>. With a block, it
    # asks for the fields the block declares, in the DSL of
    # Tool.parameters, and returns their values by name. With +url:+, it
    # asks the person to visit a page, such as to connect an account, and
    # returns +true+ once they say they did.
    #
    # A Hash of +choices:+ gives each value the title to show for it, and
    # +ask+ returns the value. A value whose title is +nil+ is shown as
    # itself.
    #
    #   ask("Which card?", choices: { "17" => "River bank", "42" => "Money bank" }) # => "42"
    #
    #   passenger = ask("Who is flying?") do
    #     string :name, description: "As on the passport"
    #     integer :age, required: false
    #   end
    #   passenger # => {name: "Ada Lovelace", age: 36}
    #
    #   ask("Connect your calendar", url: authorization_url)
    #
    # Returns +nil+ when the person declines. Outside a chat, nothing can
    # pause the call, so +ask+ raises InputRequiredError. Raises
    # ArgumentError when given more than one of +choices:+, +url:+, and a
    # block.
    def ask(message, choices: nil, url: nil, &fields)
      if [choices, url, fields].compact.size > 1
        raise ArgumentError, 'ask takes choices:, url:, or a block of fields: one kind of answer at a time'
      end

      state = (Fiber[ASKING] ||= { 'input' => nil, 'asked' => 0 })
      index = state['asked']
      state['asked'] += 1
      input = state['input'] || {}
      requests = Array(input['requests'])
      schema = SchemaDefinition.new(block: fields).json_schema if fields
      question = Question.asked(index, message, choices:, url:, schema:)
      stored = answered_as(requests[index], question)
      return stored.asked_answer(fields) if stored

      asked = requests.first(index).map { |data| Question.from_h(data) }
      raise InputRequiredError.new(name, input.merge('requests' => [*asked, question]))
    end

    # Runs the tool with the arguments chosen by the model. Subclasses must
    # implement this method; the base implementation raises
    # NotImplementedError. The return value is sent back to the model.
    # Return a Hash like <tt>{ error: "..." }</tt> to report a recoverable
    # failure.
    #
    # Declare an optional +tool_call:+ keyword to receive the ToolCall being
    # executed. The keyword is reserved: it never appears in the tool's
    # argument schema and is filled in by RubyLLM, not by the model.
    #
    #   def execute(query:, tool_call: nil)
    #     AuditLog.create!(tool_call_id: tool_call&.id)
    #     Search.run(query)
    #   end
    #
    def execute(...)
      raise NotImplementedError, 'Subclasses must implement #execute'
    end

    # Carries on a call that paused on +task+, the Task #execute returned,
    # with the call's +arguments+. Each Chat#complete calls it once for
    # every paused call of the round. Return the call's result to finish
    # it, or a Task, +task+ itself or a new one, to keep it paused. Tools
    # that return a Task must implement this method; the base
    # implementation raises NotImplementedError. If #resume calls #ask,
    # the answer runs #resume again with the same task.
    #
    #   def resume(task, **)
    #     envelope = Signatures.find(task.data["envelope_id"])
    #     envelope.signed? ? "Signed on #{envelope.signed_on}" : task
    #   end
    #
    def resume(task, **arguments)
      raise NotImplementedError, "#{self.class} returned a Task, so it must implement #resume"
    end

    # Returns the Task that +tool_call+ paused on, from +state+, the Hash
    # Task#to_h returned. Override it to return a Task subclass.
    #
    #   def task(state, tool_call: nil)
    #     SignatureTask.load(state, tool_call:)
    #   end
    #
    def task(state, tool_call: nil)
      Task.load(state, tool_call:)
    end

    def resume_call(state, arguments, tool_call:) # :nodoc:
      return answered(state, arguments, tool_call:) unless state.key?('task')

      halting { resume(task(state, tool_call:), **arguments.transform_keys(&:to_sym)) }
    end

    # Ends the turn with +result+ as this call's result: the model is not
    # asked to respond once the round's other calls finish. It stops
    # #execute where it is called, so call it, or return it, when the tool
    # has said the last word, such as filing a ticket a triage turn exists
    # for. The result reaches the conversation as any other, and the next
    # Chat#ask starts a new turn. See Chat#complete?.
    #
    #   def execute(category:)
    #     ticket.update!(category:)
    #     halt "Filed as #{category}"
    #   end
    #
    def halt(result = nil)
      throw HALT, Halt.new(result)
    end

    # Reports what the tool is doing while #execute runs, so an application
    # can show it before the result arrives. Chat#after_tool_progress
    # callbacks receive it as a Progress. Pass +value:+ and +total:+ when
    # you can count the work. Outside a chat, the report goes nowhere.
    #
    #   def execute(url:)
    #     progress "Downloading #{File.basename(url)}"
    #     pages = Scanner.pages(url)
    #     pages.each_with_index.map do |page, index|
    #       progress "Reading page #{index + 1} of #{pages.size}", value: index + 1, total: pages.size
    #       page.text
    #     end.join("\n")
    #   end
    #
    def progress(message = nil, value: nil, total: nil)
      Support::ProgressReporter.report(Progress.new(value:, total:, message:))
      nil
    end

    protected

    def validate_keyword_arguments(arguments) # :nodoc:
      required_keywords, optional_keywords, accepts_extra_keywords = execute_keyword_signature

      argument_keys = arguments.keys
      missing_keyword = (required_keywords - argument_keys).first
      return "missing keyword: #{missing_keyword}" if missing_keyword
      return nil if accepts_extra_keywords

      unknown_keyword = (argument_keys - (required_keywords + optional_keywords)).first
      return "unknown keyword: #{unknown_keyword}" if unknown_keyword

      nil
    end

    # A call's questions are counted from its start; one resumed keeps the
    # answers it was given (#answered), and a call it makes of another tool
    # neither sees them nor moves its count.
    # A fresh Hash each time: fibers inherit their parent's storage, and
    # parallel calls mustn't share a count.
    def halting(&) # :nodoc:
      catch(HALT, &)
    end

    # The call a chat makes of a tool takes the questions Tool.asking
    # opened for it, which its handler then shares.
    def asking # :nodoc:
      previous = Fiber[ASKING]
      input = Fiber[RESUMING]
      Fiber[RESUMING] = nil
      Fiber[ASKING] = previous&.delete('tool') == self ? previous : { 'input' => input, 'asked' => 0 }
      yield
    ensure
      Fiber[ASKING] = previous
    end

    # Runs a call again that paused on its questions (#ask), now answered or
    # declined, with +input+, the state Chat saved for it.
    def answered(input, arguments, tool_call:) # :nodoc:
      Fiber[RESUMING] = input
      call(**arguments, tool_call:)
    ensure
      Fiber[RESUMING] = nil
    end

    # The question +data+ stored, when it was answered and asks what
    # +question+ asks.
    def answered_as(data, question) # :nodoc:
      stored = Question.from_h(data) if data
      stored if stored&.answered? && stored.asks?(question)
    end

    def execute_accepts_tool_call? # :nodoc:
      method(:execute).parameters.any? do |kind, name|
        name == TOOL_CALL_KEYWORD && KEYWORD_PARAMETER_KINDS.include?(kind)
      end
    end

    def execute_keyword_signature # :nodoc:
      keyword_signature = method(:execute).parameters.reject { |_, name| name == TOOL_CALL_KEYWORD }
      required_keywords = keyword_signature.filter_map { |kind, name| name if kind == :keyreq }
      optional_keywords = keyword_signature.filter_map { |kind, name| name if kind == :key }
      accepts_extra_keywords = keyword_signature.any? { |kind, _| kind == :keyrest }

      [required_keywords, optional_keywords, accepts_extra_keywords]
    end

    def inferred_parameters # :nodoc:
      required_keywords, optional_keywords, = execute_keyword_signature

      (required_keywords + optional_keywords).to_h do |name|
        [name, Parameter.new(name, required: required_keywords.include?(name))]
      end
    end

    class SchemaDefinition # :nodoc:
      def self.from_parameters(parameters, allow_empty: false)
        return nil if parameters.nil? || (parameters.empty? && !allow_empty)

        properties = parameters.to_h do |name, param|
          schema = {
            type: map_type(param.type),
            description: param.description
          }.compact

          schema[:items] = default_items_schema if schema[:type] == 'array'

          [name.to_s, schema]
        end

        required = parameters.select { |_, param| param.required }.keys.map(&:to_s)

        json_schema = {
          type: 'object',
          properties: properties,
          required: required,
          additionalProperties: false,
          strict: true
        }

        new(schema: json_schema)
      end

      def self.map_type(type)
        case type.to_s
        when 'integer', 'int' then 'integer'
        when 'number', 'float', 'double' then 'number'
        when 'boolean' then 'boolean'
        when 'array' then 'array'
        when 'object' then 'object'
        else
          'string'
        end
      end

      def self.default_items_schema
        { type: 'string' }
      end

      def initialize(schema: nil, block: nil)
        @schema = schema
        @block = block
      end

      def present?
        @schema || @block
      end

      def json_schema
        @json_schema ||= RubyLLM::Support::Utils.strip_schema_metadata(
          RubyLLM::Support::Utils.deep_stringify_keys(resolve_schema)
        )
      end

      private

      def resolve_schema
        return resolve_direct_schema(@schema) if @schema
        return build_from_block(&@block) if @block

        nil
      end

      def resolve_direct_schema(schema)
        return extract_schema(schema.to_json_schema) if schema.respond_to?(:to_json_schema)
        return RubyLLM::Support::Utils.deep_dup(schema) if schema.is_a?(Hash)
        if schema.is_a?(Class) && schema.method_defined?(:to_json_schema)
          return extract_schema(schema.new.to_json_schema)
        end

        nil
      end

      def build_from_block(&)
        schema_class = Schematist::Schema.create(&)
        extract_schema(schema_class.new.to_json_schema)
      end

      def extract_schema(schema_hash)
        return nil unless schema_hash.is_a?(Hash)

        schema = schema_hash[:schema] || schema_hash['schema'] || schema_hash
        RubyLLM::Support::Utils.deep_dup(schema)
      end
    end
  end
end
