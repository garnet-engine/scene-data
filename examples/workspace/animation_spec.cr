require "spec"
require "http/client"
require "file_utils"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-scene-data/standard_3d"
require "garnet-editor-animation"
require "./workspace"

# The Animation mode (`garnet-editor-animation`) compiled into the
# Workshop's editor: a clip and a state machine authored in the dopesheet,
# the canvas, the command palette and over MCP, saved, reopened and played
# back on the preview stage.
module AnimationFixture
  private alias A = Garnet::Animation
  private alias D = Garnet::SceneData

  WIDTH  = 1400_f32
  HEIGHT = 1000_f32

  CLIP = <<-JSON
    {"version":1,"name":"rotor_spin","duration":2.0,"looping":true,
     "tracks":[{"path":"rotor.position","keyframes":[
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

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  # The Workshop registry, plus `garnet.camera3d` so the mode's preview
  # stage has a camera (the Workshop itself makes its camera with a
  # factory).
  def self.registry(font : Garnet::Text::FontFamily) : D::Registry
    registry = WorkshopProject.registry(font, embedded_assets: false)
    registry.register(D::Standard3D::Camera3D, Garnet::Scene::Components::Camera3D, live: true, &.component)
    registry
  end

  class Driver
    getter editor : WorkshopEditor
    getter router = Garnet::UI::Router.new

    def initialize(@editor : WorkshopEditor)
    end

    def mode : Garnet::EditorAnimation::AnimationMode
      @editor.plugins.mode("animation").mode.as(Garnet::EditorAnimation::AnimationMode)
    end

    def frame(delta : Time::Span = Time::Span.zero) : Garnet::UI::Frame
      frame = @editor.frame(WIDTH, HEIGHT, delta: delta)
      @router.present(frame)
      frame
    end

    def test_ids : Array(String)
      frame.accessibility.compact_map(&.test_id)
    end

    def node(test_id : String) : Garnet::UI::AccessibilityNode
      found = frame.accessibility.select(&.test_id.==(test_id))
      raise "Expected one #{test_id}, found #{found.size}" unless found.size == 1
      found.first
    end

    def click(test_id : String) : Nil
      box = node(test_id).bounds
      @router.move(box.x + box.width / 2, box.y + box.height / 2)
      @router.down
      @router.up
      frame
      frame
    end

    def drag(from : Tuple(Float32, Float32), to : Tuple(Float32, Float32), steps : Int32 = 4) : Nil
      @router.move(*from)
      @router.down
      frame
      steps.times do |index|
        fraction = (index + 1) / steps
        @router.move(from[0] + (to[0] - from[0]) * fraction, from[1] + (to[1] - from[1]) * fraction)
        frame
      end
      @router.up
      frame
      frame
    end

    def text(test_id : String) : String
      node(test_id).entity[Garnet::UI::Caption].label.text
    end

    def until(what : String, & : -> Bool) : Nil
      deadline = Time.instant + 10.seconds
      until yield
        raise "Timed out waiting for #{what}" if Time.instant > deadline
        frame
        sleep 2.milliseconds
      end
    end

    def mcp(url : String, tool : String, arguments = {} of String => JSON::Any) : JSON::Any
      token = @editor.mcp.try(&.token) || raise "MCP not started"
      body = {"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => {"name" => tool, "arguments" => arguments}}.to_json
      done = Channel(HTTP::Client::Response).new(1)
      spawn { done.send(HTTP::Client.post(url, headers: HTTP::Headers{"Content-Type" => "application/json", "Authorization" => "Bearer #{token}"}, body: body)) }
      deadline = Time.instant + 10.seconds
      loop do
        select
        when response = done.receive
          return JSON.parse(response.body)["result"]
        else
          raise "The MCP server did not answer" if Time.instant > deadline
          frame
          sleep 2.milliseconds
        end
      end
    end

    def close : Nil
      @router.close
      @editor.close
    end
  end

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
    font = self.font
    factory = ->(_project : Garnet::Editor::Project) { registry(font) }
    session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(File.join(root, "garnet.project.json")), factory)
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
    driver = Driver.new(editor)
    driver.frame
    driver.editor.run_command("workspace.mode.animation").should be_true
    driver.frame
    yield driver, session
  ensure
    driver.try &.close
  end

  def self.clip_on_disk(root : String) : A::PropertyClip
    A::PropertyClip.from_json(File.read(File.join(root, "scenes", "animations", "rotor_spin.anim.json")))
  end

  def self.times(clip : A::PropertyClip) : Array(Float64)
    (clip.track?("rotor.position") || raise "no rotor.position track").keyframes.map(&.time.round(4))
  end

  private def self.asset(root : String, name : String, kind : String, id : String, body : String) : Nil
    path = File.join(root, "scenes", "animations", name)
    File.write(path, body)
    File.write(path + Garnet::Content::AssetDatabase::SIDECAR,
      {guid: UUID.random.to_s, kind: kind, id: id, settings: {} of String => String}.to_json)
  end
end

describe "the Animation mode in the Workshop editor" do
  it "edits a key, undoes, saves, reopens and plays the clip back" do
    AnimationFixture.with_project do |root|
      AnimationFixture.open(root) do |driver, _session|
        mode = driver.mode
        driver.test_ids.should contain("anim-asset:workshop.rotor_spin")
        driver.click("anim-asset:workshop.rotor_spin")
        3.times { driver.frame }
        mode.open_reference.should eq("workshop.rotor_spin")
        panel = mode.clip_panel || fail "no clip panel"

        # Drag the top key half a second later in the dopesheet.
        key = Garnet::UI::Timeline::ClipProjection.key_id("rotor.position", 1, 1.0)
        x, y, w, h = panel.timeline.item_bounds(key) || fail "key not drawn"
        lanes = driver.node("timeline-lanes").bounds
        start = {(lanes.x + x + w / 2).to_f32, (lanes.y + y + h / 2).to_f32}
        driver.drag(start, {start[0] + (panel.timeline.axis.pixels_per_second * 0.5).to_f32, start[1]})
        AnimationFixture.times(panel.clip).should eq([0.0, 1.5, 2.0])

        driver.editor.run_command("animation.undo").should be_true
        driver.frame
        AnimationFixture.times(panel.clip).should eq([0.0, 1.0, 2.0])
        driver.editor.run_command("animation.redo").should be_true
        driver.frame
        driver.editor.run_command("animation.save").should be_true
        AnimationFixture.times(AnimationFixture.clip_on_disk(root)).should eq([0.0, 1.5, 2.0])
      end

      AnimationFixture.open(root) do |driver, _session|
        mode = driver.mode
        mode.open_asset("workshop.rotor_spin")
        3.times { driver.frame }
        AnimationFixture.times((mode.clip_panel || fail "no clip panel").clip).should eq([0.0, 1.5, 2.0])
        stage = mode.preview || fail "no preview stage"
        driver.click("anim-play-toggle")
        14.times { driver.frame(50.milliseconds) }
        mode.player.log.should eq(["0.5s click (rotor)"])
        mode.scrub(1.5)
        driver.frame
        stage.transform.position.y.should be_close(1_f32, 1e-3)
        # Scrubbing back lists nothing and fires nothing.
        mode.player.clear_log
        mode.scrub(0.2)
        driver.frame
        mode.player.log.should be_empty
      end
    end
  end

  it "builds a state machine over MCP and previews it with live parameters" do
    AnimationFixture.with_project do |root|
      AnimationFixture.open(root) do |driver, _session|
        mode = driver.mode
        url = driver.editor.start_mcp
        mode.open_asset("workshop.rotor")
        3.times { driver.frame }
        panel = mode.graph_panel || fail "no graph panel"
        driver.test_ids.should contain("graph-node:state:idle")

        # idle → spin while powered, added from the state inspector.
        panel.select_state("idle")
        driver.frame
        driver.click("anim-state-connect:spin")
        layer = panel.layer
        layer.transitions.map { |transition| {transition.from, transition.to} }.should eq([{"idle", "spin"}])
        driver.click("anim-condition-add:0")
        panel.layer.transitions[0].conditions.map(&.parameter).should eq(["powered"])
        driver.click("anim-transition-exit:0")
        panel.layer.transitions[0].has_exit_time.should be_false

        result = driver.mcp(url, "run_command", {"id" => JSON::Any.new("animation.save")})
        result["isError"]?.try(&.as_bool).should_not be_true
        saved = Garnet::Animation::AnimationGraph.from_json(File.read(File.join(root, "scenes", "animations", "rotor.animgraph.json")))
        saved.layers.first.transitions.size.should eq(1)

        # The parameters panel drives the preview: powered on → spin.
        driver.click("anim-play-toggle")
        player = mode.graph_player || fail "no graph player"
        3.times { driver.frame(50.milliseconds) }
        player.evaluator.current_state("base").should eq("idle")
        driver.click("anim-param-value:powered")
        4.times { driver.frame(50.milliseconds) }
        player.evaluator.current_state("base").should eq("spin")
      end
    end
  end
end
