require "spec"
require "../src/garnet-scene-data"

module DocumentPrefabSpec
  alias SD = Garnet::SceneData

  @[SD::Component(id: "reuse.size")]
  struct Size < Garnet::Component
    include SD::Authored

    @[SD::Property]
    getter width : Float64 = 1.0

    @[SD::Property]
    getter height : Float64 = 1.0

    def initialize(@width = 1.0, @height = 1.0)
    end
  end

  @[SD::Component(id: "reuse.link")]
  struct Link < Garnet::Component
    include SD::Authored

    @[SD::Property]
    getter target : SD::EntityReference(Size)? = nil

    def initialize(@target = nil)
    end
  end

  HINGE = <<-JSON
    {"version": 1, "root": {"id": "hinge", "components": [{"type": "reuse.size", "version": 1, "values": {"width": 0.2}}]}}
    JSON

  GATE = <<-JSON
    {"version": 1, "root": {"id": "gate", "children": [
      {"id": "frame", "components": [{"type": "reuse.size", "version": 1, "values": {"width": 4}}]},
      {"id": "door", "instance": "reuse.hinge"}
    ]}}
    JSON

  SCENE = <<-JSON
    {"version": 1, "root": {"id": "level", "children": [
      {"id": "west", "instance": "reuse.gate"},
      {"id": "post", "components": [{"type": "reuse.size", "version": 1, "values": {"width": 3}}],
        "children": [{"id": "cap", "components": [{"type": "reuse.link", "version": 1, "values": {"target": "lamp"}}]}]},
      {"id": "lamp", "components": [{"type": "reuse.size", "version": 1, "values": {"height": 2}}]},
      {"id": "sign"}
    ]}}
    JSON

  def self.registry : SD::Registry
    registry = SD::Registry.new
    registry.register(Size, Link)
    registry.scene_asset("reuse.hinge", HINGE)
    registry.scene_asset("reuse.gate", GATE)
    registry
  end
end

describe "reusable scenes from a selection" do
  it "turns sibling nodes into a placed scene where they were, as one undo" do
    registry = DocumentPrefabSpec.registry
    document = Garnet::SceneData::Document.new(registry, DocumentPrefabSpec::SCENE)
    before = document.to_json
    template = document.create_prefab(%w[lamp post cap], "reuse.post_lamp")
    # The cap goes with its parent; the subtrees keep document order.
    children = template["root"]["children"].as_a
    children.map(&.["id"].as_s).should eq(%w[post lamp])
    # The cap's reference to the lamp follows the lamp's ID in the scene.
    cap = children[0]["children"][0]
    cap["components"][0]["values"]["target"].as_s.should eq("lamp")
    registry.scene_asset_source?("reuse.post_lamp").should eq(template.to_json)

    ids = document.nodes.map(&.id)
    ids.should eq(%w[level west west/frame west/door post_lamp post_lamp/post post_lamp/cap post_lamp/lamp sign])
    document.preview["post_lamp/cap"][DocumentPrefabSpec::Link].target.try(&.id).should eq("post_lamp/lamp")
    document.preview["post_lamp/post"][DocumentPrefabSpec::Size].width.should eq(3.0)
    document.instance_asset("post_lamp").should eq("reuse.post_lamp")

    document.undo.should be_true
    JSON.parse(document.to_json).should eq(JSON.parse(before))
  end

  it "makes one node's subtree the scene itself and checks the selection" do
    registry = DocumentPrefabSpec.registry
    document = Garnet::SceneData::Document.new(registry, DocumentPrefabSpec::SCENE)
    template = document.extract_prefab(%w[post], "column")
    template["root"]["id"].as_s.should eq("column")
    template["root"]["children"][0]["id"].as_s.should eq("cap")

    expect_raises(Garnet::SceneData::Error, "under one parent") do
      document.replace_with_instance(%w[cap lamp], "reuse.gate")
    end
    expect_raises(Garnet::SceneData::Error, "root") { document.extract_prefab(%w[level], "all") }
    expect_raises(Garnet::SceneData::Error, "placed scene") do
      document.replace_with_instance(%w[west/frame], "reuse.gate")
    end
    document.can_undo?.should be_false
    # The placement is named after the scene, numbered when the name is
    # taken, unless the caller chose it.
    document.replace_with_instance(%w[sign], "reuse.gate").should eq("gate")
    document.replace_with_instance(%w[west], "reuse.gate").should eq("gate-2")
    # Nodes something else still refers to can't go.
    expect_raises(Garnet::SceneData::Error, "lamp") { document.replace_with_instance(%w[lamp], "reuse.hinge") }
    expect_raises(Garnet::SceneData::Error, "taken") { document.replace_with_instance(%w[gate], "reuse.hinge", "post") }
  end
end

describe "instance changes" do
  it "lists, applies and reverts a nested instance's override one property at a time" do
    registry = DocumentPrefabSpec.registry
    document = Garnet::SceneData::Document.new(registry, DocumentPrefabSpec::SCENE)
    gate = Garnet::SceneData::Document.new(registry, DocumentPrefabSpec::GATE)
    document.apply([
      Garnet::SceneData::Operation.set("west/door", "reuse.size", "width", JSON::Any.new(0.6)),
      Garnet::SceneData::Operation.set("west/door", "reuse.size", "height", JSON::Any.new(1.5)),
      Garnet::SceneData::Operation.set("west/frame", "reuse.size", "width", JSON::Any.new(5.0)),
      Garnet::SceneData::Operation.add_node("west/frame", "bolt"),
    ])
    changes = document.instance_changes("west")
    changes.map { |change| {change.kind, change.node, change.component, change.key} }.should eq([
      {Garnet::SceneData::InstanceChange::Kind::Value, "west/door", "reuse.size", "width"},
      {Garnet::SceneData::InstanceChange::Kind::Value, "west/door", "reuse.size", "height"},
      {Garnet::SceneData::InstanceChange::Kind::Value, "west/frame", "reuse.size", "width"},
      {Garnet::SceneData::InstanceChange::Kind::AddedNode, "bolt", nil, nil},
    ])

    # Applying one property of the nested hinge writes it as the gate's
    # override of its door, leaving the other property overridden here.
    document.apply_to_source(gate, "west/door", "reuse.size", "width")
    gate.overridden?("door", "reuse.size", "width").should be_true
    gate.property?("door", "reuse.size", "width").should eq(JSON::Any.new(0.6))
    document.overridden?("west/door", "reuse.size", "width").should be_false
    document.overridden?("west/door", "reuse.size", "height").should be_true
    document.preview["west/door"][DocumentPrefabSpec::Size].width.should eq(0.6)

    # Reverting one property is one undo and leaves the rest.
    document.apply(Garnet::SceneData::Operation.revert("west/door", "reuse.size", "height"))
    document.overridden?("west/door", "reuse.size", "height").should be_false
    document.preview["west/door"][DocumentPrefabSpec::Size].height.should eq(1.0)
    document.instance_changes("west").map(&.node).should eq(%w[west/frame bolt])
    document.undo.should be_true
    document.overridden?("west/door", "reuse.size", "height").should be_true

    expect_raises(Garnet::SceneData::Error, "not a placed scene") { document.instance_changes("post") }
  end
end
