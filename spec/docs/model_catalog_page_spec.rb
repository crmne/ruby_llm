# frozen_string_literal: true

require 'spec_helper'
require 'yaml'
require_relative '../../tasks/support/model_catalog_page'

RSpec.describe 'the Available Models page', type: :task do
  it 'loads the catalog\'s stylesheet and script, in a full page load' do
    page = ModelCatalogPage.new(RubyLLM.models.all.first(3)).render
    front_matter = YAML.safe_load(page[/\A---\n(.*?)\n---\n/m, 1])

    expect(front_matter).to include('stylesheets' => ['/assets/css/model-catalog.css'],
                                    'scripts' => ['/assets/js/model-catalog.js'],
                                    'turbo' => false)
  end
end
