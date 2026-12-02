require "spec"
require "../src/garnet-scene-data"

module PrefabSpec
  alias SD = Garnet::SceneData

  @[SD::Component(id: "prefab.size")]
  struct Size < Garnet::Component
    include SD::Authored

    @[SD::Property]
    getter width : Float64 = 1.0

    @[SD::Property]
    getter height : Float64 = 1.0

    def initialize(@width = 1.0, @height = 1.0)
    end
  end

  @[SD::Component(id: "prefab.glow")]
  struct Glow < Garnet::Component
    include SD::Authored

    @[SD::Property]
    getter strength : Float64 = 0.5

    def initialize(@strength = 0.5)
    end
  end

  @[SD::Component(id: "prefab.link")]
  struct Link < Garnet::Component
    include SD::Authored

    @[SD::Property]
    getter target : SD::EntityReference(Size)? = nil

    def initialize(@target = nil)
    end
  end

  HINGE = <<-JSON
    {"version": 1, "root": {"id": "hinge", "components": [{"type": "prefab.size", "version": 1, "values": {"width": 0.2}}]}}
    JSON

  GATE = <<-JSON
    {"version": 1, "root": {"id": "gate", "components": [{"type": "prefab.link", "version": 1, "values": {"target": "frame"}}],
      "children": [
        {"id": "frame", "components": [{"type": "prefab.size", "version": 1, "values": {"width": 4}}]},
        {"id": "lamp", "components": [{"type": "prefab.glow", "version": 1, "values": {"strength": 1}}]},
        {"id": "door", "instance": "prefab.hinge"}
      ]}}
    JSON

  # A variant of the gate: wider frame, no lamp.
  WIDE_GATE = <<-JSON
    {"version": 1, "root": {"id": "wide_gate", "instance": "prefab.gate", "removed_nodes": ["lamp"],
      "overrides": [{"node": "frame", "component": "prefab.size", "version": 1, "values": {"width": 8}}]}}
    JSON

  SCENE = <<-JSON
    {"version": 1, "root": {"id": "level", "children": [
      {"id": "west", "instance": "prefab.gate"},
      {"id": "east", "instance": "prefab.wide_gate"}
    ]}}
    JSON

  def self.registry : SD::Registry
    registry = SD::Registry.new
    registry.register(Size, Glow, Link)
    registry.scene_asset("prefab.hinge", HINGE)
    registry.scene_asset("prefab.gate", GATE)
    registry.scene_asset("prefab.wide_gate", WIDE_GATE)
    registry
  end

  def self.document(registry = self.registry) : SD::Document
    SD::Document.new(registry, SCENE)
  end

  def self.placed(document : SD::Document, id : String) : JSON::Any
    JSON.parse(document.to_json)["root"]["children"].as_a.find!(&.["id"].==(id))
  end
end

describe "placed scene instances" do
  it "adds and removes source components as structural overrides" do
    document = PrefabSpec.document
    document.apply([
      Garnet::SceneData::Operation.add_component("west/frame", "prefab.glow", {"strength" => JSON::Any.new(2.0)}),
      Garnet::SceneData::Operation.remove_component("west/lamp", "prefab.glow"),
    ])
    document.preview["west/frame"][PrefabSpec::Glow].strength.should eq(2.0)
    document.preview["west/lamp"][PrefabSpec::Glow]?.should be_nil
    document.component_added?("west/frame", "prefab.glow").should be_true
    document.removed_components("west/lamp").should eq(["prefab.glow"])
    document.modified?("west/lamp").should be_true
    document.modified?("west/door").should be_false
    placed = PrefabSpec.placed(document, "west")
    placed["children"]?.should be_nil
    placed["added_components"][0]["type"].should eq("prefab.glow")
    placed["removed_components"][0]["node"].should eq("lamp")

    document.apply(Garnet::SceneData::Operation.set("west/frame", "prefab.glow", "strength", JSON::Any.new(3.0)))
    document.preview["west/frame"][PrefabSpec::Glow].strength.should eq(3.0)
    document.apply(Garnet::SceneData::Operation.remove_component("west/frame", "prefab.glow"))
    PrefabSpec.placed(document, "west")["added_components"]?.should be_nil
    PrefabSpec.placed(document, "west")["overrides"]?.should be_nil

    document.apply(Garnet::SceneData::Operation.add_component("west/lamp", "prefab.glow", {"strength" => JSON::Any.new(4.0)}))
    document.preview["west/lamp"][PrefabSpec::Glow].strength.should eq(4.0)
    document.removed_components("west/lamp").should be_empty
    document.undo.should be_true
    document.preview["west/lamp"][PrefabSpec::Glow]?.should be_nil

    expect_raises(Garnet::SceneData::Error, "Duplicate component") do
      document.apply(Garnet::SceneData::Operation.add_component("west/frame", "prefab.size", {} of String => JSON::Any))
    end
  end

  it "adds nodes under source nodes and removes source nodes, with undo and revert" do
    document = PrefabSpec.document
    document.apply([Garnet::SceneData::Operation.add_node("west/frame", "bolt"),
                    Garnet::SceneData::Operation.add_component("west/bolt", "prefab.size", {"width" => JSON::Any.new(0.1)}),
                    Garnet::SceneData::Operation.add_node("west/bolt", "west/nut")])
    document.nodes.find!(&.id.==("west/bolt")).parent.should eq("west/frame")
    document.nodes.find!(&.id.==("west/nut")).parent.should eq("west/bolt")
    document.preview["west/bolt"][PrefabSpec::Size].width.should eq(0.1)
    document.added?("west/bolt").should be_true
    document.added?("west/frame").should be_false
    document.modified?("west/frame").should be_true
    PrefabSpec.placed(document, "west")["added_nodes"]["frame"][0]["children"][0]["id"].should eq("nut")
    document.apply(Garnet::SceneData::Operation.rename("west/bolt", "Bolt"))
    document.nodes.find!(&.id.==("west/bolt")).name.should eq("Bolt")

    expect_raises(Garnet::SceneData::Error, "already exists") do
      document.apply(Garnet::SceneData::Operation.add_node("west/frame", "lamp"))
    end
    expect_raises(Garnet::SceneData::Error, "comes from the scene placed as west") do
      document.apply(Garnet::SceneData::Operation.rename("west/frame", "Frame"))
    end

    document.apply(Garnet::SceneData::Operation.set("west/lamp", "prefab.glow", "strength", JSON::Any.new(9.0)))
    document.apply(Garnet::SceneData::Operation.remove_node("west/lamp"))
    document.preview["west/lamp"]?.should be_nil
    document.removed_nodes("west").should eq(["west/lamp"])
    PrefabSpec.placed(document, "west")["overrides"]?.should be_nil
    document.undo.should be_true
    document.preview["west/lamp"][PrefabSpec::Glow].strength.should eq(9.0)
    document.redo.should be_true

    document.apply(Garnet::SceneData::Operation.revert("west/lamp"))
    document.preview["west/lamp"][PrefabSpec::Glow].strength.should eq(1.0)
    document.apply(Garnet::SceneData::Operation.revert("west/bolt"))
    document.preview["west/bolt"]?.should be_nil
    document.preview["west/nut"]?.should be_nil
    document.apply(Garnet::SceneData::Operation.add_component("west/frame", "prefab.glow", {} of String => JSON::Any))
    document.apply(Garnet::SceneData::Operation.revert("west"))
    PrefabSpec.placed(document, "west").as_h.keys.sort!.should eq(%w[id instance])
  end

  it "overrides nodes of nested instances by their qualified source IDs" do
    document = PrefabSpec.document
    document.nodes.map(&.id).should contain("west/door")
    document.preview["west/door"][PrefabSpec::Size].width.should eq(0.2)
    document.apply(Garnet::SceneData::Operation.set("west/door", "prefab.size", "width", JSON::Any.new(0.6)))
    document.preview["west/door"][PrefabSpec::Size].width.should eq(0.6)
    document.overridden?("west/door", "prefab.size", "width").should be_true
    document.apply(Garnet::SceneData::Operation.add_node("west/door", "knob"))
    document.nodes.find!(&.id.==("west/knob")).parent.should eq("west/door")
    document.preview["west"][PrefabSpec::Link].target.try(&.id).should eq("west/frame")
  end

  it "builds a variant from its base and only its differences, following base edits" do
    registry = PrefabSpec.registry
    document = PrefabSpec.document(registry)
    document.nodes.map(&.id).should eq(%w[level west west/frame west/lamp west/door east east/frame east/door])
    document.preview["east/frame"][PrefabSpec::Size].width.should eq(8.0)
    document.preview["east"][PrefabSpec::Link].target.try(&.id).should eq("east/frame")
    registry.source_node_id("prefab.wide_gate", "frame").should eq("wide_gate/frame")
    registry.source_node_id("prefab.gate", "frame").should eq("frame")

    base = Garnet::SceneData::Document.new(registry, PrefabSpec::GATE)
    base.apply(Garnet::SceneData::Operation.set("frame", "prefab.size", "height", JSON::Any.new(3.0)))
    registry.replace_scene_asset("prefab.gate", base.to_json)
    revision = document.revision
    document.refresh_assets
    document.revision.should be > revision
    document.preview["east/frame"][PrefabSpec::Size].height.should eq(3.0)
    document.preview["east/frame"][PrefabSpec::Size].width.should eq(8.0)
    document.preview["west/frame"][PrefabSpec::Size].height.should eq(3.0)
  end

  it "applies instance overrides to the source scene and inherits them back" do
    registry = PrefabSpec.registry
    document = PrefabSpec.document(registry)
    base = Garnet::SceneData::Document.new(registry, PrefabSpec::GATE)
    document.apply([
      Garnet::SceneData::Operation.set("west/frame", "prefab.size", "width", JSON::Any.new(5.0)),
      Garnet::SceneData::Operation.add_component("west/lamp", "prefab.size", {"height" => JSON::Any.new(2.0)}),
      Garnet::SceneData::Operation.add_node("west/frame", "bolt"),
      Garnet::SceneData::Operation.remove_node("west/door"),
    ])
    asset, operations = document.source_edits("west/frame", "prefab.size", "width")
    asset.should eq("prefab.gate")
    operations.map(&.op).should eq([Garnet::SceneData::Operation::Kind::Set])

    document.apply_to_source(base, "west/frame", "prefab.size", "width").should eq("prefab.gate")
    base.property?("frame", "prefab.size", "width").should eq(JSON::Any.new(5.0))
    document.overridden?("west/frame", "prefab.size", "width").should be_false
    document.preview["west/frame"][PrefabSpec::Size].width.should eq(5.0)

    document.apply_to_source(base, "west/bolt")
    base.nodes.map(&.id).should contain("bolt")
    document.added?("west/bolt").should be_false
    document.nodes.find!(&.id.==("west/bolt")).parent.should eq("west/frame")

    document.apply_to_source(base, "west")
    base.component_types("lamp").should contain("prefab.size")
    base.nodes.map(&.id).should_not contain("door")
    PrefabSpec.placed(document, "west").as_h.keys.sort!.should eq(%w[id instance])
    document.preview["west/door"]?.should be_nil
    document.preview["east/door"]?.should be_nil

    expect_raises(Garnet::SceneData::Error, "no overrides") { document.source_edits("west") }
  end

  it "applies a variant placement's overrides to the variant, not its base" do
    registry = PrefabSpec.registry
    document = PrefabSpec.document(registry)
    variant = Garnet::SceneData::Document.new(registry, PrefabSpec::WIDE_GATE)
    variant.nodes.map(&.id).should eq(%w[wide_gate wide_gate/frame wide_gate/door])
    document.apply(Garnet::SceneData::Operation.set("east/frame", "prefab.size", "height", JSON::Any.new(6.0)))
    document.apply_to_source(variant, "east/frame", "prefab.size").should eq("prefab.wide_gate")
    variant.property?("wide_gate/frame", "prefab.size", "height").should eq(JSON::Any.new(6.0))
    JSON.parse(variant.to_json)["root"]["overrides"][0]["values"]["height"].should eq(6.0)
    document.preview["east/frame"][PrefabSpec::Size].height.should eq(6.0)
    document.preview["west/frame"][PrefabSpec::Size].height.should eq(1.0)
  end

  it "describes structural overrides and revert in the JSON Schemas" do
    operations = Garnet::SceneData::JSONSchema.operations.to_json
    operations.should contain(%("revert"))
    scene = Garnet::SceneData::JSONSchema.document(PrefabSpec.registry)["$defs"]["node"]["properties"]
    %w[removed_nodes added_nodes removed_components added_components].each { |key| scene[key]?.should_not be_nil }
  end
end
