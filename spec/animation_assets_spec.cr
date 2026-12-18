require "spec"
require "../src/garnet-scene-data"

private alias SD = Garnet::SceneData

private def ops(json : String) : Array(JSON::Any)
  JSON.parse(json).as_a
end

describe SD::AnimClipDocument do
  it "edits tracks, keyframes, and events atomically with undo/redo and revision guards" do
    doc = SD::AnimClipDocument.blank("door_open", 2.0, false)
    doc.kind.should eq("anim")
    inverse = doc.apply_json(ops(<<-JSON), expected_revision: 0_u64)
      [{"op":"add_track","path":"door.y","keyframes":[{"time":0.0,"values":[0.0]},{"time":1.0,"values":[2.0],"easing":"ease_out"}]},
       {"op":"set_keyframe","path":"door.y","time":2.0,"values":[4.0],"easing":"linear"},
       {"op":"add_event","time":0.5,"name":"creak","payload":"hinge"}]
      JSON
    doc.revision.should eq(1_u64)
    doc.clip.sample(1.5)["door.y"].first.should be_close(3.75, 1e-6)
    doc.clip.crossed_events(0.0, 1.0).map(&.name).should eq(["creak"])
    doc.undo.should be_true
    doc.clip.tracks.should be_empty
    doc.redo.should be_true
    doc.apply_json(inverse)
    doc.clip.tracks.should be_empty
    conflict = expect_raises(SD::Error) { doc.apply_json(ops(%([{"op":"set_duration","duration":3.0}])), expected_revision: 0_u64) }
    conflict.code.should eq("revision_conflict")
  end

  it "moves, scales, eases, tangents, pastes and pose-keys keyframes and names failures" do
    doc = SD::AnimClipDocument.blank("bob", 2.0)
    doc.apply_json(ops(<<-JSON))
      [{"op":"set_pose_key","time":0.0,"values":{"hero.position":[0,0,0],"hero.alpha":[1]}},
       {"op":"set_pose_key","time":1.0,"values":{"hero.position":[0,2,0]},"easing":"linear"},
       {"op":"set_keyframe","path":"hero.alpha","time":1.0,"values":[0]}]
      JSON
    doc.clip.track?("hero.position").try(&.keyframes.first.easing).should eq("curve")
    doc.apply_json(ops(<<-JSON))
      [{"op":"move_keys","keys":[{"path":"hero.alpha","time":1.0}],"offset":0.5},
       {"op":"scale_keys","keys":[{"path":"hero.position","time":1.0}],"factor":0.5},
       {"op":"set_tangents","keys":[{"path":"hero.position","time":0.0}],"mode":"free","component":1,"out_slope":6.0},
       {"op":"set_easing","keys":[{"path":"hero.alpha","time":0.0}],"easing":"hold"}]
      JSON
    alpha = doc.clip.track?("hero.alpha") || fail "no alpha"
    alpha.keyframes.map(&.time).should eq([0.0, 1.5])
    alpha.sample(1.0).should eq([1.0])
    position = doc.clip.track?("hero.position") || fail "no position"
    position.keyframes.map(&.time).should eq([0.0, 0.5])
    position.keyframes.first.tangent(1).out_slope.should eq(6.0)

    clipboard = Garnet::Animation::ClipEdits.copy_keys(doc.clip, [Garnet::Animation::KeyRef.new("hero.alpha", 1.5)])
    doc.apply_json([JSON::Any.new({"op" => JSON::Any.new("paste_keys"), "clipboard" => clipboard, "time" => JSON::Any.new(0.75)})])
    (doc.clip.track?("hero.alpha") || fail "no alpha").keyframes.map(&.time).should eq([0.0, 0.75, 1.5])

    revision = doc.revision
    error = expect_raises(SD::Error) { doc.apply_json(ops(%([{"op":"move_keys","keys":[{"path":"hero.alpha","time":9}],"offset":1}]))) }
    error.domain_code.should eq("unknown_key")
    error = expect_raises(SD::Error) { doc.apply_json(ops(%([{"op":"move_keys","keys":[{"path":"hero.alpha","time":0}],"offset":-1}]))) }
    error.path.should eq("operations.0")
    doc.revision.should eq(revision)
  end

  it "keeps markers and diffs two clips into operations" do
    doc = SD::AnimClipDocument.blank("bob", 2.0)
    doc.apply_json(ops(%([{"op":"add_marker","name":"apex","time":1.0},{"op":"set_marker","name":"apex","to":"top","time":0.75}])))
    doc.clip.marker_time("top").should eq(0.75)
    expect_raises(SD::Error) { doc.apply_json(ops(%([{"op":"add_marker","name":"top","time":0.1}]))) }
    expect_raises(SD::Error) { doc.apply_json(ops(%([{"op":"add_marker","name":"late","time":9}]))) }

    target = doc.clip.with(duration: 3.0, events: [Garnet::Animation::ClipEvent.new(1.0, "step")],
      tracks: [Garnet::Animation::PropertyTrack.new("x", [Garnet::Animation::PropertyKeyframe.new(0.0, [1.0])])])
    diff = SD::AnimClipDocument.operations(doc.clip, target)
    diff.map(&.["op"].as_s).should eq(["set_duration", "set_track", "set_events"])
    doc.apply_json(diff)
    doc.clip.to_json.should eq(target.to_json)
    SD::AnimClipDocument.operations(doc.clip, target).should be_empty
    doc.apply_json(ops(%([{"op":"rename_track","path":"x","to":"y"},{"op":"remove_marker","name":"top"}])))
    doc.clip.tracks.map(&.path).should eq(["y"])
    doc.clip.markers.should be_empty
  end
end

describe SD::AnimGraphDocument do
  it "edits parameters, states, blend spaces, transitions, layers and positions with undo/redo" do
    doc = SD::AnimGraphDocument.blank("idle")
    doc.kind.should eq("animgraph")
    doc.apply_json(ops(<<-JSON), expected_revision: 0_u64)
      [{"op":"set_parameter","name":"speed","kind":"float","default":0.0},
       {"op":"set_parameter","name":"jump","kind":"trigger"},
       {"op":"set_state","layer":"base","name":"locomotion","motion":{"type":"blend1d","parameter":"speed","samples":[{"clip":"idle","threshold":0.0},{"clip":"run","threshold":6.0}]},"position":[200,0]},
       {"op":"set_state","layer":"base","name":"jump","motion":{"type":"clip","clip":"jump","loop":false}},
       {"op":"add_transition","layer":"base","from":"idle","to":"locomotion","duration":0.15,"conditions":[{"parameter":"speed","op":"gt","value":0.1}]},
       {"op":"add_transition","layer":"base","to":"jump","duration":0.1,"conditions":[{"parameter":"jump","op":"trigger"}]},
       {"op":"set_layer_mask","layer":"base","mask":{"name":"full","weights":{"hips":1.0}}}]
      JSON
    layer = doc.graph.layers.first
    layer.states.map(&.name).should eq(["idle", "locomotion", "jump"])
    layer.state("locomotion").position.should eq({200.0, 0.0})

    doc.apply_json(ops(<<-JSON))
      [{"op":"set_state","layer":"base","name":"locomotion","motion":{"type":"clip","clip":"walk"}},
       {"op":"set_graph_node_position","layer":"base","state":"jump","position":[40,120]},
       {"op":"rename_parameter","name":"speed","to":"velocity"},
       {"op":"rename_state","layer":"base","name":"idle","to":"rest"},
       {"op":"set_transition","layer":"base","index":0,"duration":0.3,"has_exit_time":true},
       {"op":"set_layer","name":"base","weight":0.5},
       {"op":"add_layer","name":"upper","initial_state":"wave","states":[{"name":"wave","motion":{"type":"clip","clip":"wave"}}]},
       {"op":"set_initial_state","layer":"base","state":"jump"}]
      JSON
    layer = doc.graph.layers.first
    layer.state("locomotion").position.should eq({200.0, 0.0})
    layer.state("jump").position.should eq({40.0, 120.0})
    layer.initial_state.should eq("jump")
    layer.transitions.first.from.should eq("rest")
    layer.transitions.first.duration.should eq(0.3)
    layer.transitions.first.has_exit_time.should be_true
    layer.transitions.first.conditions.first.parameter.should eq("velocity")
    layer.weight.should eq(0.5_f32)
    doc.graph.layers.map(&.name).should eq(["base", "upper"])

    error = expect_raises(SD::Error) { doc.apply_json(ops(%([{"op":"remove_state","layer":"base","name":"nope"}]))) }
    error.domain_code.should eq("unknown_state")
    error = expect_raises(SD::Error) { doc.apply_json(ops(%([{"op":"set_transition","layer":"base","index":7,"duration":1}]))) }
    error.code.should eq("out_of_range")
    error = expect_raises(SD::Error) { doc.apply_json(ops(%([{"op":"set_initial_state","layer":"base","state":"rest"},{"op":"remove_state","layer":"base","name":"rest"}]))) }
    error.path.should eq("operations.1")

    doc.apply_json(ops(%([{"op":"remove_state","layer":"base","name":"rest"}])))
    doc.graph.layers.first.transitions.size.should eq(1)
    doc.undo.should be_true
    doc.graph.layers.first.transitions.size.should eq(2)
    doc.undo.should be_true
    doc.undo.should be_true
    doc.graph.parameters.should be_empty
    doc.redo.should be_true
    doc.graph.parameters.map(&.name).should eq(["speed", "jump"])
  end

  it "publishes schemas and error codes through the document registry" do
    registry = SD::DocumentRegistry.default
    registry["anim"].operations_schema(SD::Registry.new)["items"]["properties"]["op"]["enum"].as_a.should contain("move_keys")
    registry["animgraph"].error_codes.keys.should contain("unknown_state")
    registry["animgraph"].create_blank(SD::Registry.new).as(SD::AnimGraphDocument).graph.layers.first.initial_state.should eq("idle")
  end
end

describe SD::AnimClipDocument do
  it "retains a linked property through edits, rename, undo and save" do
    doc = SD::AnimClipDocument.blank
    doc.apply_json(ops(%([{"op":"set_frame_rate","frame_rate":24},{"op":"add_track","path":"a.x","keyframes":[{"time":0,"values":[0.5]}]},{"op":"set_link","source":"a.x","target":"b.power","scale":4}])))
    doc.clip.frame_rate.should eq(24.0)
    doc.apply_json(ops(%([{"op":"rename_track","path":"a.x","to":"a.z"}])))
    doc.clip.links.first.source.should eq("a.z")
    expect_raises(SD::Error) { doc.apply_json(ops(%([{"op":"remove_track","path":"a.z"}]))) }
    doc.undo.should be_true
    doc.clip.links.first.source.should eq("a.x")
    SD::AnimClipDocument.new(doc.tree).clip.sample(0.0)["b.power"].should eq([2.0])
    doc.apply_json(ops(%([{"op":"remove_link","target":"b.power"}])))
    doc.clip.links.should be_empty
  end
end

describe SD::AnimGraphDocument do
  it "moves transition priority atomically and restores the order on undo" do
    doc = SD::AnimGraphDocument.blank
    doc.apply_json(ops(<<-JSON))
      [
      {"op":"set_state","layer":"base","name":"run","motion":{"type":"clip","clip":"run"}},
      {"op":"add_transition","layer":"base","from":"idle","to":"run","duration":0.2,"has_exit_time":true},
      {"op":"add_transition","layer":"base","from":"idle","to":"run","duration":0.5,"has_exit_time":true}
      ]
      JSON
    doc.apply_json(ops(%([{"op":"move_transition","layer":"base","index":1,"to_index":0}])))
    doc.graph.layers.first.transitions.map(&.duration).should eq([0.5, 0.2])
    doc.undo.should be_true
    doc.graph.layers.first.transitions.map(&.duration).should eq([0.2, 0.5])
  end
end

describe "animation production controls" do
  it "saves sprite edits and typed cues as one reversible change" do
    doc = SD::AnimClipDocument.blank
    before = doc.tree
    sheet = Garnet::Animation::SpriteSequence.grid("koa", 64, 32, 16, 16, 8.0)
    doc.apply_json([
      JSON.parse({op: "set_sprite", sprite: sheet}.to_json),
      JSON.parse({op: "add_event", time: 0.3, name: "step", duration: 0.2, receiver: "feet", data: {gain: 1}}.to_json),
    ])
    copy = SD::AnimClipDocument.new(doc.tree)
    copy.clip.sprite_pose(0.26).try(&.index).should eq(2)
    copy.clip.events.first.data.try(&.["gain"].as_i).should eq(1)
    doc.undo.should be_true
    doc.tree.should eq(before)
    doc.redo.should be_true
    doc.tree.should eq(copy.tree)
  end

  it "keeps lifecycle cues through motion edits and timing settings through reload" do
    doc = SD::AnimGraphDocument.blank
    doc.apply_json(ops(<<-JSON))
      [
        {"op":"set_state","name":"run","layer":"base","motion":{"type":"clip","clip":"run"},"on_enter":"start"},
        {"op":"set_state","name":"run","layer":"base","motion":{"type":"clip","clip":"sprint"}},
        {"op":"add_transition","layer":"base","from":"idle","to":"run"},
        {"op":"set_transition","layer":"base","index":0,"offset":0.4,"sync_phase":true,"interruptible":false,"easing":"ease_out"}
      ]
      JSON
    layer = SD::AnimGraphDocument.new(doc.tree).graph.layers.first
    layer.state("run").on_enter.should eq("start")
    rule = layer.transitions.first
    rule.offset.should eq(0.4)
    rule.sync_phase.should be_true
    rule.interruptible.should be_false
    rule.easing.should eq("ease_out")
  end
end

describe "controller composition" do
  it "edits reusable regions independently and restores an entire variant on redo" do
    doc = SD::AnimGraphDocument.blank
    before = doc.tree
    doc.apply_json(ops(<<-JSON))
      [
        {"op":"set_machine","name":"feet","initial_state":"idle","states":[{"name":"idle","motion":{"type":"clip","clip":"walk"}}]},
        {"op":"set_state","name":"idle","layer":"base","machine":"feet","history":true,"comment":"Grounded"},
        {"op":"set_state","name":"idle","layer":"feet","motion":{"type":"clip","clip":"run"}},
        {"op":"set_animation_set","name":"Koa","overrides":{"run":"sprint"}}
      ]
      JSON
    copy = SD::AnimGraphDocument.new(doc.tree)
    copy.graph.machines["feet"].state("idle").motion.clip.should eq("run")
    copy.graph.layers.first.state("idle").comment.should eq("Grounded")
    copy.graph.sets["Koa"]["run"].should eq("sprint")
    doc.undo.should be_true
    doc.tree.should eq(before)
    doc.redo.should be_true
    doc.tree.should eq(copy.tree)
  end
end

describe "Scene target repair" do
  it "repairs exact targets including formula dependencies as one reversible edit" do
    doc = SD::AnimClipDocument.blank
    doc.apply_json(ops(<<-JSON))
      [{"op":"add_track","path":"@old/demo.power","keyframes":[{"time":0.0,"values":[2.0]}]},
       {"op":"add_track","path":"@old2/demo.power","keyframes":[{"time":0.0,"values":[3.0]}]},
       {"op":"set_link","source":"@old2/demo.power","target":"@old/demo.glow","formula":"v + extra","inputs":{"extra":"@old/demo.power"}}]
      JSON
    before = doc.to_json
    doc.apply_json(ops(%([{"op":"rebind_target","from":"old","to":"new"}])))
    doc.clip.sample(0.0)["@new/demo.glow"].should eq([5.0])
    doc.clip.track?("@old2/demo.power").should_not be_nil
    doc.undo.should be_true
    doc.to_json.should eq(before)
  end
end
