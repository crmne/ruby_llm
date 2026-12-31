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

      # Provider confirmation needs an explicit decision even when a subclass
      # overrides the approval policy or resolves calls automatically.
      if handler.confirmation_required?(call)
        def tool.requires_approval?(_call = nil) = true
        def tool.approval_resolver = nil
      end
      tool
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

    attr_writer :handler
  end
end
