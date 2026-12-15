# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::MCP::ResourceTemplate do
  {
    ['file:///{path}', { path: 'docs/README.md' }] => 'file:///docs%2FREADME.md',
    ['file:///{+path}', { path: 'docs/README.md' }] => 'file:///docs/README.md',
    ['file:///{+path}', { path: '50% off' }] => 'file:///50%25%20off',
    ['file:///{+path}', { path: 'a%20b' }] => 'file:///a%20b',
    ['repo://{owner}/{repo}', { owner: 'crmne', repo: 'ruby llm' }] => 'repo://crmne/ruby%20llm',
    ['search{?q,limit}', { q: 'mcp', limit: 5 }] => 'search?q=mcp&limit=5',
    ['items{/id}', { id: 42 }] => 'items/42',
    ['file:///{path}', {}] => 'file:///',
    ['file:///café%20été/{path}/雪', { path: 'déjà vu' }] =>
      'file:///caf%C3%A9%20%C3%A9t%C3%A9/d%C3%A9j%C3%A0%20vu/%E9%9B%AA',
    ['{{name}}', { name: 'x' }] => '{x}',
    ['file:///{path*}', { path: 'README.md' }] => 'file:///README.md',
    ['items{/path*}', { path: %w[a b] }] => 'items/a/b',
    ['items{/path}', { path: %w[a b] }] => 'items/a,b',
    ['search{?tags*}', { tags: %w[x y] }] => 'search?tags=x&tags=y',
    ['id/{id:3}', { id: 'abcdef' }] => 'id/abc',
    ['search{?q,lang}', { q: 'ruby', lang: nil }] => 'search?q=ruby',
    ['search{?q,tags}', { q: 'ruby', tags: [] }] => 'search?q=ruby',
    ['search{?q,lang}', { q: 'ruby', lang: '' }] => 'search?q=ruby&lang=',
    ['item{;id,lang}', { id: 5, lang: '' }] => 'item;id=5;lang',
    ['item{;tags*}', { tags: ['x', ''] }] => 'item;tags=x;tags',
    ['file:///{root}{/dir,name}', { root: 'app', dir: nil, name: 'Gemfile' }] => 'file:///app/Gemfile'
  }.each do |(template, variables), expanded|
    it "expands #{template} with #{variables}" do
      expect(described_class.expand(template, variables)).to eq(expanded)
    end
  end
end
