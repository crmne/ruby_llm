# frozen_string_literal: true

require 'spec_helper'
require 'yaml'
require_relative '../../tasks/support/model_catalog_page'

RSpec.describe 'the Available Models page', type: :task do
  let(:settings) do
    YAML.load_file(File.expand_path('../../.rdocpress.yml', __dir__)).dig('pages', 'docs/reference/available-models.md')
  end

  it 'renders the catalog as HTML that RDoc passes through' do
    page = ModelCatalogPage.new(RubyLLM.models.all.first(3)).render

    expect(page).to start_with("<div>\n<div class=\"model-catalog\" data-model-catalog>")
    expect(page).not_to include('{%')
  end

  it 'spans the full width, without the sidebar' do
    expect(settings).to include('layout' => 'page')
  end

  it 'loads the catalog\'s stylesheet and script, in a full page load' do
    expect(settings).to include('stylesheets' => ['assets/css/model-catalog.css'],
                                'scripts' => ['assets/js/model-catalog.js'],
                                'turbo' => false)
  end
end
