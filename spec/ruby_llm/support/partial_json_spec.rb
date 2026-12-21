# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyLLM::Support::PartialJSON do
  def parse(text)
    described_class.parse(text)
  end

  it 'parses complete JSON like JSON.parse' do
    text = '{"name": "Alice", "tags": ["a", "b"], "age": 30, "score": -1.5e2, "ok": true, "none": null}'

    expect(parse(text)).to eq(JSON.parse(text))
    expect(parse("  #{text}\n")).to eq(JSON.parse(text))
  end

  it 'returns nil before a value starts' do
    expect([parse(''), parse('  '), parse('tr')]).to all(be_nil)
  end

  it 'closes an open object, array, and string' do
    expect(parse('{"steps": ["Mix the flour", "Add the e')).to eq('steps' => ['Mix the flour', 'Add the e'])
  end

  it 'returns an empty object for an object that just opened' do
    expect(parse('{')).to eq({})
    expect(parse('[')).to eq([])
    expect(parse('{"a": {}, "b": []')).to eq('a' => {}, 'b' => [])
  end

  it 'leaves out a key whose value has not started' do
    expect(parse('{"name": "Alice", "ag')).to eq('name' => 'Alice')
    expect(parse('{"name": "Alice", "age"')).to eq('name' => 'Alice')
    expect(parse('{"name": "Alice", "age":')).to eq('name' => 'Alice')
    expect(parse('{"name": "Alice",')).to eq('name' => 'Alice')
  end

  it 'keeps the digits of a number that has arrived' do
    expect(parse('{"age": 3')).to eq('age' => 3)
    expect(parse('{"price": 4.')).to eq('price' => 4)
    expect(parse('{"price": 4.5e')).to eq('price' => 4.5)
    expect(parse('{"delta": -')).to eq({})
  end

  it 'returns nil for an exponent right after a decimal point' do
    expect([parse('1.e2'), parse('1.e'), parse('{"a": 1.e2'), parse('[1.e')]).to all(be_nil)
    expect([parse('1.'), parse('1e'), parse('1.5e+'), parse('1E2')]).to eq([1, 1, 1.5, 100.0])
  end

  it 'leaves out a literal half written' do
    expect(parse('{"ok": tr')).to eq({})
    expect(parse('[1, nu')).to eq([1])
  end

  it 'reads nested containers that are still open' do
    expect(parse('{"recipe": {"steps": [{"text": "Whisk", "minutes": 2}, {"text": "Fr'))
      .to eq('recipe' => { 'steps' => [{ 'text' => 'Whisk', 'minutes' => 2 }, { 'text' => 'Fr' }] })
  end

  it 'decodes escapes and drops one cut off part way' do
    expect(parse('{"quote": "She said \\"hi\\" \\u00e9')).to eq('quote' => 'She said "hi" é')
    expect(parse('{"path": "C:\\')).to eq('path' => 'C:')
    expect(parse('{"emoji": "\\u00')).to eq('emoji' => '')
    expect(parse('{"emoji": "x\\ud83d')).to eq('emoji' => 'x')
    expect(parse('{"emoji": "x\\ud83d\\ude')).to eq('emoji' => 'x')
    expect(parse('{"emoji": "x\\ud83d\\ude00')).to eq('emoji' => 'x😀')
  end

  it 'keeps an escaped backslash at the end of a string' do
    expect(parse('{"path": "C:\\\\')).to eq('path' => 'C:\\')
    expect(parse('{"path": "C:\\\\u12')).to eq('path' => 'C:\\u12')
  end

  it 'reads as deep as JSON.parse and returns nil beyond' do
    expect(parse("#{'[' * 100}1")).to eq(JSON.parse("#{'[' * 100}1#{']' * 100}"))
    expect(parse('[' * 101)).to be_nil
    expect(parse('[' * 10_000)).to be_nil
  end

  it 'counts depth by nesting, not by containers seen' do
    expect(parse("[#{'[], ' * 150}1]").length).to eq(151)
  end

  it 'skips only JSON whitespace between tokens' do
    expect(parse("{\"a\":\t\r\n 1}")).to eq('a' => 1)
    expect(parse("{\"a\":\f1}")).to be_nil
    expect(parse("{\"a\":\v1}")).to be_nil
  end

  it 'returns nil for text that is not JSON' do
    texts = ['Sure! Here it is', '{"a": 1}}', '{"a" 1', '{1: 2', '[1 2', '[1.]', '[tx', '[tr]', '[@']

    expect(texts.map { |text| parse(text) }).to all(be_nil)
  end

  it 'returns nil for text that starts a value with a non-ASCII character' do
    texts = ['écrit', '😀 Here it is', '{"a": é', '[é', '{é']

    expect(texts.map { |text| parse(text) }).to all(be_nil)
  end

  it 'returns nil for text that is not valid in its encoding' do
    texts = [+"\xC3", +"{\"name\": \"Zo\xC3", +"  \xFF"]

    expect(texts.map { |text| parse(text) }).to all(be_nil)
  end

  it 'returns nil for text in an encoding that is not ASCII-compatible' do
    texts = ['{}', '{"name": "Ali'].map { |text| text.encode('UTF-16LE') }

    expect(texts.map { |text| parse(text) }).to all(be_nil)
  end

  it 'keeps non-ASCII characters inside strings' do
    expect(parse('{"name": "Zoé", "note": "café 😀')).to eq('name' => 'Zoé', 'note' => 'café 😀')
  end
end
