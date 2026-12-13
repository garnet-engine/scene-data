require "spec"
require "../src/garnet-scene-data/editor"

module PropertySetSpec
  @[Garnet::SceneData::Component(id: "set.size")]
  struct Size < Garnet::Component
    include Garnet::SceneData::Authored

    @[Garnet::SceneData::Property]
    getter width : Float64 = 1.0

    def initialize(@width = 1.0)
    end
  end

  SCENE = <<-JSON
    {"version": 1, "root": {"id": "root", "children": [
      {"id": "a", "components": [{"type": "set.size", "version": 1, "values": {"width": 2}}]},
      {"id": "b", "components": [{"type": "set.size", "version": 1, "values": {}}]}
    ]}}
    JSON
end

describe Garnet::Editor::PropertySet do
  it "reads mixed values and sets or resets every node as one undo" do
    registry = Garnet::SceneData::Registry.new
    registry.register(PropertySetSpec::Size)
    document = Garnet::SceneData::Document.new(registry, PropertySetSpec::SCENE)
    set = Garnet::Editor::PropertySet.new(document, %w[a b], "set.size", "width")
    set.mixed?.should be_true
    set.common.should be_nil
    set.submit(JSON::Any.new(3.0))
    fresh = Garnet::Editor::PropertySet.new(document, %w[a b], "set.size", "width")
    fresh.common.should eq(JSON::Any.new(3.0))
    document.undo.should be_true
    Garnet::Editor::PropertySet.new(document, %w[a b], "set.size", "width").values.should eq([JSON::Any.new(2.0), JSON::Any.new(1.0)])
    Garnet::Editor::PropertySet.new(document, %w[a b], "set.size", "width").reset
    document.property?("a", "set.size", "width").should eq(JSON::Any.new(1.0))
    document.undo.should be_true
    document.property?("a", "set.size", "width").should eq(JSON::Any.new(2.0))
    expect_raises(ArgumentError) { Garnet::Editor::PropertySet.new(document, [] of String, "set.size", "width") }

    # Each node's own new value, still one undo; nil leaves a node alone.
    Garnet::Editor::PropertySet.new(document, %w[a b], "set.size", "width").update do |value|
      width = value.try(&.as_f) || 0.0
      width > 1.5 ? nil : JSON::Any.new(width * 10)
    end
    {document.property?("a", "set.size", "width"), document.property?("b", "set.size", "width")}.should eq({JSON::Any.new(2.0), JSON::Any.new(10.0)})
    document.undo.should be_true
    document.property?("b", "set.size", "width").should eq(JSON::Any.new(1.0))
  end
end
