require "spec"
require "../src/garnet-scene-data/world_3d"
require "garnet-ui/testing"
require "file_utils"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/standard_3d"
require "../src/garnet-scene-data/editor/workspace"

private def anim_spec_font : Garnet::Text::FontFamily
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
end

private def make_anim_project(name : String) : String
  dir = File.join(Dir.tempdir, "garnet_anim_mode_#{name}_#{Process.pid}_#{Random.rand(100_000)}")
  Dir.mkdir_p(File.join(dir, "assets", "scenes"))
  Dir.mkdir_p(File.join(dir, "assets", "animations"))
  File.write(File.join(dir, "garnet.project.json"), {
    "schema"  => 1,
    "name"    => "Anim#{name}",
    "app_id"  => "org.example.anim#{name.downcase}",
    "assets"  => {"roots" => ["assets"]},
    "scenes"  => {"start" => "main"},
    "targets" => {"desktop" => {"backend" => "gl"}},
  }.to_json)
  File.write(File.join(dir, "assets", "scenes", "main.scene.json"), %({"version":1,"root":{"id":"world"}}))
  File.write(File.join(dir, "assets", "scenes", "main.scene.json.garnet.json"), {
    "version" => 1,
    "guid"    => "00000000-0000-4000-8000-000000000001",
    "kind"    => "scene",
    "id"      => "main",
  }.to_json)
  dir
end

private def wait_anim(timeout : Time::Span = 8.seconds, & : -> Bool) : Bool
  deadline = Time.instant + timeout
  until Time.instant >= deadline
    return true if yield
    sleep 15.milliseconds
  end
  false
end

describe "Animation mode" do
  it "previews staged drivers and keys a held property without an existing track" do
    doc = Garnet::SceneData::AnimClipDocument.blank
    doc.apply_json([
      JSON.parse({op: "add_track", path: "demo.source", keyframes: [{time: 0.0, values: [2.0]}]}.to_json),
      JSON.parse({op: "set_link", source: "demo.source", target: "demo.output", scale: 2, offset: 1}.to_json),
      Garnet::Editor::AnimationInspector.held_key_op("garnet.visibility.visible", 0.0, JSON::Any.new(false), false),
      Garnet::Editor::AnimationInspector.held_key_op("garnet.visibility.visible", 0.5, JSON::Any.new(true), true),
    ])
    doc.clip.held_values(0.3)["garnet.visibility.visible"].as_bool.should be_false
    doc.clip.held_values(0.5)["garnet.visibility.visible"].as_bool.should be_true
    preview = Garnet::Editor::AnimationPreview.new
    preview.preview_property_edit("demo", "source", [6.0], Garnet::SceneData::Registry.new)
    preview.sampled_properties(doc.clip, 0.0)["demo.output"].should eq([13.0])
    preview.current_subject_pose(doc.clip)["demo.source"].should eq([6.0])
    preview.clear_staged_pose
    preview.sampled_properties(doc.clip, 0.0)["demo.output"].should eq([5.0])
  end

  it "retains scalar transform drivers and diagnoses broken component paths" do
    doc = Garnet::SceneData::AnimClipDocument.blank
    doc.apply_json([
      JSON.parse({op: "add_track", path: "garnet.transform3d.y", keyframes: [{time: 0.0, values: [1.0]}]}.to_json),
      JSON.parse({op: "set_link", source: "garnet.transform3d.y", target: "missing.output"}.to_json),
    ])
    preview = Garnet::Editor::AnimationPreview.new
    pose = preview.expand_pose(doc.clip, {"subject.position" => [1.0, 3.0, 4.0]})
    pose["garnet.transform3d.y"].should eq([3.0])
    pose.has_key?("subject.position").should be_false
    Garnet::SceneData::AnimationBinding.issues(doc.clip, Garnet::SceneData::Registry.new).should eq(["missing.output · Unknown component"])
  end

  it "projects AnimationGraph layers to UIGraph and translates canvas edits into AnimGraphDocument operations" do
    doc = Garnet::SceneData::AnimGraphDocument.blank("idle")
    reg = Garnet::Editor::AnimationGraphProjection.registry
    canvas = Garnet::Editor::AnimationGraphProjection.build(doc.graph, "base", reg)

    canvas.node?("entry").should_not be_nil
    canvas.node?("any").should_not be_nil
    idle_id = Garnet::Editor::AnimationGraphProjection.node_id_for_state(canvas, "idle") || fail("Missing idle node")
    canvas.edges.any? { |edge| edge.from.node == "entry" && edge.to.node == idle_id }.should be_true

    placed = Garnet::Editor::AnimationGraphProjection.arrange(doc.graph.layers.first)
    doc.apply_json(placed)
    doc.graph.layers.first.state("idle").position.should eq({40.0, 40.0})
    doc.undo.should be_true

    # Add a Blend1D state on the canvas -> auto-creates float param `blend` + state node
    add_op = Garnet::UIGraph::AddNode.new("n_run", Garnet::Editor::AnimationGraphProjection::NODE_BLEND1D, 260.0, 80.0, title: "run")
    ops = Garnet::Editor::AnimationGraphProjection.translate_operations(doc.graph, "base", canvas, [add_op.as(Garnet::UIGraph::Operation)], default_clip: "walk")
    doc.apply_json(ops)
    doc.graph.parameters.find(&.name.==("blend")).should_not be_nil
    doc.graph.layers.first.states.find(&.name.==("run")).should_not be_nil

    # Connect idle -> run and move run
    canvas = Garnet::Editor::AnimationGraphProjection.build(doc.graph, "base", reg)
    run_id = Garnet::Editor::AnimationGraphProjection.node_id_for_state(canvas, "run") || fail("Missing run node")
    connect_op = Garnet::UIGraph::Connect.new(
      Garnet::UIGraph::PortRef.new(idle_id, "out"),
      Garnet::UIGraph::PortRef.new(run_id, "in"),
    )
    move_op = Garnet::UIGraph::MoveNodes.new([run_id], 40.0, -20.0)
    ops = Garnet::Editor::AnimationGraphProjection.translate_operations(doc.graph, "base", canvas,
      [connect_op.as(Garnet::UIGraph::Operation), move_op.as(Garnet::UIGraph::Operation)])
    doc.apply_json(ops)

    layer = doc.graph.layers.first
    layer.transitions.size.should eq 1
    layer.transitions.first.from.should eq "idle"
    layer.transitions.first.to.should eq "run"
    layer.state("run").position.should eq({300.0, 60.0})

    # Rename state and disconnect transition
    canvas = Garnet::Editor::AnimationGraphProjection.build(doc.graph, "base", reg)
    rename_op = Garnet::UIGraph::SetTitle.new(run_id, "sprint")
    doc.apply_json(Garnet::Editor::AnimationGraphProjection.translate_operations(doc.graph, "base", canvas, [rename_op.as(Garnet::UIGraph::Operation)]))
    doc.graph.layers.first.states.find(&.name.==("sprint")).should_not be_nil
    doc.graph.layers.first.transitions.first.to.should eq "sprint"

    canvas = Garnet::Editor::AnimationGraphProjection.build(doc.graph, "base", reg)
    sprint_id = Garnet::Editor::AnimationGraphProjection.node_id_for_state(canvas, "sprint") || fail("Missing sprint node")
    disc_op = Garnet::UIGraph::Disconnect.new(
      to: Garnet::UIGraph::PortRef.new(sprint_id, "in"),
      from: Garnet::UIGraph::PortRef.new(idle_id, "out"),
    )
    doc.apply_json([JSON.parse({op: "add_transition", layer: "base", from: "idle", to: "sprint", duration: 0.3, has_exit_time: true}.to_json)])
    expect_raises(ArgumentError, /several transitions/) do
      Garnet::Editor::AnimationGraphProjection.translate_operations(doc.graph, "base", canvas, [disc_op.as(Garnet::UIGraph::Operation)])
    end
    doc.graph.layers.first.transitions.size.should eq(2)
    doc.undo
    doc.apply_json(Garnet::Editor::AnimationGraphProjection.translate_operations(doc.graph, "base", canvas, [disc_op.as(Garnet::UIGraph::Operation)]))
    doc.graph.layers.first.transitions.should be_empty
  end

  it "creates, edits, records, plays back, and saves clips and state machines inside Workspace" do
    dir = make_anim_project("Workbench")
    project = Garnet::Editor::Project.open(dir)
    session = Garnet::Editor::ProjectSession.new(project, ->(_proj : Garnet::Editor::Project) do
      reg = Garnet::SceneData::Registry.new
      Garnet::SceneData::Standard3D.register(reg)
      Garnet::SceneData::Standard2D.register(reg)
      Garnet::SceneData::World3D.register(reg)
      reg.asset("koa", "texture")
      reg.asset("target", "model")
      reg.asset("arm", "model")
      reg
    end)
    ws = Garnet::Editor::Workspace.new(
      session.active.document.to_json,
      anim_spec_font,
      File.join(dir, "out.scene.json"),
      project_session: session,
      keymap_path: File.join(dir, "keymap.json"),
    )

    begin
      ws.frame(1280_f32, 820_f32)
      ws.set_mode("animation", switch: true)
      ws.frame(1280_f32, 820_f32)

      mode = ws.plugins.mode("animation").mode.as(Garnet::Editor::AnimationMode)
      mode.preview.stage.should_not be_nil

      # 1. Create a new clip and wait for background import to auto-open it
      clip_rel = mode.create_new_clip("bounce") || fail("Expected clip path")
      wait_anim do
        ws.frame(1280_f32, 820_f32)
        mode.active_reference == clip_rel
      end.should be_true

      mode.timeline_view.should_not be_nil
      mode.curve_editor.should_not be_nil

      sidebar = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 820_f32)
      asset = sidebar.refresh.accessibility.find!(&.test_id.==("anim-asset:#{clip_rel}"))
      asset.bounds.width.should be > 150_f32
      sidebar.click(test_id: "anim-setup")
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh.accessibility.any?(&.test_id.==("anim-section:Keyboard shortcuts")).should be_true
      ws.bind_shortcut("animation.step_forward", ["shift+f7"])
      ws.keymap.resolve("shift+f7", "animation").try(&.id).should eq("animation.step_forward")
      ws.keymap.resolve("shift+f7", "scenes").should be_nil
      expect_raises(ArgumentError, /already runs/) { ws.bind_shortcut("animation.step_back", ["shift+f7"]) }
      expect_raises(ArgumentError, /Unknown key/) { ws.bind_shortcut("animation.step_back", ["shift+bad"]) }
      Garnet::Editor::Keymap.parse(File.read(File.join(dir, "keymap.json")))["animation.step_forward"].should eq(["shift+f7"])
      ws.bind_shortcut("animation.step_forward", nil)
      ws.keymap.keys("animation.step_forward").should eq(["period"])
      state = mode.layout_state
      mode.save_preset("Pose")
      mode.select_panel(:events)
      mode.layout_state.should_not eq(state)
      mode.load_preset("Pose")
      mode.layout_state.should eq(state)
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh

      sidebar.click(test_id: "anim-section:Clip")
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh.accessibility.any?(&.test_id.==("anim-clip-name")).should be_false
      sidebar.click(test_id: "anim-section:Clip")
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh.accessibility.any?(&.test_id.==("anim-clip-name")).should be_true

      # Switch between Dopesheet and Curves
      ws.run_command("animation.view_curves").should be_true
      ws.frame(1280_f32, 820_f32)
      mode.clip_sub_view.should eq Garnet::Editor::AnimationMode::ClipSubView::Curves
      ws.run_command("animation.view_dopesheet").should be_true
      ws.frame(1280_f32, 820_f32)

      # Author a position track + event on the open clip document
      clip_file = session.document(clip_rel)
      clip_doc = clip_file.document.as(Garnet::SceneData::AnimClipDocument)
      nodes = %w[shoulder elbow hand].map_with_index do |name, index|
        offset = Garnet::Math::Vec3.new(0_f32, index.zero? ? 0_f32 : 1_f32, 0_f32)
        Garnet::Model::Node.new(name, index.zero? ? nil : index - 1, transform: Garnet::Math::Transform3D.new(offset))
      end

      ws.animation_library.register_rig("arm", Garnet::Model::Asset.new(nodes))
      mode.preview_model = "arm"
      target_nodes = nodes.map { |node| Garnet::Model::Node.new("mixamorig:#{node.name}", node.parent) }
      ws.animation_library.register_rig("target", Garnet::Model::Asset.new(target_nodes))
      count = ws.sandboxes.size
      ws.animation_library.register_rig("unavailable", Garnet::Model::Asset.new(target_nodes))
      mode.compare_skeleton("unavailable")
      mode.profile.should be_nil
      ws.sandboxes.size.should eq(count)
      mode.compare_skeleton("target")
      ws.frame(1280_f32, 820_f32)
      ws.sandboxes.size.should eq(count + 1)
      mode.profile.try(&.mapping["elbow"]).should eq("mixamorig:elbow")
      mode.save_profile("Arm")
      mode.stop_comparison
      ws.sandboxes.size.should eq(count)
      mode.load_profile("Arm")
      ws.frame(1280_f32, 820_f32)
      mode.comparison.try(&.rig.pose).should_not be_nil
      mode.stop_comparison
      ws.run_command("animation.view_skeleton").should be_true
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh.accessibility.find!(&.test_id.==("anim-rig-plot")).bounds.width.should be > 100_f32
      stage = mode.preview.stage || fail "No 3D stage"
      gizmo = mode.preview.gizmo
      handle = gizmo.handles.find { |item| item.gizmo == "joint" && item.id == "x" } || fail "No joint axis"
      gizmo.press(stage, handle.point).should be_true
      gizmo.move({handle.point[0] + 18_f32, handle.point[1]})
      gizmo.cancel
      clip_doc.clip.tracks.should be_empty
      gizmo.press(stage, handle.point).should be_true
      gizmo.move({handle.point[0] + 18_f32, handle.point[1]})
      gizmo.release
      clip_doc.clip.tracks.size.should eq(1)
      clip_doc.undo.should be_true
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh
      sidebar.click(test_id: "anim-joint-key")
      ws.frame(1280_f32, 820_f32)
      clip_doc.clip.track?("$rig/move/shoulder").should_not be_nil
      clip_doc.undo.should be_true
      ws.frame(1280_f32, 820_f32)
      plot = sidebar.refresh.accessibility.find!(&.test_id.==("anim-rig-plot")).bounds
      center = plot.x + plot.width / 2
      y = plot.y + plot.height / 2
      sidebar.router.move(center, y)
      sidebar.router.down
      sidebar.router.move(center + 14_f32, y)
      sidebar.router.move(center + 24_f32, y)
      sidebar.router.up
      ws.frame(1280_f32, 820_f32)
      clip_doc.clip.tracks.size.should eq(1)
      clip_doc.clip.tracks.first.path.should start_with("$rig/move/")
      clip_doc.undo.should be_true
      clip_doc.clip.tracks.should be_empty
      sidebar.refresh
      sidebar.click(test_id: "anim-joint:hand")
      ws.frame(1280_f32, 820_f32)
      {"turn" => "z", "two_bone" => "x"}.each do |field, axis|
        sidebar.refresh
        sidebar.click(test_id: "anim-tool:#{field}")
        ws.frame(1280_f32, 820_f32)
        handle = gizmo.handles.find { |item| item.id == axis } || fail "Missing #{field} axis"
        gizmo.press(stage, handle.point).should be_true
        gizmo.move({handle.point[0] + 20_f32, handle.point[1] + 15_f32})
        gizmo.release
        clip_doc.clip.track?("$rig/#{field}/hand").should_not be_nil
        clip_doc.undo.should be_true
        ws.frame(1280_f32, 820_f32)
      end
      mode.preview_model = nil
      ws.run_command("animation.view_dopesheet").should be_true
      ws.frame(1280_f32, 820_f32)
      sheet = Garnet::Animation::SpriteSequence.grid("koa", 64, 32, 16, 16, 8.0)
      sheet.frames[0].anchors["hand"] = {0.25, 0.5}
      clip_doc.apply_json([JSON.parse({op: "set_sprite", sprite: sheet}.to_json)])
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh
      mode.choose_target("world")
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh
      sidebar.click(test_id: "anim-attach:hand")
      clip_doc.clip.sprite.try(&.attachments["@world"]).should eq("hand")
      clip_doc.undo.should be_true
      mode.choose_target(nil)
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh
      sidebar.click(test_id: "anim-mirror")
      ws.frame(1280_f32, 820_f32)
      clip_doc.clip.sprite_pose(0.0).try(&.mirror).should be_true
      clip_doc.undo.should be_true
      clip_doc.undo.should be_true
      ws.frame(1280_f32, 820_f32)
      clip_doc.clip.sprite.should be_nil
      clip_doc.apply_json(Array.new(10) do |index|
        JSON.parse({op: "add_track", path: "$driver#{index}", keyframes: [{time: 0.0, values: [0.0]}]}.to_json)
      end)
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh.accessibility.any?(&.test_id.==("anim-driver:$driver9:0")).should be_false
      sidebar.click(test_id: "anim-next-drivers")
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh.accessibility.any?(&.test_id.==("anim-driver:$driver9:0")).should be_true
      clip_doc.undo.should be_true
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh
      sidebar.click(test_id: "anim-add-driver")
      ws.frame(1280_f32, 820_f32)
      clip_doc.clip.track?("$driver").should_not be_nil
      clip_doc.undo.should be_true
      ws.frame(1280_f32, 820_f32)
      clip_doc.apply_json([
        JSON::Any.new({
          "op"        => JSON::Any.new("add_track"),
          "path"      => JSON::Any.new("subject.position"),
          "keyframes" => JSON::Any.new([
            JSON::Any.new({"time" => JSON::Any.new(0.0), "values" => JSON::Any.new([JSON::Any.new(0.0), JSON::Any.new(0.0), JSON::Any.new(0.0)])}),
            JSON::Any.new({"time" => JSON::Any.new(1.0), "values" => JSON::Any.new([JSON::Any.new(4.0), JSON::Any.new(2.0), JSON::Any.new(0.0)])}),
          ]),
        }),
        JSON::Any.new({
          "op"   => JSON::Any.new("add_event"),
          "time" => JSON::Any.new(0.25),
          "name" => JSON::Any.new("apex"),
        }),
      ])
      ws.frame(1280_f32, 820_f32)

      clip_doc.apply_json([JSON.parse({op: "set_frame_rate", frame_rate: 24}.to_json)])
      ws.frame(1280_f32, 820_f32)
      mode.timeline_view.try(&.document.ruler.frame_rate).should eq(24.0)
      mode.step_frames(1)
      mode.playhead.time.should be_close(1.0 / 24, 1e-7)
      mode.step_frames(-1)
      mode.playhead.time.should eq(0.0)

      # Retime one channel, preserving selection, sibling keys, and cues.
      timeline = mode.timeline_view || fail "Missing timeline"
      retime = timeline.on_edit || fail "Missing timeline edit hook"
      key = Garnet::UI::Timeline::ClipProjection.key_id("subject.position", 1, 1.0)
      timeline.selection.set([key])
      selection = ws.mode_snapshot("animation")["selection"]
      JSON.parse(selection["text"].as_s)["items"][0]["id"].as_s.should eq(key)
      timeline.selection.clear
      ws.reveal_reference(selection["target"].as_s).should be_true
      timeline.selection.ids.should eq([key])
      saved_track_state = clip_doc.saved_clip
      retime.call(Garnet::UI::Timeline::Edits.move(timeline.document, [key], -0.25))
      ws.frame(1280_f32, 820_f32)
      ws.reveal_reference(selection["target"].as_s).should be_false
      timeline.selection.ids.should eq([Garnet::UI::Timeline::ClipProjection.key_id("subject.position", 1, 0.75)])
      clip_doc.clip.track?("subject.position").try(&.keyframe?(0.75)).try(&.values).should eq([4.0, 2.0, 0.0])
      timeline.document.items_on("track:subject.position/0").last.time.should eq(0.75)
      ws.animation_library.clip?(clip_file.reference).should be(clip_doc.clip)
      timeline.document.items_on(nil).first.label.should eq("apex")
      clip_doc.changed_from?(saved_track_state).should be_true
      clip_doc.changed_from?(clip_doc.saved_clip).should be_false
      clip_doc.undo.should be_true
      clip_doc.changed_from?(saved_track_state).should be_false
      clip_doc.clip.track?("subject.position").try(&.keyframe?(1.0)).should_not be_nil
      clip_doc.redo.should be_true
      clip_doc.clip.track?("subject.position").try(&.keyframe?(0.75)).should_not be_nil
      revision = clip_doc.revision
      retime.call(Garnet::UI::Timeline::Edits.move(timeline.document, timeline.selection.ids, -0.75))
      clip_doc.revision.should eq(revision)
      ws.frame(1280_f32, 820_f32)
      sidebar.refresh.accessibility.any?(&.test_id.==("anim-dismiss-error")).should be_true
      sidebar.click(test_id: "anim-dismiss-error")
      clip_doc.undo.should be_true
      ws.frame(1280_f32, 820_f32)

      # Scrub to 0.5s -> subject moves halfway to (2.0, 1.0, 0.0) and logs `apex` event!
      mode.playhead.time = 0.5
      ws.frame(1280_f32, 820_f32)
      stage = mode.preview.stage || fail("Expected sandbox stage")
      subj = stage.instance.try(&.[Garnet::Editor::AnimationPreview::SUBJECT_ID]?) || fail("Expected subject entity")
      pos = subj[Garnet::Scene::Components::Transform3D].position
      pos.x.should be_close(2.0_f32, 0.05_f32)
      pos.y.should be_close(1.0_f32, 0.05_f32)
      mode.preview.event_log.map(&.name).should contain("apex")

      # Recording mode: moving the subject on stage.document records a pose key at playhead!
      mode.preview.recording = true
      stage.move(Garnet::Editor::AnimationPreview::SUBJECT_ID, Garnet::Math::Vec3.new(9.0_f32, 3.0_f32, 0.0_f32))
      stage.advance(0.016)
      ws.frame(1280_f32, 820_f32)
      track = clip_doc.clip.track?("subject.position") || fail("Expected position track")
      track.sample(0.5)[0].should be_close(9.0, 0.05)

      # Undo routes cleanly to the active clip document, then Save persists to disk!
      mode.history(true).should be_true
      clip_doc.clip.track?("subject.position").try(&.sample(0.5)[0]).should eq 2.0
      mode.save.should be_true
      clip_file.dirty?.should be_false

      # 2. Create a state machine graph, wire a transition on `speed`, and drive it live!
      graph_rel = mode.create_new_graph("hero_sm") || fail("Expected graph path")
      wait_anim do
        ws.frame(1280_f32, 820_f32)
        mode.active_reference == graph_rel
      end.should be_true

      graph_doc = session.document(graph_rel).document.as(Garnet::SceneData::AnimGraphDocument)
      graph_doc.apply_json([
        JSON::Any.new({"op" => JSON::Any.new("set_parameter"), "name" => JSON::Any.new("speed"), "kind" => JSON::Any.new("float"), "default" => JSON::Any.new(0.0)}),
        JSON::Any.new({"op" => JSON::Any.new("set_state"), "layer" => JSON::Any.new("base"), "name" => JSON::Any.new("run"), "motion" => Garnet::Animation::StateMotion.clip(clip_rel).to_json_any, "position" => JSON::Any.new([JSON::Any.new(260.0), JSON::Any.new(40.0)])}),
        JSON::Any.new({
          "op"            => JSON::Any.new("add_transition"),
          "layer"         => JSON::Any.new("base"),
          "from"          => JSON::Any.new("idle"),
          "to"            => JSON::Any.new("run"),
          "duration"      => JSON::Any.new(0.1),
          "has_exit_time" => JSON::Any.new(false),
          "exit_time"     => JSON::Any.new(0.0),
          "conditions"    => JSON::Any.new([Garnet::Animation::Condition.new("speed", Garnet::Animation::ConditionOp::Gt, float_value: 0.5).to_json_any]),
        }),
      ])
      ws.frame(1280_f32, 820_f32)

      graph_editor = mode.graph_editor || fail("Expected an active state machine")
      sources = mode.attachment_sources
      controller = sources.find!(&.kind.file?).capture
      controller.files.should eq([session.document(graph_rel).path])
      JSON.parse(controller.text)["layers"][0]["states"][1]["name"].should eq("run")
      node = sources.find!(&.kind.selection?)
      expect_raises(ArgumentError, /Select/) { node.capture }
      run_id = Garnet::Editor::AnimationGraphProjection.node_id_for_state(graph_editor.graph, "run") || fail("Missing run state")
      graph_editor.selection.replace(nodes: [run_id])
      snapshot = node.capture
      snapshot.name.should contain("run")
      selected = JSON.parse(snapshot.text)
      selected["controller"].should eq(graph_rel)
      selected["layer"].should eq("base")
      selected["nodes"][0]["state"]["name"].should eq("run")
      selected["nodes"][0]["state"]["motion"]["clip"].should eq(clip_rel)
      selected["nodes"][0]["transitions"][0]["from"].should eq("idle")
      mode.preview.active_state("base").should eq "idle"

      edge = graph_editor.graph.edges.find!(&.to.node.==(run_id))
      graph_editor.edge_caption.try(&.call(edge)).should eq("0.1s")
      graph_editor.selection.clear
      ws.frame(1280_f32, 820_f32)
      driver = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 820_f32)
      mode.preview_model = "arm"
      ws.frame(1280_f32, 820_f32)
      driver.refresh
      driver.click(test_id: "anim-mask")
      ws.frame(1280_f32, 820_f32)
      driver.refresh
      driver.click(test_id: "anim-mask-brush")
      ws.frame(1280_f32, 820_f32)
      bounds = driver.refresh.accessibility.find!(&.test_id.==("anim-rig-plot")).bounds
      driver.router.move(bounds.x + bounds.width / 2 + 7_f32, bounds.y + bounds.height / 2)
      driver.router.down
      driver.router.up
      ws.frame(1280_f32, 820_f32)
      weight = graph_doc.graph.layers.first.mask.try(&.weights["elbow"]) || fail "No painted weight"
      weight.should be_close(0.625_f32, 0.02_f32)
      graph_doc.undo.should be_true
      driver.refresh
      driver.click(test_id: "anim-close-mask")
      mode.preview_model = nil
      ws.frame(1280_f32, 820_f32)
      driver.refresh
      driver.click(test_id: "anim-layer-weight")
      graph_doc.graph.layers.first.weight.should be_close(0.5_f32, 0.01_f32)
      graph_doc.undo.should be_true
      ws.frame(1280_f32, 820_f32)
      driver.click(test_id: "anim-route:0")
      graph_editor.selection.edges.should contain(edge)
      ws.frame(1280_f32, 820_f32)
      driver.click(test_id: "anim-op:0:0:gte")
      graph_doc.graph.layers.first.transitions.first.conditions.first.op.gte?.should be_true
      ws.frame(1280_f32, 820_f32)
      driver.click(test_id: "anim-audition:0")
      mode.preview.audition.try(&.[2]).should eq(0.5)
      ws.frame(1280_f32, 820_f32)
      mode.preview.active_state("base").should eq("idle")
      mode.preview.playing?.should be_false

      # Drive live float parameter `speed = 1.0` and play -> state transitions to `run`!
      eval = mode.preview.evaluator || fail("Expected graph evaluator")
      eval.set_float("speed", 1.0)
      mode.preview.play
      sleep 30.milliseconds
      ws.frame(1280_f32, 820_f32)
      mode.preview.active_state("base").should eq "run"
      mode.preview.audition.should be_nil
      eval.set_float("speed", 0.0)
      eval.advance(0.3.seconds)
      mode.preview.review(0)
      mode.preview_state_json["trace"]["parameters"]["speed"].as_f.should eq(1.0)
      mode.preview_state_json["time"].as_f.should eq(eval.history.first.clocks["base"].elapsed.round(4))
      mode.preview.displayed_parameters.try(&.float("speed")).should eq(1.0)
      mode.set_parameter("speed", JSON::Any.new(2.0)).should be_false
      mode.preview.displayed_events.size.should eq(eval.history.first.events.size)
      mode.preview.playing?.should be_false
      mode.preview_state_json["trace"]["decisions"][0]["reason"].should eq("taken")
      mode.preview.review(nil)
      graph_doc.apply_json([JSON.parse({op: "add_layer", name: "upper", initial_state: "run",
                                        states: [{name: "run", motion: {type: "clip", clip: clip_rel}}]}.to_json)])
      mode.select_layer("upper")
      ws.frame(1280_f32, 820_f32)
      expect_raises(ArgumentError, /Select/) { node.capture }
      upper_run = Garnet::Editor::AnimationGraphProjection.node_id_for_state(graph_editor.graph, "run") || fail("Missing upper run state")
      ws.set_mode("scenes")
      ws.reveal_reference("garnet://animation/#{graph_rel}/base/missing").should be_false
      ws.mode.should eq("scenes")
      mode.active_layer.should eq("upper")
      ws.reveal_reference(snapshot.target || fail("Missing attachment target")).should be_true
      ws.frame(1280_f32, 820_f32)
      ws.mode.should eq("animation")
      mode.active_layer.should eq("base")
      graph_editor.selection.nodes.to_a.should eq([run_id])
      mode.select_layer("upper")
      ws.frame(1280_f32, 820_f32)
      graph_editor.selection.replace(nodes: [upper_run])
      JSON.parse(node.capture.text)["layer"].should eq("upper")
      ws.frame(1280_f32, 820_f32)
      graph_doc.apply_json([
        JSON.parse({op: "set_parameter", name: "side", kind: "float"}.to_json),
        JSON.parse({op: "set_state", layer: "upper", name: "run",
                    motion: {type: "blend2d", parameter_x: "side", parameter_y: "speed",
                             samples: [{clip: clip_rel, x: 0, y: 0}, {clip: clip_rel, x: 1, y: 1}]}}.to_json),
      ])
      ws.frame(1280_f32, 820_f32)
      driver.click(test_id: "anim-method:triangulated")
      graph_doc.graph.layers.last.state("run").motion.blend2d.try(&.interpolation).should eq("triangulated")
      graph_doc.undo.should be_true
      ws.frame(1280_f32, 820_f32)
      driver.click(test_id: "anim-interpolation:synchronized")
      graph_doc.graph.layers.last.state("run").motion.blend_mode.should eq("synchronized")
      ws.frame(1280_f32, 820_f32)
      driver.click(test_id: "anim-expand-blend")
      ws.frame(1280_f32, 820_f32)
      driver.refresh.accessibility.any?(&.test_id.==("anim-sample-plot")).should be_true
      driver.click(test_id: "anim-close-blend")
      ws.frame(1280_f32, 820_f32)
      driver.click(test_id: "anim-blend-pad")
      (mode.preview.evaluator || fail("No evaluator")).parameters.float("side").should be_close(0.5, 1e-5)
      graph_doc.undo.should be_true
      graph_doc.undo.should be_true
      ws.frame(1280_f32, 820_f32)
      graph_editor.selection.replace(nodes: [upper_run])
      ws.frame(1280_f32, 820_f32)
      driver.click(test_id: "anim-create-machine")
      ws.frame(1280_f32, 820_f32)
      graph_doc.graph.machines.has_key?(mode.active_layer).should be_true
      driver.click(test_id: "anim-up")
      ws.frame(1280_f32, 820_f32)
      mode.active_layer.should eq("upper")
      graph_doc.undo.should be_true
      ws.frame(1280_f32, 820_f32)
      graph_editor.on_activate.try(&.call(upper_run))
      mode.active_reference.should eq(clip_rel)
      mode.preview.playing?.should be_false
      mode.preview.event_log.should be_empty
      expect_raises(ArgumentError, /timeline/) { node.capture }
      sources.find!(&.kind.file?).capture.target.should eq(Garnet::Editor::ModeAttachment.link("animation", [clip_rel]))
    ensure
      ws.close
      FileUtils.rm_rf(dir)
    end
  end
end

describe Garnet::Editor::AnimationInspector::SpriteHandles do
  it "converts mirrored and letterboxed pointer drags to undoable frame replacements" do
    frame = Garnet::Animation::SpriteFrame.new(0, 0.1, anchors: {"hand" => {0.2, 0.5}}, hitboxes: {"body" => {0.25, 0.25, 0.5, 0.5}})
    pose = Garnet::Animation::SpritePose.new("sheet", 1, 1, 0, frame, 0, true)
    handles = Garnet::Editor::AnimationInspector::SpriteHandles.new(pose)
    handles.layout(200, 120, 100, 100)
    handles.pick(130, 60).should be_true
    handles.move(120, 70)
    (handles.finish || fail "Missing drag result").anchors["hand"][0].should be_close(0.3, 1e-8)
    handles.finish.should be_nil
    handles.pick(75, 35).should be_true
    handles.move(60, 20)
    (handles.finish || fail "Missing drag result").hitboxes["body"][2].should be_close(0.65, 1e-8)
    frame.hitboxes["body"][2].should eq(0.5)
    handles.pick(100, 110).should be_true
    handles.move(125, 85)
    (handles.finish || fail "Missing drag result").pivot.should eq({0.25, 0.75})
  end
end

private record SearchClip, path : String, reference : String, labels : Array(String)

describe "animation scale fixtures" do
  if ENV["GARNET_ANIMATION_BENCH"]?
    it "commits a drag in a 50,000-key workspace and verifies playback and undo" do
      dir = make_anim_project("Scale")
      file = File.join(dir, "assets", "animations", "scale.anim.json")
      keys = Array.new(100) { |i| Garnet::Animation::PropertyKeyframe.new(i / 10.0, [i.to_f64]) }
      tracks = Array.new(500) { |i| Garnet::Animation::PropertyTrack.new("$driver#{i}", keys) }
      File.write(file, Garnet::Animation::PropertyClip.new("scale", 10.0, tracks: tracks).to_json)
      File.write("#{file}.garnet.json", {kind: "anim", id: "scale", guid: "00000000-0000-4000-8000-000000000016"}.to_json)
      session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(dir), ->(_project : Garnet::Editor::Project) {
        reg = Garnet::SceneData::Registry.new
        Garnet::SceneData::Standard3D.register(reg)
        Garnet::SceneData::World3D.register(reg)
        reg
      })
      ws = Garnet::Editor::Workspace.new(session.active.document.to_json, anim_spec_font, File.join(dir, "out.scene.json"), project_session: session)
      ws.set_mode("animation", switch: true)
      mode = ws.plugins.mode("animation").mode.as(Garnet::Editor::AnimationMode)
      mode.open_asset("scale").should be_true
      4.times { ws.frame(1280_f32, 820_f32) }
      timeline = mode.timeline_view || fail "Missing timeline"
      edit = timeline.on_edit || fail "Missing edit handler"
      key = Garnet::UI::Timeline::ClipProjection.key_id("$driver0", 0, 0.5)
      timeline.selection.set([key])
      ws.frame(1280_f32, 820_f32)
      timings = Array.new(11) do |i|
        start = Time.instant
        edit.call(Garnet::UI::Timeline::Edits.move(timeline.document, timeline.selection.ids, i.even? ? 0.05 : -0.05))
        ws.frame(1280_f32, 820_f32)
        elapsed = Time.instant - start
        clip = ws.animation_library.clip?("scale") || fail "Missing live clip"
        clip.track?("$driver0").try(&.keyframe?(i.even? ? 0.55 : 0.5)).try(&.values).should eq([5.0])
        session.document("scale").dirty?.should eq(i.even?)
        elapsed.total_milliseconds
      end
      puts({keys: 50_000, commit_and_frame_ms: timings}.to_json)
      mode.history(true).should be_true
      ws.frame(1280_f32, 820_f32)
      ws.animation_library.clip?("scale").try(&.track?("$driver0")).try(&.keyframe?(0.5)).should_not be_nil
    ensure
      ws.try &.close
      FileUtils.rm_rf(dir) if dir
    end
  end

  it "searches 10,000 labeled clips and projects a 250-state controller" do
    entries = Array.new(10_000) do |i|
      SearchClip.new("characters/koa/action_#{i}.anim.json", "anim.#{i}", [i.even? ? "land" : "sea"])
    end
    start = Time.instant
    results = Garnet::Editor::AnimationMode.search_clips(entries, "ACTION_9999")
    search = Time.instant - start
    results.map(&.reference).should eq(["anim.9999"])
    Garnet::Editor::AnimationMode.search_clips(entries, "sea").size.should eq(5000)
    states = Array.new(250) { |i| Garnet::Animation::StateNode.new("state_#{i}", Garnet::Animation::StateMotion.clip("anim.#{i}")) }
    routes = Array.new(249) { |i| Garnet::Animation::Transition.new(states[i].name, states[i + 1].name) }
    layer = Garnet::Animation::GraphLayer.new("body", states.first.name, states, routes)
    graph = Garnet::Animation::AnimationGraph.new(layers: [layer])
    start = Time.instant
    canvas = Garnet::Editor::AnimationGraphProjection.build(graph, "body")
    elapsed = Time.instant - start
    canvas.edges.size.should eq(250)
    Garnet::Editor::AnimationGraphProjection.node_id_for_state(canvas, "state_249").should_not be_nil
    if ENV["GARNET_ANIMATION_BENCH"]?
      puts({search_ms: search.total_milliseconds, projection_ms: elapsed.total_milliseconds}.to_json)
    end
  end
end

describe Garnet::Editor::AnimationAudit do
  it "preflights exact targets across unopened clips and undoes the whole repair" do
    dir = make_anim_project("Audit")
    scene = File.join(dir, "assets", "scenes", "main.scene.json")
    File.write(scene, %({"version":1,"root":{"id":"world","components":[{"type":"garnet.transform3d","version":1,"values":{}}]}}))
    2.times do |i|
      file = File.join(dir, "assets", "animations", "clip#{i}.anim.json")
      sheet = Garnet::Animation::SpriteSequence.grid("koa", 16, 16, 16, 16, 1.0)
      sheet.frames[0].anchors["hand"] = {0.2, 0.3}
      sheet.attachments["@old"] = "hand"
      track = Garnet::Animation::PropertyTrack.new("@old/garnet.transform3d.x", [Garnet::Animation::PropertyKeyframe.new(0.0, [i.to_f64])])
      File.write(file, Garnet::Animation::PropertyClip.new("clip#{i}", 1.0, tracks: [track], sprite: sheet).to_json)
      File.write("#{file}.garnet.json", {kind: "anim", id: "clip#{i}", guid: "00000000-0000-4000-8000-00000000001#{i}"}.to_json)
    end
    session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(dir), ->(_project : Garnet::Editor::Project) {
      registry = Garnet::SceneData::Registry.new
      Garnet::SceneData::Standard3D.register(registry)
      registry.asset("koa", "texture")
      registry
    })
    audit = Garnet::Editor::AnimationAudit.new(session)
    audit.issues.should be_empty
    audit.targets["old"].size.should eq(2)
    session.document_ids.should be_empty
    changes = Garnet::Editor::AnimationAudit.differences(audit.read("clip0"), audit.read("clip1"))
    changes.size.should eq(1)
    changes.first.time.should eq(0.0)
    changes.first.before.should eq("[0.0]")
    changes.first.after.should eq("[1.0]")
    altered = audit.read("clip0")
    altered.sprite.try { |sprite| sprite.frames[0].anchors["hand"] = {0.2, 0.8} }
    Garnet::Editor::AnimationAudit.differences(audit.read("clip0"), altered).first.label.should contain("frames 1 · anchors · hand")
    parts = audit.plan("old", "world", session.active.document)
    audit.read("clip0").track?("@old/garnet.transform3d.x").should_not be_nil
    session.transact("Retarget", parts)
    audit.read("clip1").track?("@world/garnet.transform3d.x").should_not be_nil
    audit.read("clip0").sprite.try(&.attachments["@world"]).should eq("hand")
    expect_raises(Garnet::SceneData::Error) { session.transact("Stale", parts) }
    session.transactions.undo
    audit.read("clip1").track?("@old/garnet.transform3d.x").should_not be_nil
    audit.read("clip0").sprite.try(&.attachments["@old"]).should eq("hand")
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end

describe Garnet::Editor::RetargetProfile do
  it "keeps the original clip and opens an independently imported bake on the target" do
    dir = make_anim_project("Bake")
    file = File.join(dir, "assets", "animations", "walk.anim.json")
    track = Garnet::Animation::PropertyTrack.new("$rig/move/root", [Garnet::Animation::PropertyKeyframe.new(0.0, [2.0, 0.0, 0.0])])
    shared = Garnet::Animation::PropertyTrack.new("garnet.transform3d.y", [Garnet::Animation::PropertyKeyframe.new(0.0, [0.5])])
    original = Garnet::Animation::PropertyClip.new("walk", 1.0, tracks: [track, shared]).to_json
    File.write(file, original)
    File.write("#{file}.garnet.json", {kind: "anim", id: "walk", guid: "00000000-0000-4000-8000-000000000014"}.to_json)
    session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(dir), ->(_project : Garnet::Editor::Project) {
      reg = Garnet::SceneData::Registry.new
      Garnet::SceneData::Standard3D.register(reg)
      Garnet::SceneData::World3D.register(reg)
      reg.asset("source", "model")
      reg.asset("target", "model")
      reg
    })
    ws = Garnet::Editor::Workspace.new(session.active.document.to_json, anim_spec_font, File.join(dir, "out.scene.json"), project_session: session)
    ws.set_mode("animation", switch: true)
    ws.frame(1280_f32, 820_f32)
    mode = ws.plugins.mode("animation").mode.as(Garnet::Editor::AnimationMode)
    mode.open_asset("walk").should be_true
    ws.animation_library.register_rig("source", Garnet::Model::Asset.new([Garnet::Model::Node.new("root", nil)]))
    ws.animation_library.register_rig("target", Garnet::Model::Asset.new([Garnet::Model::Node.new("other:root", nil)]))
    mode.preview_model = "source"
    mode.compare_skeleton("target")
    ws.frame(1280_f32, 820_f32)
    mode.bake_comparison
    wait_anim do
      ws.frame(1280_f32, 820_f32)
      mode.active_reference == "anim.retargeted"
    end.should be_true
    mode.preview.model_asset.should eq("target")
    mode.comparison.should be_nil
    baked = session.document("anim.retargeted").document.as(Garnet::SceneData::AnimClipDocument).clip
    baked.track?("$rig/move/other:root").try(&.keyframes.first.values).should eq([2.0, 0.0, 0.0])
    baked.track?(shared.path).try(&.keyframes.first.values).should eq([0.5])
    File.read(file).should eq(original)
    mode.open_asset("walk").should be_true
    mode.preview.model_asset.should eq("source")
    mode.compare_asset("anim.retargeted")
    ws.frame(1280_f32, 820_f32)
    driver = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 820_f32)
    driver.refresh
    driver.click(test_id: "anim-overlay")
    ws.frame(1280_f32, 820_f32)
    mode.curve_editor.try(&.ghost?).should be_true

    # A saved and closed draft must not fall back to an earlier disk cache.
    candidate = session.document("anim.retargeted")
    candidate.document.apply_json([JSON.parse({op: "set_frame_rate", frame_rate: 48}.to_json)])
    ws.frame(1280_f32, 820_f32)
    candidate.save
    session.close_document("anim.retargeted")
    ws.frame(1280_f32, 820_f32)
    ws.animation_library.clip?("anim.retargeted").try(&.frame_rate).should eq(48.0)
  ensure
    ws.try &.close
    FileUtils.rm_rf(dir) if dir
  end

  it "handles namespaces and sides and skips ambiguous or missing joints" do
    from = %w[Body|mixamorig:LeftHand hand.R left_foot Arm root]
    to = %w[Hand.L RightHand RightFoot rig:arm other:Arm root]
    Garnet::Editor::RetargetProfile.match(from, to).should eq({from.first => "Hand.L", "hand.R" => "RightHand", "root" => "root"})
  end

  it "bakes a mirrored 72-joint character and matches the preview after round trip" do
    rigs = ["actor", "other"].map do |prefix|
      nodes = Array.new(72) { |i| Garnet::Model::Node.new("#{prefix}:bone#{i}", i == 0 ? nil : (i - 1) // 2) }
      Garnet::Model::RigMotion.new(Garnet::Model::Asset.new(nodes))
    end
    source, target = rigs
    map = Garnet::Editor::RetargetProfile.match(source.joints.keys, target.joints.keys)
    map.size.should eq(72)
    profile = Garnet::Editor::RetargetProfile.new("actor", "other", map, true, 2_f32)
    clip = Garnet::Animation::PropertyClip.new("walk", 1.0)
    clip = source.key(clip, 0.0, "actor:bone0", "move", [0.0, 0.0, 0.0])
    clip = source.key(clip, 1.0, "actor:bone0", "move", [2.0, 0.0, 0.0])
    baked = Garnet::Animation::PropertyClip.from_json(profile.bake(source, target, clip).to_json)
    [0.0, 0.5, 1.0].each do |time|
      live = profile.transfer(source.pose(clip, time), target)
      live.joint_position(71).x.should be_close(-4 * time, 0.001)
      target.pose(baked, time).joint_position(71).should eq(live.joint_position(71))
    end
  end
end
