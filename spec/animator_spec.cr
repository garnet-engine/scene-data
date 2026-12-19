require "spec"
require "../src/garnet-scene-data"
require "../src/garnet-scene-data/standard_3d"
require "../src/garnet-scene-data/world_3d"
require "../src/garnet-scene-data/animator"

private struct DemoLanternComponent < Garnet::Component
  getter glow : Float32
  getter? lit : Bool

  def initialize(@glow : Float32 = 1.0_f32, @lit : Bool = true)
  end
end

@[Garnet::SceneData::Component(id: "demo.lantern", version: 1, label: "Lantern", category: "Demo")]
private struct DemoLanternData
  include Garnet::SceneData::Authored

  @[Garnet::SceneData::Property(min: 0.0, max: 10.0, label: "Glow")]
  getter glow : Float32 = 1.0_f32

  @[Garnet::SceneData::Property(label: "Lit")]
  getter? lit : Bool = true

  def initialize(@glow = 1.0_f32, @lit = true)
  end

  def component : DemoLanternComponent
    DemoLanternComponent.new(glow, lit?)
  end
end

describe Garnet::SceneData::AnimationBinding do
  it "discovers animatable properties from built-in and custom components" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    Garnet::SceneData::World3D.register(registry)
    registry.register(DemoLanternData, DemoLanternComponent, live: true) { |data| data.component }

    props = Garnet::SceneData::AnimationBinding.all_animatable_properties(registry)
    paths = props.map(&.path)
    paths.should contain("garnet.transform3d.position")
    paths.should contain("garnet.light3d.intensity")
    paths.should contain("demo.lantern.glow")
    paths.should contain("demo.lantern.lit")
    paths.should_not contain("garnet.animator.speed")
  end

  it "drives Transform3D and arbitrary custom component properties via AnimatorPlugin" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    Garnet::SceneData::World3D.register(registry)
    registry.register(DemoLanternData, DemoLanternComponent, live: true) { |data| data.component }

    clip = Garnet::Animation::PropertyClip.new(
      "lantern_pulse",
      1.0,
      tracks: [
        Garnet::Animation::PropertyTrack.new("garnet.transform3d.position", [
          Garnet::Animation::PropertyKeyframe.new(0.0, [0.0, 1.0, 0.0]),
          Garnet::Animation::PropertyKeyframe.new(1.0, [0.0, 3.0, 0.0]),
        ]),
        Garnet::Animation::PropertyTrack.new("demo.lantern.glow", [
          Garnet::Animation::PropertyKeyframe.new(0.0, [2.0]),
          Garnet::Animation::PropertyKeyframe.new(1.0, [8.0]),
        ]),
        Garnet::Animation::PropertyTrack.new("demo.lantern.lit", [
          Garnet::Animation::PropertyKeyframe.new(0.0, [0.0], "hold"),
          Garnet::Animation::PropertyKeyframe.new(0.4, [1.0], "hold"),
        ]),
      ],
      looping: true,
    )

    world = Garnet::World.new
    world.add_resource(registry)
    world.add_plugin(Garnet::SceneData::AnimatorPlugin.new(registry: registry))

    library = world.resource(Garnet::SceneData::AnimationLibrary)
    library.register_clip("anim.lantern_pulse", clip)

    entity = world.spawn(
      Garnet::Scene::Components::Transform3D.new(position: Garnet::Math::Vec3.new(0_f32, 1_f32, 0_f32)),
      DemoLanternComponent.new(2.0_f32, false),
      Garnet::SceneData::Animator.new(clip: "anim.lantern_pulse", autoplay: true, speed: 1.0_f32, loop: true),
    )

    world.frame(0.5_f32)

    entity[Garnet::Scene::Components::Transform3D].position.y.should be_close(2.0_f32, 0.05_f32)
    entity[DemoLanternComponent].glow.should be_close(5.0_f32, 0.05_f32)
    entity[DemoLanternComponent].lit?.should be_true
  end

  it "drives AnimationGraph state transitions at runtime via Animator parameters" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    Garnet::SceneData::World3D.register(registry)

    idle = Garnet::Animation::PropertyClip.new("idle", 1.0, tracks: [
      Garnet::Animation::PropertyTrack.new("garnet.transform3d.position", [
        Garnet::Animation::PropertyKeyframe.new(0.0, [0.0, 1.0, 0.0]),
        Garnet::Animation::PropertyKeyframe.new(1.0, [0.0, 1.0, 0.0]),
      ]),
    ])
    surge = Garnet::Animation::PropertyClip.new("surge", 1.0, tracks: [
      Garnet::Animation::PropertyTrack.new("garnet.transform3d.position", [
        Garnet::Animation::PropertyKeyframe.new(0.0, [0.0, 5.0, 0.0]),
        Garnet::Animation::PropertyKeyframe.new(1.0, [0.0, 5.0, 0.0]),
      ]),
    ])
    graph = Garnet::Animation::AnimationGraph.new(
      [Garnet::Animation::ParameterDef.new("boost", Garnet::Animation::ParameterKind::Bool, default_bool: false)],
      [Garnet::Animation::GraphLayer.new("base", "idle", [
        Garnet::Animation::StateNode.new("idle", Garnet::Animation::StateMotion.clip("anim.idle")),
        Garnet::Animation::StateNode.new("surge", Garnet::Animation::StateMotion.clip("anim.surge")),
      ], [
        Garnet::Animation::Transition.new("idle", "surge", duration: 0.1, conditions: [
          Garnet::Animation::Condition.new("boost", Garnet::Animation::ConditionOp::Eq, bool_value: true),
        ]),
      ])],
    )

    world = Garnet::World.new
    world.add_resource(registry)
    world.add_plugin(Garnet::SceneData::AnimatorPlugin.new(registry: registry))
    library = world.resource(Garnet::SceneData::AnimationLibrary)
    library.register_clip("anim.idle", idle)
    library.register_clip("anim.surge", surge)
    library.register_graph("animgraph.boat", graph)

    entity = world.spawn(
      Garnet::Scene::Components::Transform3D.new,
      Garnet::SceneData::Animator.new(graph: "animgraph.boat", autoplay: true),
    )

    world.frame(0.1_f32)
    entity[Garnet::SceneData::Animator].active_state.should eq("idle")
    entity[Garnet::Scene::Components::Transform3D].position.y.should be_close(1.0_f32, 0.05_f32)

    entity[Garnet::SceneData::Animator].set_bool("boost", true)
    world.frame(0.15_f32)
    world.frame(0.15_f32)
    entity[Garnet::SceneData::Animator].active_state.should eq("surge")
    entity[Garnet::Scene::Components::Transform3D].position.y.should be_close(5.0_f32, 0.1_f32)
  end
end

describe Garnet::SceneData::Animator do
  it "applies linked values and held properties together and reports graph clip events" do
    registry = Garnet::SceneData::Registry.new
    registry.register(DemoLanternData, DemoLanternComponent, live: true) { |data| data.component }
    world = Garnet::World.new
    world.add_resource(registry)
    world.add_plugin(Garnet::SceneData::AnimatorPlugin.new(registry: registry))
    library = world.resource(Garnet::SceneData::AnimationLibrary)
    clip = Garnet::Animation::PropertyClip.from_json(%({"version":1,"name":"pulse","duration":1,"tracks":[{"path":"control.power","keyframes":[{"time":0,"values":[0.8]}]},{"path":"demo.lantern.lit","keyframes":[{"time":0,"literal":false}]}],"links":[{"source":"control.power","target":"demo.lantern.glow","scale":10}],"events":[{"time":0.1,"name":"shine"}]}))
    library.register_clip("pulse", clip)
    library.register_graph("light", Garnet::SceneData::AnimGraphDocument.blank("pulse").graph)
    entity = world.spawn(DemoLanternComponent.new, Garnet::SceneData::Animator.new(graph: "light"))
    world.frame(0.2_f32)
    entity[DemoLanternComponent].glow.should eq(8_f32)
    entity[DemoLanternComponent].lit?.should be_false
    entity[Garnet::SceneData::Animator].recent_events.map(&.name).should eq(["shine"])
  end
end

describe Garnet::SceneData::PropertyMixer do
  it "plays mirrored sprite cells from a motion override and traces the selected clip" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::World3D.register(registry)
    registry.asset("koa", "texture")
    world = Garnet::World.new
    world.add_resource(registry)
    world.add_plugin(Garnet::SceneData::AnimatorPlugin.new(registry: registry))
    world.add_plugin(Garnet::Scene::Flipbook3DPlugin.new)
    library = world.resource(Garnet::SceneData::AnimationLibrary)
    sheet = Garnet::Animation::SpriteSequence.grid("koa", 32, 32, 16, 16, 5.0)
    sheet.directions["west"] = Garnet::Animation::SpriteDirection.new(1, true)
    sheet.frames[1] = Garnet::Animation::SpriteFrame.new(1, 0.2, {0.25, 0.75})
    library.register_clip("swim", Garnet::Animation::PropertyClip.new("swim", 0.4, sprite: sheet))
    library.register_graph("hero", Garnet::SceneData::AnimGraphDocument.blank("walk").graph)
    player = Garnet::SceneData::Animator.new(graph: "hero")
    player.face("west")
    player.override_motions({"walk" => "swim"})
    player.record(2)
    entity = world.spawn(player, Garnet::Scene::Components::Flipbook3D.new(width: 3_f32))
    world.frame(0.25_f32)
    sprite = entity[Garnet::Scene::Components::Flipbook3D]
    sprite.width.should eq(3_f32)
    sprite.frame.should eq(1)
    sprite.row.should eq(1)
    sprite.flip_x?.should be_true
    sprite.pivot_x.should eq(0.75_f32)
    sprite.playing?.should be_false
    player.evaluator.try(&.history.last.poses.first.to_samples.first.clip).should eq("swim")
  end
end

describe Garnet::SceneData::PropertyMixer do
  it "weights the first layer from authored channels and releases missing channels after fading" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    world = Garnet::World.new
    entity = world.spawn(Garnet::Scene::Components::Transform3D.new(position: Garnet::Math::Vec3.new(0_f32, 2_f32, 0_f32)))
    path = "garnet.transform3d.y"
    clips = {"high" => Garnet::Animation::PropertyClip.new("high", 1.0, tracks: [
      Garnet::Animation::PropertyTrack.new(path, [Garnet::Animation::PropertyKeyframe.new(0.0, [10.0])]),
    ])}
    sample = Garnet::Animation::ClipSample.new("high", 0.0, 1_f32, true)
    empty = [] of Garnet::Animation::ClipSample
    rest = {} of String => Array(Float64)
    cache = {} of Tuple(UInt64, String) => Garnet::SceneData::Registry::Values
    [0_f32, 0_f32, 0.5_f32, 1_f32].zip([6.0, 6.0, 4.0, 2.0]).each do |alpha, expected|
      layer = Garnet::Animation::LayerEvaluation.new("base", "idle", 0.5_f32, false, nil, [sample], empty, alpha)
      values, _ = Garnet::SceneData::PropertyMixer.sample([layer], clips, rest: rest, entity: entity, registry: registry, cache: cache)
      values[path].first.should eq(expected)
      Garnet::SceneData::AnimationBinding.apply_samples(entity, values, registry)
    end
    rest.should be_empty
    mask = Garnet::Animation::BoneMask.new("arms", {"property:#{path}" => 0.25_f32})
    layer = Garnet::Animation::LayerEvaluation.new("base", "idle", 1_f32, false, mask, nil, [sample], 1_f32)
    trace = [] of Garnet::SceneData::PropertyMixer::Contribution
    values, _ = Garnet::SceneData::PropertyMixer.sample([layer], clips, contributions: trace, entity: entity, registry: registry)
    values[path].should eq([4.0])
    trace.first.before.should eq([2.0])
    trace.first.after.should eq([4.0])
    issues = Set(String).new
    Garnet::SceneData::AnimationBinding.apply_samples(entity, {"absent/position" => [1.0, 2.0, 3.0], "unknown.field" => [1.0]}, registry, diagnostics: issues)
    issues.should contain("absent/position · Missing target absent")
    issues.should contain("unknown.field · Unknown component")
  end
end

describe "Typed animation cues" do
  it "offers editable nested payloads from registered types without firing callbacks" do
    registry = Garnet::SceneData::Registry.new
    registry.on_animation_cue("fx", "step", NamedTuple(gain: Float64, ground: String, flags: NamedTuple(wet: Bool))) { |_, _, _| fail "dispatched" }
    fields = registry.animation_cues[{"fx", "step"}].template || fail "missing template"
    fields.should eq(JSON.parse(%({"gain":0.0,"ground":"","flags":{"wet":false}})))
  end

  it "validates without dispatch in previews and delivers only freshly crossed valid events" do
    registry = Garnet::SceneData::Registry.new
    received = [] of Int32
    registry.on_animation_cue("sound", "step", Int32) { |_, _, value| received << value }
    cue = Garnet::Animation::ClipEvent.new(0.1, "step", receiver: "sound", data: JSON.parse("42"))
    registry.route_animation_cue(Garnet::Animation::FiredEvent.from_event("clip", "walk", cue)).should be_nil
    received.should be_empty
    world = Garnet::World.new
    world.add_plugin(Garnet::SceneData::AnimatorPlugin.new(registry: registry))
    clip = Garnet::Animation::PropertyClip.new("walk", 1.0, events: [cue, cue.copy_with(time: 0.2, data: JSON.parse("true"))])
    world.resource(Garnet::SceneData::AnimationLibrary).register_clip("walk", clip)
    entity = world.spawn(Garnet::SceneData::Animator.new(clip: "walk"))
    world.frame(0.3_f32)
    animator = entity[Garnet::SceneData::Animator]
    animator.state.diagnostics.first.should contain("sound.step expected Int32")
    animator.pause
    world.frame(0.3_f32)
    received.should eq([42])
  end
end

describe Garnet::SceneData::AnimationBinding do
  it "addresses exact scene IDs across branches and refuses ambiguous short paths" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    world = Garnet::World.new
    root = world.spawn(Garnet::SceneData::SceneNode.new("rig", 1_u64))
    left = world.spawn(Garnet::SceneData::SceneNode.new("left.hand", 1_u64), Garnet::Scene::Components::Transform3D.new)
    right = world.spawn(Garnet::SceneData::SceneNode.new("right.hand", 1_u64), Garnet::Scene::Components::Transform3D.new)
    root << left
    root << right
    issues = Set(String).new
    Garnet::SceneData::AnimationBinding.apply_samples(root, {"hand/position" => [5.0, 0.0, 0.0]}, registry, diagnostics: issues)
    issues.size.should eq(1)
    Garnet::SceneData::AnimationBinding.apply_samples(left, {"@right.hand/position" => [2.0, 0.0, 0.0]}, registry)
    left[Garnet::Scene::Components::Transform3D].position.x.should eq(0)
    right[Garnet::Scene::Components::Transform3D].position.x.should eq(2)
  end
end

describe Garnet::SceneData::RigPlayback do
  it "samples bind-relative joint tracks from the same clock as the game animator" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::World3D.register(registry)
    world = Garnet::World.new
    world.add_resource(registry)
    world.add_plugin(Garnet::SceneData::AnimatorPlugin.new(registry: registry))
    library = world.resource(Garnet::SceneData::AnimationLibrary)
    asset = Garnet::Model::Asset.new([Garnet::Model::Node.new("root", nil, transform: Garnet::Math::Transform3D.new)])
    library.register_rig("boat", asset)
    rig = library.rig?("boat") || fail "Missing registered rig"
    clip = Garnet::Animation::PropertyClip.new("roll", 1.0)
    clip = rig.key(clip, 0.0, "root", "move", [0.0, 0.0, 0.0])
    clip = rig.key(clip, 1.0, "root", "move", [2.0, 0.0, 0.0])
    library.register_clip("roll", clip)
    state = Garnet::Animation::StateNode.new("test", Garnet::Animation::StateMotion.clip("roll"))
    layer = Garnet::Animation::GraphLayer.new("base", "test", [state])
    library.register_graph("controller", Garnet::Animation::AnimationGraph.new(layers: [layer]))
    direct = world.spawn(Garnet::Scene::Components::Model3D.new("boat"), Garnet::SceneData::Animator.new(clip: "roll"))
    graph = world.spawn(Garnet::Scene::Components::Model3D.new("boat"), Garnet::SceneData::Animator.new(graph: "controller"))
    world.frame(0.25_f32)
    [direct, graph].each do |entity|
      playback = entity[Garnet::SceneData::Animator].state
      playback.diagnostics.should be_empty
      (playback.rig.pose || fail "No pose").joint_position(0).x.should be_close(0.5, 0.001)
    end
  end
end

it "permits sibling model textures within the project and rejects external resources" do
  root = File.realpath(__DIR__)
  Garnet::SceneData::AnimationLibrary.rig_resource(root, __FILE__).should eq(File.realpath(__FILE__))
  expect_raises(ArgumentError, /outside project/) do
    Garnet::SceneData::AnimationLibrary.rig_resource(root, File.join(root, "..", "shard.yml"))
  end
end

describe Garnet::SceneData::PropertyMixer do
  it "keeps held values on the outgoing state until the authored switch point" do
    clips = ["left", "right"].to_h do |name|
      key = Garnet::Animation::PropertyKeyframe.held(0.0, JSON::Any.new(name))
      track = Garnet::Animation::PropertyTrack.new("demo.sprite", [key])
      {name, Garnet::Animation::PropertyClip.new(name, 1.0, tracks: [track])}
    end
    first = Garnet::Animation::ClipSample.new("left", 0.4, 1_f32, false)
    second = Garnet::Animation::ClipSample.new("right", 0.2, 1_f32, false)
    layer = Garnet::Animation::LayerEvaluation.new("base", "right", 1_f32, false, nil, [first], [second], 0.7_f32, switch_at: 0.8_f32)
    Garnet::SceneData::PropertyMixer.sample([layer], clips).last["demo.sprite"].as_s.should eq("left")
    Garnet::SceneData::PropertyMixer.sample([layer.copy_with(blend_alpha: 0.8_f32)], clips).last["demo.sprite"].as_s.should eq("right")
  end
end

describe Garnet::SceneData::PropertyMixer do
  it "places a prop across parents with the same mirrored offset as sprite preview" do
    world = Garnet::World.new
    scene = Garnet::Scene.new
    actor = world.spawn(Garnet::Scene::Components::Transform3D.new(2, 3, 0), Garnet::Scene::Components::Flipbook3D.new(width: 2_f32, height: 2_f32))
    parent = world.spawn(Garnet::Scene::Components::Transform3D.new(7, 4, 0))
    prop = world.spawn(Garnet::Scene::Components::Transform3D.new)
    world.reparent(prop, parent)
    sheet = Garnet::Animation::SpriteSequence.grid("test", 16, 16, 16, 16, 1.0)
    sheet.frames[0].anchors["hand"] = {0.75, 0.5}
    sheet.attachments["@tool"] = "hand"
    sheet.directions["left"] = Garnet::Animation::SpriteDirection.new(0, true)
    errors = Set(String).new
    Garnet::SceneData::PropertyMixer.place_props(actor, sheet.pose(0.0, "left"), {"tool" => prop}, errors)
    scene.world_position_3d(prop).should eq(Garnet::Math::Vec3.new(1.5, 4, 0))
    errors.should be_empty
    Garnet::SceneData::PropertyMixer.place_props(actor, sheet.pose(0.0), {"tool" => actor}, errors)
    errors.size.should eq(1)
  ensure
    world.try &.close
  end
end

describe Garnet::SceneData::PropertyTrace do
  it "attributes an animation and a later gameplay override on the same field in order" do
    world = Garnet::World.new
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    world.add_plugin(Garnet::SceneData::AnimatorPlugin.new(registry: registry))
    actor = world.spawn(Garnet::Scene::Components::Transform3D.new, Garnet::SceneData::Animator.new(clip: "rise"))
    track = Garnet::Animation::PropertyTrack.new("garnet.transform3d.y", [Garnet::Animation::PropertyKeyframe.new(0.0, [2.0])])
    world.resource(Garnet::SceneData::AnimationLibrary).register_clip("rise", Garnet::Animation::PropertyClip.new("rise", 1.0, tracks: [track]))
    world.schedule.add(:post_update, name: "ground") { |_, _| actor << Garnet::Scene::Components::Transform3D.new(0, 1, 0) }
    trace = Garnet::SceneData::PropertyTrace.new(registry, actor, "hero", "garnet.transform3d", "y")
    world.frame(0.1_f32)
    trace.changes.map(&.system).should eq(["rise", "ground"])
    trace.value.to_f.should eq(1.0)
    trace.changes.last.file.should eq(__FILE__)
    trace.changes.last.origin.should eq("registration")
    trace.close
    world.schedule.boundary_probe.should be_nil
    world.write_probe.should be_nil
  ensure
    world.try &.close
  end

  it "retains transient writes even when a system restores the original value" do
    world = Garnet::World.new
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    actor = world.spawn(Garnet::Scene::Components::Transform3D.new)
    world.schedule.add(:update, name: "transient") do |active, _|
      active.set(actor, Garnet::Scene::Components::Transform3D.new(0, 2, 0))
      active.set(actor, Garnet::Scene::Components::Transform3D.new)
    end
    trace = Garnet::SceneData::PropertyTrace.new(registry, actor, "hero", "garnet.transform3d", "y")
    world.frame(0.1_f32)
    trace.changes.map(&.after.to_f).should eq([2.0, 0.0])
    trace.changes.map(&.system).should eq(["transient", "transient"])
    trace.changes.map(&.origin).should eq(["write", "write"])
    trace.changes.first.file.should eq(__FILE__)
    trace.changes.first.line.should_not eq(trace.changes.last.line)
    trace.close
  ensure
    world.try &.close
  end
end
