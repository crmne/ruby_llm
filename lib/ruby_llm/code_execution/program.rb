# frozen_string_literal: true

require 'json'
require 'zlib'

module RubyLLM
  class CodeExecution
    # Runs one program that calls the chat's tools. The sandbox runs in a
    # thread of its own, and the calls the program makes run here, in the
    # thread the +run_code+ call runs in, as the chat runs any other.
    #
    # When every call left waits for a person, the program stops and the
    # +run_code+ call pauses on their questions. The calls that finished
    # are kept with it, so the program then runs again from the top and
    # gets the same results for them without running a tool twice. A
    # program that makes other calls the second time is stopped before any
    # new call runs.
    class Program # :nodoc:
      MAX_CALLS = 1000
      QUIET = 0.25
      DIVERGED = 5
      STATE = 'program'
      STOP = { 'stop' => true }.freeze
      INTERRUPTED = 'This call was interrupted before its result was saved, and may have done its work.'
      CHANGED = 'The code made different calls when it ran again after the user answered, so it was stopped. ' \
                'The calls in completed_calls ran and were not repeated.'
      TOO_MANY = "A program can make at most #{MAX_CALLS} tool calls.".freeze

      Pending = Struct.new(:call, :request, :tool, :order, :due)

      # Returns the calls +state+ holds with the answers a person gave
      # since it was saved.
      def self.entries(state)
        entries = Support::Utils.deep_dup(state&.dig(STATE, 'calls') || [])
        Array(state&.[]('requests')).each do |request|
          entry = entries.find { |candidate| candidate['id'] == request.dig('call', 'id') }
          answer(entry, request) if entry && request['response']
        end
        entries
      end

      def self.answer(entry, request)
        return entry['decision'] = request['response'] if request.dig('params', 'mode') == Question::APPROVAL

        entry.dig('input', 'requests').each do |asked|
          asked['response'] = request['response'] if asked['id'] == request['id']
        end
      end

      def initialize(chat:, tool_call:, tools:, state: nil, progress: nil)
        @chat = chat
        @tool_call = tool_call
        @tools = tools
        @progress = progress
        @resumed = !state.nil?
        @entries = self.class.entries(state)
        @lines_reported = state&.dig(STATE, 'lines').to_i
        @unclaimed = @entries.dup
        @held = []
        @ready = []
        @waiting = []
        @polling = []
        @running = {}
        @arrived = 0
        @errors = []
        @lines = 0
      end

      def seed = Zlib.crc32(@tool_call.id.to_s)

      # Yields the Bridge and a callable for each line of output to
      # the block, which runs the sandbox and returns its result. Returns
      # that result, or raises InputRequiredError when calls wait for a
      # person.
      def run(workspace, &)
        @events = Queue.new
        bridge = Bridge.new(workspace.requests, workspace.replies, @events)
        begin
          supervise_beside(start(bridge, &))
        ensure
          bridge.close
        end
        pause if @stopping && !@diverged
        @result
      end

      # Returns what the report adds for the model: why the program was
      # stopped, the arguments a person changed, and, for a program that
      # failed, the calls that ran.
      def report(failed)
        completed = @entries.select { |entry| entry['reply'] }
        notes = approval_notes
        {
          error: (CHANGED if @diverged),
          approval_notes: (notes if notes.any?),
          completed_calls: (completed.map { |entry| summary(entry) } if (failed || @diverged) && completed.any?)
        }.compact
      end

      def halted? = @entries.any? { |entry| entry['halted'] }

      private

      def start(bridge)
        line = ->(text) { @events << [:line, text] }
        Thread.new do
          @events << [:done, yield(bridge, line)]
        rescue StandardError => e
          @events << [:failed, e]
        end
      end

      def supervise_beside(runner)
        supervise_calls
      ensure
        runner.kill.join
        (@polling + @ready.select(&:due)).each { |pending| @chat.cancel_program_call(pending.call) }
      end

      def supervise_calls
        done = ->(call, result, error) { @events << [:ran, call, result, error] }
        @chat.with_program_calls(done) do |start|
          @start = start
          supervise
        end
      rescue StandardError
        save if @errors.any?
        raise
      end

      def supervise
        touch
        until @done && @running.empty?
          handle_events
          raise @errors.first if @errors.any? && @running.empty?

          advance unless @done || @errors.any?
        end
      end

      def handle_events
        event = @events.pop(timeout: Support::Cancellation::CHECK_INTERVAL)
        Support::Cancellation.check
        while event
          handle(event)
          event = @events.empty? ? nil : @events.pop
        end
      end

      def advance
        poll
        run_ready
        stop_when_quiet unless @stopping || @polling.any? || @running.any?
      end

      # Held calls mean the program skipped one it made before.
      def stop_when_quiet
        return if @held.empty? && @waiting.empty?

        diverged = @held.any?
        stop(diverged:) if quiet_for?(diverged ? DIVERGED : QUIET)
      end

      def handle(event)
        case event
        in Bridge::Request then receive(event)
        in [:ran, call, result, error] then ran(call, result, error)
        in [:line, text] then report_line(text)
        in [:done, result]
          @done = true
          @result = result
        else raise event.last
        end
      end

      def report_line(text)
        @lines += 1
        @progress&.call(text) if @lines > @lines_reported
      end

      def receive(request)
        touch
        return request.reply(STOP) if @stopping

        tool = @tools[request.name]
        return request.reply(error("There is no tool named #{request.name}")) unless tool

        entry = recorded(tool, request.arguments)
        return @held << request if early?(entry)

        @unclaimed.delete_if { |other| other.equal?(entry) }
        entry ||= added(tool, request.arguments)
        return request.reply(error(TOO_MANY)) unless entry

        pair(entry, request)
      end

      def recorded(tool, arguments)
        @unclaimed.find do |entry|
          entry.values_at('name', 'namespace', 'arguments') == [tool.name.to_s, tool.namespace&.to_s, arguments]
        end
      end

      # Nothing runs until the program has made every call that finished
      # again, and nothing new until it has made all the earlier ones: a
      # program that took another path must not change anything more.
      def early?(entry)
        return @unclaimed.any? unless entry

        !entry['reply'] && @unclaimed.any? { |other| other['reply'] }
      end

      def added(tool, arguments)
        return if @entries.size >= MAX_CALLS

        entry = { 'id' => "#{@tool_call.id}/#{@entries.size + 1}", 'name' => tool.name.to_s,
                  'namespace' => tool.namespace&.to_s, 'arguments' => arguments }.compact
        @entries << entry
        entry
      end

      def pair(entry, request)
        if entry['reply'] then request.reply(entry['reply'])
        elsif entry['started'] then request.reply(error(INTERRUPTED))
        else decide(Pending.new(ProgramCall.new(entry), request, @tools[request.name], @arrived += 1))
        end
        release_held
      end

      def release_held
        held = @held
        @held = []
        held.each { |request| receive(request) }
      end

      def decide(pending)
        decision = pending.call.entry['decision']
        return refuse(pending, decision['note']) if decision && decision['action'] != 'accept'

        case @chat.program_call_decision(pending.call, pending.tool, approved: !decision.nil?)
        when nil then @waiting << pending
        when false then refuse(pending, nil)
        else @ready << pending
        end
      end

      def approval_notes = @entries.filter_map { |entry| entry['approval_note'] }

      def note_changed_arguments(call)
        return unless call.entry['decision']&.key?('arguments')

        call.entry['approval_note'] ||=
          "The user approved #{call.name} with changed arguments: #{JSON.generate(call.arguments)}"
      end

      def refuse(pending, note)
        return settle(pending, { 'value' => note }) if note.is_a?(Hash)

        settle(pending, error(note || "The user denied the #{pending.call.name} tool call."))
      end

      def run_ready
        while @ready.any? && room_for?(@ready.first)
          pending = @ready.shift
          pending.call.entry['started'] = true
          note_changed_arguments(pending.call)
          save if @resumed
          @running[pending.call.id] = pending
          @start.call(pending.call)
        end
      end

      # A task that is due again started before whatever waits now.
      def room_for?(pending)
        return worker_free? if pending.due

        unfinished = @running.values + @polling + @waiting.select { |other| other.order < pending.order }
        return unfinished.empty? if pending.tool.exclusive?

        unfinished.none? { |other| other.tool.exclusive? } && worker_free?
      end

      def worker_free?
        workers = @chat.program_workers
        workers.nil? || @running.size < workers
      end

      def ran(call, result, error)
        touch
        pending = @running.delete(call.id)
        return fail_with(call, error) if error

        call.finish
        call.input ? wait_for(pending) : complete(pending, result)
        save if @resumed
      end

      # The call runs again when the application carries the chat on, as a
      # call the model makes does.
      def fail_with(call, error)
        call.entry.delete('started')
        @errors << error
      end

      def wait_for(pending)
        return @waiting << pending if requests(pending.call).any?

        pending.due = now + (@chat.program_task(pending.call).poll_interval || 1)
        @polling << pending
      end

      def complete(pending, result)
        pending.call.entry['halted'] = true if result.is_a?(Tool::Halt)
        settle(pending, reply_for(result))
      end

      def poll
        due, @polling = @polling.partition { |pending| pending.due <= now }
        @ready.unshift(*due)
      end

      def settle(pending, reply)
        pending.call.entry['reply'] = reply
        pending.request.reply(reply)
      end

      # A result that is a JSON object or list reaches the code as data,
      # also when the tool gave its text, as MCP servers do: the code was
      # written before anyone saw which. Everything else is text, since a
      # program cannot see an attachment.
      def reply_for(result)
        result = result.content if result.is_a?(Tool::Halt)
        return { 'value' => result } if [nil, true, false].include?(result) || result.is_a?(Numeric)

        text, attachments = Tool.split_result(result)
        value = attachments.empty? ? parsed(text) : with_file_notes(text, attachments)
        return error(value['error'].to_s) if value.is_a?(Hash) && value.keys == ['error']

        { 'value' => value }
      rescue StandardError => e
        error(e.message)
      end

      def parsed(text)
        value = JSON.parse(text)
        value.is_a?(Hash) || value.is_a?(Array) ? value : text
      rescue JSON::ParserError
        text
      end

      def with_file_notes(text, attachments)
        files = attachments.map { |file| "[#{file.filename}: code cannot read this file]" }
        [text, *files].reject(&:empty?).join("\n\n")
      end

      def error(message) = { 'error' => message }

      def stop(diverged: false)
        @stopping = true
        @diverged = diverged
        [*@held, *(@waiting + @ready).map(&:request)].each { |request| request.reply(STOP) }
        @ready.clear
      end

      def pause
        questions = @waiting.flat_map { |pending| questions_for(pending.call) }
        raise InputRequiredError.new(@tool_call.name, state.merge('requests' => questions))
      end

      def questions_for(call)
        asked = requests(call)
        asked = [{ 'id' => call.id.rpartition('/').last, 'params' => { 'mode' => Question::APPROVAL } }] if asked.empty?
        made = call.to_h.transform_keys(&:to_s)
        asked.map { |data| Question.from_h(data.merge('call' => made), tool_call: @tool_call) }
      end

      def requests(call)
        Array(call.input&.[]('requests')).reject { |request| request['response'] }
      end

      def state
        { STATE => { 'calls' => @entries, 'lines' => [@lines, @lines_reported].max } }
      end

      def save
        @chat.save_program(@tool_call, Support::Utils.deep_dup(state))
      end

      def summary(entry)
        "#{[entry['namespace'], entry['name']].compact.join('_')}(#{JSON.generate(entry['arguments'])[0, 200]})"
      end

      def touch
        @active_at = now
      end

      def quiet_for?(seconds) = now - @active_at >= seconds

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
