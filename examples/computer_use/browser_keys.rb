# frozen_string_literal: true

# Keys and shortcuts shared by the browser and desktop drivers.
module BrowserKeys
  MODIFIERS = %w[Control Shift Alt Meta].freeze
  ARROWS = %w[ArrowUp ArrowDown ArrowLeft ArrowRight].freeze
  GO_BACK = %w[Alt ArrowLeft].freeze
  GO_FORWARD = %w[Alt ArrowRight].freeze
  MOVEMENT = (ARROWS + %w[Home End PageUp PageDown]).freeze
  NAMED = (MODIFIERS + MOVEMENT + %w[Enter Escape Tab Backspace Delete Insert Space CapsLock F5]).freeze
  NAMES = NAMED.to_h { |name| [name.downcase, name] }.merge(
    'return' => 'Enter', 'esc' => 'Escape', ' ' => 'Space', 'ctrl' => 'Control', 'option' => 'Alt',
    'cmd' => 'Meta', 'command' => 'Meta', 'super' => 'Meta', 'win' => 'Meta',
    'up' => 'ArrowUp', 'down' => 'ArrowDown', 'left' => 'ArrowLeft', 'right' => 'ArrowRight',
    'page_up' => 'PageUp', 'page_down' => 'PageDown', 'back_space' => 'Backspace'
  ).freeze
  EDITING = (MOVEMENT + %w[a c v x y z f Backspace Delete]).freeze
  SHORTCUTS = {
    'Control' => EDITING + %w[r F5], 'Meta' => EDITING, 'Alt' => ARROWS,
    'Shift' => MOVEMENT + %w[Tab Enter Space Delete Insert]
  }.freeze
  SHIFT_EDITING = (ARROWS + %w[Home End v z]).freeze
  MULTI_MODIFIER_SHORTCUTS = {
    %w[Control Shift] => SHIFT_EDITING + ['r'],
    %w[Meta Shift] => SHIFT_EDITING,
    %w[Alt Shift] => %w[ArrowLeft ArrowRight],
    %w[Alt Control] => %w[0 1 2 3 4 5 6]
  }.freeze

  def self.press(keys, repeat: 1, address_bar: false)
    names = normalize(keys)
    raise ArgumentError, "Unsupported keypress: #{keys.inspect}" unless allowed?(names, address_bar:)
    unless repeat.is_a?(Integer) && repeat.between?(1, 10)
      raise ArgumentError, 'Keypress repeat must be an integer from 1 to 10'
    end

    result = nil
    repeat.times { result = yield names }
    result
  end

  def self.normalize(keys)
    return [] unless keys.is_a?(Array) && keys.all?(String)

    keys.map do |key|
      name = key.downcase
      name.match?(/\A[a-z0-9]\z/) ? name : NAMES[name]
    end
  end

  def self.allowed?(keys, address_bar: false)
    case keys
    in [String] then true
    in ['Control', 'l'] then address_bar
    in [String => modifier, String => key]
      SHORTCUTS.fetch(modifier, []).include?(key) || (modifier == 'Shift' && key.size == 1)
    in [String => first, String => second, String => key]
      MULTI_MODIFIER_SHORTCUTS.fetch([first, second].sort, []).include?(key)
    else false
    end
  end
end
