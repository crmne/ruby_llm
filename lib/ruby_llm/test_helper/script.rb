# frozen_string_literal: true

module RubyLLM
  module TestHelper
    # The scripted results, the requests made, and the stray-request guard,
    # shared across threads because a system test's server and its jobs run
    # in threads of their own.
    module Script # :nodoc:
      @lock = Mutex.new

      class << self
        def stub(operation, results, options = {})
          @lock.synchronize do
            @stubs[operation] = [results.dup, options]
            @recording = true
          end
        end

        def prevent_strays
          @lock.synchronize { @strays_prevented = @recording = true }
        end

        # Requests are kept only during a test that includes the helper, so
        # a suite's other tests don't pile them up.
        def record_requests
          @lock.synchronize { @recording = true }
        end

        def strays_prevented?
          @lock.synchronize { @strays_prevented }
        end

        def clear
          @lock.synchronize do
            @stubs = {}
            @requests = []
            @jobs = {}
            @strays_prevented = false
            @recording = false
          end
        end

        def active?
          @lock.synchronize { !@stubs.empty? || @strays_prevented }
        end

        # The next result for +operation+ and its options, or +nil+ when it
        # isn't stubbed. The last result repeats, so a test that doesn't
        # count requests only names one.
        def next_result(operation)
          @lock.synchronize do
            results, options = @stubs[operation]
            [results.size > 1 ? results.shift : results.first, options] if results
          end
        end

        def record(request)
          @lock.synchronize { @requests << request if @recording }
        end

        def requests
          @lock.synchronize { @requests.dup }
        end

        def remember(job)
          @lock.synchronize { @jobs[job.id] = job }
        end

        def job(id)
          @lock.synchronize { @jobs[id] }
        end
      end

      clear
    end
  end
end
