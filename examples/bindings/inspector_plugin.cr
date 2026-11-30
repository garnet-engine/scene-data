require "garnet-scene-data/editor"
require "./project"

module GateInspectorPlugin
  alias UI = Garnet::UI
  alias Layout = Garnet::Layout

  def self.register(extensions : Garnet::Editor::Extensions, family : Garnet::Text::FontFamily? = nil) : Nil
    extensions.inspector("example.gate", "width",
      read: ->(value : JSON::Any) { value.as_f? || value.as_i64.to_f64 },
      write: ->(value : Float64) { JSON::Any.new(value) },
    ) do |current, submit|
      label = family.try { |font| UI::Label.new("Increase width by 12", font, 15_f32) }
      button = UI::Widgets.button(label, UI::Style.new(
        layout: Layout::Style.new(height: Layout::Length.points(32), padding: 5_f32),
        background: Garnet::Color.new(0.18_f32, 0.32_f32, 0.28_f32, 1_f32)))
      button[UI::Interactive].state.on(:click) do |event|
        event.defer { submit.call({current + 12.0, 144.0}.min) }
      end
      button
    end
  end
end
