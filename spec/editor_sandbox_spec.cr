require "spec"
require "../src/garnet-scene-data/standard_3d"
require "../src/garnet-scene-data/world_3d"
require "../src/garnet-scene-data/editor/sandbox"

module EditorSandboxSpec
  alias Data = Garnet::SceneData
  alias Stage = Garnet::Editor::SandboxStage
  alias V = Garnet::Math::Vec3

  CRATE = <<-JSON
    {"version":1,"root":{"id":"crate","components":[
      {"type":"garnet.transform3d","version":1,"values":{"y":0.5}}]}}
    JSON

  def self.registry(*, world = true) : Data::Registry
    registry = Data::Registry.new
    Data::Standard3D.register(registry)
    Data::World3D.register(registry) if world
    registry.scene_asset("props.crate", CRATE)
    registry
  end

  def self.components(stage : Stage, id : String) : Array(String)
    stage.document.component_types(id)
  end

  def self.close?(a : V, b : V) : Bool
    (a - b).length < 0.001
  end
end

describe Garnet::Editor::SandboxStage do
  it "builds a floor, sky, sun, camera and optional pawn from the registry's components" do
    stage = Garnet::Editor::SandboxStage.new(EditorSandboxSpec.registry, pawn: true)
    root = stage.document.tree["root"]
    root["id"].should eq("sandbox")
    root["children"].as_a.map(&.["id"].as_s).should eq(%w[sandbox.floor sandbox.environment sandbox.sun sandbox.camera sandbox.pawn])
    EditorSandboxSpec.components(stage, "sandbox.floor").should contain("garnet.terrain3d")
    # garnet.collider3d comes from garnet-physics3d-scene, not loaded here.
    EditorSandboxSpec.components(stage, "sandbox.floor").should_not contain("garnet.collider3d")
    EditorSandboxSpec.components(stage, "sandbox.environment").should contain("garnet.environment3d")
    EditorSandboxSpec.components(stage, "sandbox.sun").should contain("garnet.light3d")
    EditorSandboxSpec.components(stage, "sandbox.camera").should contain("garnet.camera3d")
    EditorSandboxSpec.components(stage, "sandbox.pawn").should contain("garnet.character_controller3d")
    stage.subjects.should be_empty

    bare = Garnet::Editor::SandboxStage.new(EditorSandboxSpec.registry(world: false), floor: false, lighting: false)
    bare.document.tree["root"]["children"].as_a.map(&.["id"].as_s).should eq(%w[sandbox.camera])
    expect_raises(ArgumentError, /transform3d/) { Garnet::Editor::SandboxStage.new(Garnet::SceneData::Registry.new) }
  end

  it "places, moves and removes assets as undoable scene edits" do
    stage = Garnet::Editor::SandboxStage.new(EditorSandboxSpec.registry)
    crate = stage.place("props.crate", position: EditorSandboxSpec::V.new(1_f32, 0_f32, -2_f32))
    crate.should eq("subject1")
    stage.subjects.should eq(["subject1"])
    stage.document.preview["subject1.asset"]?.should_not be_nil
    stage.document.nodes.find(&.id.==(crate)).try(&.name).should eq("props.crate")

    marker = stage.place(id: "marker", name: "Marker") { |draft, id| draft.append(id, "#{id}.tip") }
    marker.should eq("marker")
    stage.subjects.should eq(["subject1", "marker"])
    stage.document.preview["marker.tip"]?.should_not be_nil

    stage.move(crate, EditorSandboxSpec::V.new(3_f32, 0_f32, 0_f32))
    stage.document.configuration(crate, Garnet::SceneData::Transform3D::BINDING).position.x.should eq(3_f32)
    stage.remove("marker")
    stage.subjects.should eq(["subject1"])
    stage.document.undo.should be_true
    stage.subjects.should eq(["subject1", "marker"])
    stage.clear
    stage.subjects.should be_empty
    stage.document.undo.should be_true
    stage.subjects.size.should eq(2)

    expect_raises(ArgumentError, /own nodes/) { stage.remove("sandbox.floor") }
    expect_raises(ArgumentError, /own nodes/) { stage.place("props.crate", id: "sandbox.camera") }
  end

  it "runs the stage in its own World and keeps it in step with edits" do
    installed = [] of Garnet::World
    registry = EditorSandboxSpec.registry
    setup = ->(world : Garnet::World) do
      world.resource?(Garnet::SceneData::Registry).try(&.same?(registry)).should be_true
      installed << world
      nil
    end
    stage = Garnet::Editor::SandboxStage.new(registry, pawn: true, world_setup: setup)
    stage.running?.should be_false
    stage.advance(0.016) # nothing to advance yet

    instance = stage.start
    stage.running?.should be_true
    installed.size.should eq(1)
    stage.world.should be(installed.first)
    instance.root.world.should be(installed.first)
    stage.camera.should_not be_nil
    stage.pawn.should_not be_nil

    stage.advance(0.5)
    stage.time.should eq(Garnet::Editor::SandboxStage::MAX_STEP)
    stage.paused = true
    stage.advance(0.016)
    stage.time.should eq(Garnet::Editor::SandboxStage::MAX_STEP)
    stage.step
    stage.time.should be > Garnet::Editor::SandboxStage::MAX_STEP

    # Edits reach the running World on the next advance, without a rebuild.
    world = stage.world
    crate = stage.place("props.crate")
    stage.advance(0.016)
    (stage.instance || fail "not running")[crate]?.should_not be_nil
    stage.world.should be(world)

    stage.restart
    installed.size.should eq(2)
    stage.time.should eq(0.0)
    stage.paused?.should be_false
    old = stage.instance || fail "not running"
    stage.stop
    stage.running?.should be_false
    old.root.dead?.should be_true
  end

  it "steers an orbit camera around a focus point" do
    stage = Garnet::Editor::SandboxStage.new(EditorSandboxSpec.registry)
    stage.start
    camera = stage.camera || fail "no camera"
    matrix = stage.camera_matrix
    origin = matrix.translation
    EditorSandboxSpec.close?(origin, stage.camera_position).should be_true
    camera[Garnet::Scene::Components::Transform3D].matrix.should eq(matrix)

    stage.look_at(EditorSandboxSpec::V.new(0_f32, 0_f32, 0_f32), 10)
    stage.orbit(0, 10) # pitch is clamped short of straight down
    stage.pitch.should eq(1.55_f32)
    stage.orbit(0, -10)
    stage.pitch.should eq(-1.55_f32)
    stage.orbit(0, 10)
    stage.zoom(0.5)
    stage.distance.should eq(5_f32)
    stage.zoom(0.0001)
    stage.distance.should eq(0.5_f32)
    stage.pan(1, 0)
    stage.focus.x.should_not eq(0_f32)

    crate = stage.place("props.crate", position: EditorSandboxSpec::V.new(4_f32, 0_f32, 4_f32))
    stage.frame(crate)
    EditorSandboxSpec.close?(stage.focus, EditorSandboxSpec::V.new(4_f32, 0.8_f32, 4_f32)).should be_true
    stage.advance(0.016)
    matrix = stage.camera_matrix
    origin = matrix.translation
    EditorSandboxSpec.close?(origin, stage.camera_position).should be_true
  end
end
