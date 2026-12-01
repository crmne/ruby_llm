# frozen_string_literal: true

unless ENV['SKIP_COVERAGE']
  begin
    require 'undercover/simplecov_formatter'
  rescue LoadError => e
    raise unless e.path == 'undercover/simplecov_formatter'
  end

  SimpleCov.start do
    track_files 'lib/**/*.rb'

    add_filter '/spec/'
    add_filter '/vendor/'
    add_filter '/lib/generators/'
    # Rake tasks are maintainer tooling and are not in spec.files, so they
    # would otherwise be scored as if they shipped. Specs that load one still
    # run; only the report ignores it.
    add_filter '/tasks/'

    enable_coverage :branch

    formatter SimpleCov::Formatter::MultiFormatter.new(
      [
        SimpleCov::Formatter::SimpleFormatter,
        SimpleCov::Formatter::CoberturaFormatter,
        (SimpleCov::Formatter::Undercover if defined?(SimpleCov::Formatter::Undercover))
      ].compact
    )
  end
end
