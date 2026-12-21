# frozen_string_literal: true

module RubyLLM
  module TestHelper
    # Raised when a test that called TestHelper#prevent_stray_requests makes
    # a request nothing stubs. It descends from Exception, not
    # StandardError, so an application's <tt>rescue RubyLLM::Error</tt> or
    # <tt>rescue => e</tt> cannot swallow it and pass the test.
    class StrayRequestError < Exception
    end
  end
end
