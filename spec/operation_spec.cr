require "./instance_spec"
require "./authored_spec"

module OperationSpec
  alias Data = Garnet::SceneData
  alias Motor = LiveSceneSpec::Motor
  alias Velocity = LiveSceneSpec::Velocity

  struct Tag < Garnet::Component
    getter text : String

    def initialize(@text)
    end
  end

  struct Spinner < Garnet::Component
    getter rate : Float64

    def initialize(@rate)
    end
  end

  def self.registry
    registry = SceneInstanceSpec.registry
    registry.register(Data::Schema.new("spec.tag", 1, [Data::Field.new("text", :text)]), Tag) { |p| Tag.new(p.text("text")) }
    registry.register(Data::Binding(Float64).new(Data::Schema.new("spec.spinner", 1, [Data::Field.new("rate", :number)]),
      read: ->(p : Data::Properties) { p.number("rate") }, write: ->(rate : Float64) { {"rate" => JSON::Any.new(rate)} }),
      Spinner, live: false) { |rate| Spinner.new(rate) }
    registry.factory("spec.box") { |entity| entity << Tag.new("box") }
    registry.factory("spec.crate") { |entity| entity << Tag.new("crate") }
    registry
  end

  SOURCE = %({"version":1,"root":{"id":"root","children":[
    {"id":"a","components":[{"type":"spec.motor","version":2,"values":{"speed":1}}],
     "children":[{"id":"a1","components":[{"type":"spec.tag","version":1,"values":{"text":"a1"}}]}]},
    {"id":"b","components":[{"type":"spec.link","version":1,"values":{"target":"a"}}]},
    {"id":"c"}
  ]}})

  def self.attached
    document = Data::Document.new(registry, SOURCE)
    world = Garnet::World.new
    world.adopt(document.preview.root)
    {document, world}
  end

  def self.child_ids(document, id)
    entity = document.preview[id]
    entity.children.map { |child| document.preview.node_id?(child) }
  end
end

describe Garnet::SceneData::Operation do
  it "round-trips through JSON and applies from serialized data" do
    document, _world = OperationSpec.attached
    json = %({"op":"set","node":"a","component":"spec.motor","key":"speed","value":4,"revision":0})
    operation = Garnet::SceneData::Operation.parse(json)
    operation.op.set?.should be_true
    JSON.parse(operation.to_json).should eq(JSON.parse(json))
    inverse = document.apply(operation)
    inverse.map(&.op).should eq([Garnet::SceneData::Operation::Kind::RestoreNode])
    document.preview["a"][OperationSpec::Motor].speed.should eq(4.0)
    expect_raises(Garnet::SceneData::Error, "revision") { document.apply(operation) }
    expect_raises(Garnet::SceneData::Error, "Invalid scene operation") { Garnet::SceneData::Operation.parse(%({"op":"explode"})) }
    expect_raises(Garnet::SceneData::Error, "requires node") { document.apply(Garnet::SceneData::Operation.new(:remove_node)) }
  end

  it "routes set and unset on instance nodes to sparse overrides" do
    document = Garnet::SceneData::Document.new(OperationSpec.registry, SceneInstanceSpec::SOURCE)
    document.apply(Garnet::SceneData::Operation.set("left/motor", "spec.motor", "speed", JSON::Any.new(9)))
    document.overridden?("left/motor", "spec.motor", "speed").should be_true
    document.preview["left/motor"][OperationSpec::Motor].speed.should eq(9.0)
    document.apply(Garnet::SceneData::Operation.unset("left/motor", "spec.motor", "speed"))
    document.preview["left/motor"][OperationSpec::Motor].speed.should eq(3.0)
    document.undo.should be_true
    document.preview["left/motor"][OperationSpec::Motor].speed.should eq(9.0)
  end
end

describe "structural live edits" do
  it "adds, removes and moves nodes and components on the running preview" do
    document, world = OperationSpec.attached
    preview = document.preview
    a, b, a1 = preview["a"], preview["b"], preview["a1"]
    a << OperationSpec::Velocity.new(3.0)
    handles = {a.handle, b.handle, a1.handle}
    source = document.to_json

    document.apply([
      Garnet::SceneData::Operation.add_node("a", "a2", factory: "spec.box", index: 0),
      Garnet::SceneData::Operation.add_component("a2", "spec.motor", {"speed" => JSON::Any.new(7)}),
      Garnet::SceneData::Operation.add_component("c", "spec.tag", {"text" => JSON::Any.new("c")}),
      Garnet::SceneData::Operation.remove_component("b", "spec.link"),
      Garnet::SceneData::Operation.move_node("a1", "c"),
    ])
    document.preview.should be(preview)
    {a.handle, b.handle, a1.handle}.should eq(handles)
    a[OperationSpec::Velocity].x.should eq(3.0)
    a2 = preview["a2"]
    a2.parent.should be(a)
    a2[OperationSpec::Tag].text.should eq("box")
    a2[OperationSpec::Motor].speed.should eq(7.0)
    preview["c"][OperationSpec::Tag].text.should eq("c")
    b[SceneInstanceSpec::Link]?.should be_nil
    a1.parent.should be(preview["c"])
    preview.node_id?(a2).should eq("a2")
    a2[Garnet::SceneData::SceneNode].scene.should eq(preview.serial)

    document.apply(Garnet::SceneData::Operation.reorder("c", -2))
    OperationSpec.child_ids(document, "root").should eq(%w(c a b))
    document.apply(Garnet::SceneData::Operation.remove_node("a"))
    a.dead?.should be_true
    a2.dead?.should be_true
    preview["a"]?.should be_nil

    3.times { document.undo.should be_true }
    JSON.parse(document.to_json).should eq(JSON.parse(source))
    document.preview.should be(preview)
    restored = preview["a"]
    restored.dead?.should be_false
    OperationSpec.child_ids(document, "root").should eq(%w(a b c))
    OperationSpec.child_ids(document, "a").should eq(%w(a1))
    preview["a1"].should be(a1)
    b[SceneInstanceSpec::Link].target.should be(restored)
    document.redo.should be_true
    preview["a2"][OperationSpec::Motor].speed.should eq(7.0)
    world.entity_count.should eq(preview.ids.size)
  end

  it "rebuilds a node in place when its factory or a non-live component changes" do
    document, _world = OperationSpec.attached
    preview = document.preview
    a, a1, b = preview["a"], preview["a1"], preview["b"]
    document.edit(record_undo: true) do |draft|
      draft.apply(Garnet::SceneData::Operation.restore_node("a", JSON.parse(%({"id":"a","factory":"spec.crate",
        "components":[{"type":"spec.motor","version":2,"values":{"speed":1}}]}))))
    end
    rebuilt = preview["a"]
    rebuilt.should_not be(a)
    a.dead?.should be_true
    rebuilt[OperationSpec::Tag].text.should eq("crate")
    preview["a1"].should be(a1)
    a1.parent.should be(rebuilt)
    # The link is not live-editable, so its node is rebuilt to resolve the new target.
    preview["b"].should_not be(b)
    preview["b"][SceneInstanceSpec::Link].target.should be(rebuilt)
    OperationSpec.child_ids(document, "root").should eq(%w(a b c))

    document.apply(Garnet::SceneData::Operation.add_component("c", "spec.spinner", {"rate" => JSON::Any.new(1)}))
    c = preview["c"]
    document.apply(Garnet::SceneData::Operation.set("c", "spec.spinner", "rate", JSON::Any.new(2)))
    preview["c"].should_not be(c)
    preview["c"][OperationSpec::Spinner].rate.should eq(2.0)
  end

  it "falls back to a rebuilt preview when detached or outside a World boundary" do
    document = Garnet::SceneData::Document.new(OperationSpec.registry, OperationSpec::SOURCE)
    original = document.preview
    document.apply(Garnet::SceneData::Operation.add_node("root", "d"))
    document.preview.should_not be(original)
    original["d"]?.should be_nil

    world = Garnet::World.new
    world.adopt(document.preview.root)
    attached = document.preview
    world.boundary { document.apply(Garnet::SceneData::Operation.remove_node("d")) }
    document.preview.should_not be(attached)
    attached["d"].dead?.should be_false
  end

  it "rejects structural edits under nodes destroyed during play" do
    document, _world = OperationSpec.attached
    document.preview["c"].kill!
    expect_raises(Garnet::SceneData::Error, "no longer active") do
      document.apply(Garnet::SceneData::Operation.add_node("c", "c1"))
    end
    document.nodes.map(&.id).should eq(%w(root a a1 b c))
    document.apply(Garnet::SceneData::Operation.add_node("b", "b1"))
    document.preview["b1"].parent.should be(document.preview["b"])
  end

  it "keeps the tree, preview and history when a batch fails" do
    document, _world = OperationSpec.attached
    source = document.to_json
    expect_raises(Garnet::SceneData::Error, "Unknown entity ID") do
      document.apply([
        Garnet::SceneData::Operation.add_node("root", "d"),
        Garnet::SceneData::Operation.remove_node("a"),
      ])
    end
    document.to_json.should eq(source)
    document.preview["d"]?.should be_nil
    document.preview["a"].dead?.should be_false
    document.can_undo?.should be_false
    document.nodes.map(&.id).should eq(%w(root a a1 b c))
  end
end

describe "scene instantiation and runtime state" do
  it "instantiates a registered scene asset or factory without hand-built JSON" do
    registry = OperationSpec.registry
    machine = registry.instantiate("spec.machine", node: "west",
      overrides: [Garnet::SceneData::Override.new("motor", LiveSceneSpec::BINDING, LiveSceneSpec::MotorConfig.new(8.0))])
    machine.ids.should eq(%w(west west/motor))
    machine["west/motor"][OperationSpec::Motor].speed.should eq(8.0)
    machine["west"][SceneInstanceSpec::Link].target.should be(machine["west/motor"])
    registry.instantiate("spec.machine").ids.should eq(%w(machine machine/motor))
    registry.instantiate("spec.box").root[OperationSpec::Tag].text.should eq("box")
    expect_raises(Garnet::SceneData::Error, "Unknown scene asset") { registry.instantiate("missing") }
  end

  it "captures and restores opt-in runtime state separately from the document" do
    registry = AuthoredSpec.registry
    first = registry.build(AuthoredSpec::SOURCE)
    world = Garnet::World.new
    world.adopt(first.root)
    first["lamp"] << AuthoredSpec::LampState.new(12.5)
    snapshot = registry.snapshot(world)
    snapshot["nodes"]["lamp"][0]["values"]["hours"].should eq(JSON::Any.new(12.5))
    registry.snapshot(first).should eq(snapshot)

    relaunched = registry.build(AuthoredSpec::SOURCE)
    registry.restore(relaunched, JSON.parse(snapshot.to_json)).should be_empty
    relaunched["lamp"][AuthoredSpec::LampState].hours.should eq(12.5)
    stale = JSON.parse(%({"version":1,"nodes":{"gone":[],"lamp":[{"type":"spec.unknown","version":1,"values":{}}]}}))
    registry.restore(relaunched, stale).should eq(%w(gone lamp.spec.unknown))
    expect_raises(Garnet::SceneData::Error) do
      registry.restore(relaunched, JSON.parse(%({"version":1,"nodes":{"lamp":[{"type":"spec.lamp_state","version":1,"values":{"hours":"x"}}]}})))
    end
  end
end

describe "Garnet::SceneData::Document#replace" do
  it "replaces the whole document as one undoable edit and rejects an invalid one atomically" do
    document = Garnet::SceneData::Document.new(OperationSpec.registry, OperationSpec::SOURCE)
    document.replace(%({"version":1,"root":{"id":"root","children":[{"id":"d","factory":"spec.box"}]}}))
    document.nodes.map(&.id).should eq(%w(root d))
    document.revision.should eq(1)
    expect_raises(Garnet::SceneData::Error) { document.replace(%({"version":1,"root":{"id":"root","children":[{"id":"x","factory":"missing"}]}})) }
    expect_raises(Garnet::SceneData::Error) { document.replace("{ broken") }
    document.nodes.map(&.id).should eq(%w(root d))
    document.undo.should be_true
    document.nodes.map(&.id).should eq(%w(root a a1 b c))
    document.redo.should be_true
    document.nodes.map(&.id).should eq(%w(root d))
  end

  it "round-trips replace_document as JSON and reports instance placements" do
    operation = Garnet::SceneData::Operation.parse(%({"op":"replace_document","value":{"version":1,"root":{"id":"root"}}}))
    operation.op.replace_document?.should be_true
    document = Garnet::SceneData::Document.new(OperationSpec.registry, OperationSpec::SOURCE)
    expect_raises(Garnet::SceneData::Error, /version 1/) do
      document.apply(Garnet::SceneData::Operation.replace_document(JSON.parse(%({"root":{"id":"root"}}))))
    end
    inverse = document.apply(operation)
    inverse.first.op.replace_document?.should be_true
    document.nodes.map(&.id).should eq(%w(root))
    document.instance_asset("root").should be_nil
  end
end
