require "./mcp_fixture"

module AnimationFixture
  private alias A = Garnet::Animation

  WIDTH  = 1400_f32
  HEIGHT = 1000_f32

  CLIP = <<-JSON
    {"version":1,"name":"rotor_spin","duration":2.0,"looping":true,
     "tracks":[{"path":"subject.position","keyframes":[
       {"time":0,"values":[0,0,0],"interpolation":"linear"},
       {"time":1,"values":[0,1,0],"interpolation":"linear"},
       {"time":2,"values":[0,0,0],"interpolation":"linear"}]}],
     "events":[{"time":0.5,"name":"click","payload":"rotor"}],
     "markers":[{"name":"top","time":1.0}]}
    JSON

  GRAPH = <<-JSON
    {"version":1,"parameters":[{"name":"powered","kind":"bool"}],
     "layers":[{"name":"base","initial_state":"idle",
       "states":[{"name":"idle","motion":{"type":"clip","clip":"workshop.rotor_spin","speed":0},"position":[0,0]},
                 {"name":"spin","motion":{"type":"clip","clip":"workshop.rotor_spin"},"position":[260,0]}],
       "transitions":[]}]}
    JSON

  # A copy of the Workshop project with clip `workshop.rotor_spin` and
  # graph `workshop.rotor` under `scenes/animations/`.
  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-animation-#{Random::Secure.hex(6)}")
    source = File.expand_path(".", __DIR__)
    Dir.mkdir_p(File.join(root, "scenes", "animations"))
    {"garnet.project.json", "game.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
    Dir.each_child(File.join(source, "scenes")) do |name|
      path = File.join(source, "scenes", name)
      File.copy(path, File.join(root, "scenes", name)) if File.file?(path)
    end
    asset(root, "rotor_spin.anim.json", "anim", "workshop.rotor_spin", CLIP)
    asset(root, "rotor.animgraph.json", "animgraph", "workshop.rotor", GRAPH)
    yield root
  ensure
    FileUtils.rm_rf(root) if root
  end

  # The Workshop editor on project *root*.
  def self.open(root : String, &)
    font = MCPFixture.font
    factory = ->(_project : Garnet::Editor::Project) { WorkshopProject.registry(font, embedded_assets: false) }
    session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(root), factory)
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
    editor.frame(WIDTH, HEIGHT)
    yield editor, editor.start_mcp, session
  ensure
    editor.try &.close
  end

  def self.control(editor, url, args)
    result = MCPFixture.call(editor, url, "control_animation", JSON.parse(args.to_json).as_h)
    result["isError"].should be_false, result.to_json
    result["structuredContent"]
  end

  def self.clip_on_disk(root : String) : A::PropertyClip
    A::PropertyClip.from_json(File.read(File.join(root, "scenes", "animations", "rotor_spin.anim.json")))
  end

  def self.times(clip : A::PropertyClip) : Array(Float64)
    (clip.track?("subject.position") || raise "no subject.position track").keyframes.map(&.time.round(4))
  end

  private def self.asset(root : String, name : String, kind : String, id : String, body : String) : Nil
    path = File.join(root, "scenes", "animations", name)
    File.write(path, body)
    File.write(path + Garnet::Content::AssetDatabase::SIDECAR,
      {guid: UUID.random.to_s, kind: kind, id: id, settings: {} of String => String}.to_json)
  end
end

describe "the Workshop animation editor" do
  it "edits a key, undoes and redoes the change, saves and reopens the clip for preview" do
    AnimationFixture.with_project do |root|
      AnimationFixture.open(root) do |editor, url, session|
        clip = "workshop.rotor_spin"
        state = AnimationFixture.control(editor, url, {reference: clip, sub_view: "curves"})
        editor.mode.should eq("animation")
        state["reference"].should eq(clip)
        state["sub_view"].should eq("curves")
        moved = MCPFixture.call(editor, url, "apply_document_operations", {
          "document"   => JSON::Any.new(clip),
          "operations" => JSON.parse(%([{"op":"move_keys","keys":[{"path":"subject.position","time":1.0}],"offset":0.5}])),
        })
        moved["isError"].should be_false, moved.to_json
        doc = session.document(clip).document.as(Garnet::SceneData::AnimClipDocument)
        AnimationFixture.times(doc.clip).should eq([0.0, 1.5, 2.0])
        editor.run_command("workspace.undo").should be_true
        AnimationFixture.times(doc.clip).should eq([0.0, 1.0, 2.0])
        editor.run_command("workspace.redo").should be_true
        editor.run_command("workspace.save").should be_true
        AnimationFixture.times(AnimationFixture.clip_on_disk(root)).should eq([0.0, 1.5, 2.0])
      end

      AnimationFixture.open(root) do |editor, url, _session|
        state = AnimationFixture.control(editor, url, {reference: "workshop.rotor_spin", time: 1.5, playing: false})
        state["time"].should eq(1.5)
        mode = editor.plugins.mode("animation").mode.as(Garnet::Editor::AnimationMode)
        mode.preview.event_log.map(&.name).should eq(["click"])
        stage = mode.preview.stage || fail "Expected a sandbox stage"
        node = stage.instance.try(&.[Garnet::Editor::AnimationPreview::SUBJECT_ID]?) || fail "Expected an animated subject"
        node[Garnet::Scene::Components::Transform3D].position.y.should be_close(1_f32, 0.001_f32)
        AnimationFixture.control(editor, url, {time: 0.2})
        mode.preview.event_log.map(&.name).should eq(["click"])
      end
    end
  end

  it "adds a transition over MCP and drives the saved graph with a live boolean parameter" do
    AnimationFixture.with_project do |root|
      AnimationFixture.open(root) do |editor, url, _session|
        ref = "workshop.rotor"
        AnimationFixture.control(editor, url, {reference: ref})
        operation = {op: "add_transition", layer: "base", from: "idle", to: "spin",
                     duration: 0.1, has_exit_time: false, exit_time: 0.0,
                     conditions: [{parameter: "powered", op: "eq", value: true}]}
        result = MCPFixture.call(editor, url, "apply_document_operations", {
          "document" => JSON::Any.new(ref), "operations" => JSON.parse([operation].to_json),
        })
        result["isError"].should be_false, result.to_json
        editor.run_command("workspace.save").should be_true
        saved = Garnet::Animation::AnimationGraph.from_json(File.read(File.join(root, "scenes", "animations", "rotor.animgraph.json")))
        saved.layers.first.transitions.size.should eq(1)
        AnimationFixture.control(editor, url, {playing: true})["active_state"].should eq("idle")
        AnimationFixture.control(editor, url, {parameters: {powered: true}})
        mode = editor.plugins.mode("animation").mode.as(Garnet::Editor::AnimationMode)
        deadline = Time.instant + 2.seconds
        until mode.preview.active_state("base") == "spin"
          fail "The powered graph did not transition" if Time.instant >= deadline
          editor.frame(1400_f32, 1000_f32, delta: 20.milliseconds)
        end
        AnimationFixture.control(editor, url, {playing: false})["active_state"].should eq("spin")
      end
    end
  end
end
