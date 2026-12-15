# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'the docs Gemfile', type: :task do
  it 'loads bigdecimal, which Liquid 4 requires and Ruby 3.4 no longer bundles' do
    gemfile = Bundler::Dsl.new
    gemfile.eval_gemfile(File.expand_path('../../docs/Gemfile', __dir__))

    expect(gemfile.dependencies.map(&:name)).to include('bigdecimal')
  end
end
