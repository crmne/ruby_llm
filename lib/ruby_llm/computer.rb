# frozen_string_literal: true

module RubyLLM
  # A native computer tool backed by a display your application controls.
  # The driver implements +width+, +height+, +screenshot+ and +perform(action, **options)+.
  # Give each chat its own isolated display and reject actions outside
  # the task in the driver.
  #
  #   computer = RubyLLM::Computer.new(driver)
  #   chat.with_tools(computer).ask("Open the filters", with: driver.screenshot)
  class Computer < Tool
    # Computer actions are particularly sensitive to execution order because
    # they operate on a shared, changing environment.
    # Run each computer call on its own so another tool in the same
    # round can't change the screen between an action and its screenshot.
    exclusive

    # To avoid consuming too much of the model's context window, the file
    # store truncates long tool results and provides a file reference instead.
    # However, computer tool results need to be sent back to the model in full.
    # So we opt out of the file store's text truncation behaviour for this tool.
    inline_limit false

    # Creates a tool for the display controlled by +driver+. Its +width+ and
    # +height+ report the screenshot size in the pixels used for actions.
    def initialize(driver)
      super()
      @driver = driver
      return if [width, height].all? { |size| size.is_a?(Integer) && size.positive? }

      raise ArgumentError, 'Display dimensions must be positive integers'
    end

    # :stopdoc:
    def width = @driver.width
    def height = @driver.height

    def self.tool_name = 'computer'

    def self.from_tools(tools)
      tool = tools[:computer]
      tool if tool&.computer?
    end

    def computer? # :nodoc:
      true
    end

    def for_call(call, handler:)
      tool = dup
      tool.handler = handler
      tool.confirmation = handler.confirmation_required?(call)
      tool
    end

    def requires_approval?(tool_call = nil)
      @confirmation || super
    end

    def approval_resolver
      super unless @confirmation
    end

    def call(tool_call: nil, **)
      raise Error, 'The computer needs a native tool call' unless @handler && tool_call

      @handler.perform(self, tool_call)
    end

    def perform(action, **)
      @driver.perform(action, **)
    end

    def screenshot
      image = @driver.screenshot
      raise Error, 'The driver must return an image attachment' unless image.is_a?(Attachment) && image.image?

      image
    end

    def url
      @driver.url if @driver.respond_to?(:url)
    end

    protected

    attr_writer :handler, :confirmation
  end
end
