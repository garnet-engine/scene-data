require "spec"
require "file_utils"
require "garnet-ui/testing"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/editor/workspace"

private def world_panel_project(&)
  dir = File.tempname("world-panel")
  Dir.mkdir_p(File.join(dir, "assets"))
  File.write(File.join(dir, "garnet.project.json"), {
    schema: 1, name: "Designer", app_id: "org.example.designer", assets: {roots: ["assets"]},
    scenes: {start: "main"}, targets: {desktop: {backend: "gl"}},
  }.to_json)
  path = File.join(dir, "assets/main.scene.json")
  File.write(path, <<-JSON)
    {"version":1,"root":{"id":"world","children":[
      {"id":"camera","components":[
        {"type":"garnet.camera3d","version":1,"values":{"orthographic":true,"ortho_height":4.0}},
        {"type":"garnet.transform3d","version":1,"values":{"z":6.0}}]},
      {"id":"hud"},
      {"id":"sign","components":[{"type":"garnet.world_ui3d","version":1,"values":{"screen":"screen","world_width":3.0}}]}
    ]}}
    JSON
  File.write(path + ".garnet.json", {version: 1, guid: "00000000-0000-4000-8000-000000000001", kind: "scene", id: "main"}.to_json)
  screen = File.join(dir, "assets/screen.ui.json")
  File.write(screen, <<-JSON)
    {"schema":"garnet-ui-v1","root":{"id":"map","type":"button","text":"Map","action":"open_map","style":{"width":"100%","height":"100%"}}}
    JSON
  File.write(screen + ".garnet.json", {version: 1, guid: "00000000-0000-4000-8000-000000000002", kind: "ui", id: "screen"}.to_json)
  session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(dir),
    ->(_project : Garnet::Editor::Project) {
      Garnet::SceneData::Registry.new.tap { |registry| Garnet::SceneData::Standard3D.register(registry) }
    }, documents: Garnet::Editor::PluginSet.discover.document_registry)
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  workspace = Garnet::Editor::Workspace.new(session.active.document.to_json, font, path, project_session: session)
  workspace.frame(1280_f32, 860_f32)
  yield workspace, session
ensure
  workspace.try(&.close)
  FileUtils.rm_rf(dir) if dir
end

private alias WorldScreen = Garnet::UI::WorldUI3D::Component

describe Garnet::Editor::WorldPanels do
  it "retains unchanged panels, follows unsaved screen revisions and tears down independent Preview bindings" do
    world_panel_project do |ws, session|
      sign = ws.document.preview["sign"]
      original = sign[WorldScreen].panel
      original.world_width.should eq(3_f32)
      original.world_height.should eq(1.5_f32)
      ws.play
      ws.frame(1280_f32, 860_f32)
      sign[WorldScreen].panel.should be(original)
      game = ws.viewport.game.should_not be_nil
      playing = game["sign"][WorldScreen].panel
      playing.should_not be(original)
      doc = session.document("screen").document
      doc.apply_json([JSON.parse(%({"op":"set_style","id":"map","values":{"padding":5}}))])
      ws.frame(1280_f32, 860_f32)
      original.root.closed?.should be_true
      playing.root.closed?.should be_true
      replacement = game["sign"][WorldScreen].panel
      replacement.root.closed?.should be_false
      ws.stop
      replacement.root.closed?.should be_true
      sign[WorldScreen].panel.root.closed?.should be_false
    end
  end

  it "places the active screen through the UI Builder command and undoes the scene change" do
    world_panel_project do |ws, _session|
      ws.select_node("world")
      ws.set_mode("ui", switch: true)
      builder = ws.plugins.mode("ui").mode.as(Garnet::Editor::UIBuilder)
      builder.open_asset("screen").should be_true
      builder.context.commands.run("ui.place_world_panel", "ui").should be_true
      ws.frame(1280_f32, 860_f32)
      panel = ws.document.preview.root[WorldScreen].panel
      panel.world_width.should eq(2_f32)
      ws.document.undo.should be_true
      ws.frame(1280_f32, 860_f32)
      panel.root.closed?.should be_true
      ws.document.preview.root[WorldScreen]?.should be_nil
    end
  end

  it "cancels a held press on replacement and lets the game receive clicks on a passive panel" do
    world_panel_project do |ws, session|
      ws.play
      viewport = ws.viewport
      router = Garnet::UI::Router.new
      router.present(ws.frame(1280_f32, 860_f32))
      bounds = viewport.game_panel[Garnet::UI::Bounds].rect.should_not be_nil
      router.move(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2)
      router.down
      session.document("screen").document.apply_json([JSON.parse(%({"op":"set_style","id":"map","values":{"padding":3}}))])
      router.present(ws.frame(1280_f32, 860_f32))
      router.up
      viewport.game_panels.last_action.should be_nil
      ws.document.apply(Garnet::SceneData::Operation.set("sign", "garnet.world_ui3d", "interactive", JSON::Any.new(false)))
      router.present(ws.frame(1280_f32, 860_f32))
      router.down
      viewport.advance(16.milliseconds)
      devices = viewport.game_input_devices.should_not be_nil
      devices.mouse.held?(Garnet::Input::MouseButton::Left).should be_true
      router.up
      viewport.game_panels.last_action.should be_nil
    ensure
      router.try(&.close)
    end
  end

  it "cancels a world press when a HUD control covers a moving camera and resumes on a new press" do
    world_panel_project do |ws, _session|
      viewport = ws.viewport
      viewport.game_resolution = {960, 540}
      overlay = Garnet::UI::Widgets.button(style: Garnet::UI::Style.new(layout: Garnet::Layout::Style.new(width: 960, height: 540)))
      overlay << overlay[Garnet::UI::Style].with_display(false)
      hits = 0
      overlay[Garnet::UI::Interactive].state.on(:click) { |_| hits += 1 }
      viewport.on_play_world = ->(_world : Garnet::World, instance : Garnet::SceneData::Instance) {
        instance["hud"] << Garnet::UI::Style.new
        instance["hud"] << overlay
        nil
      }
      ws.play
      router = Garnet::UI::Router.new
      router.present(ws.frame(1280_f32, 860_f32))
      bounds = viewport.game_panel[Garnet::UI::Bounds].rect.should_not be_nil
      router.move(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2)
      router.down
      game = viewport.game.should_not be_nil
      game["camera"] << Garnet::Scene::Components::Transform3D.new(0.25, 0, 6)
      overlay << overlay[Garnet::UI::Style].with_display(true)
      router.present(ws.frame(1280_f32, 860_f32))
      router.up
      viewport.game_panels.last_action.should be_nil
      hits.should eq(0)
      router.down
      router.up
      hits.should eq(1)
      viewport.game_panels.last_action.should be_nil
      overlay << overlay[Garnet::UI::Style].with_display(false)
      router.present(ws.frame(1280_f32, 860_f32))
      router.down
      router.up
      viewport.game_panels.last_action.should eq("open_map")
      hits.should eq(1)
    ensure
      router.try(&.close)
    end
  end

  it "routes a letterboxed Game click once without also pressing the gameplay mouse" do
    world_panel_project do |ws, _session|
      ws.play
      viewport = ws.viewport
      viewport.game_resolution = {960, 540}
      router = Garnet::UI::Router.new
      router.present(ws.frame(1280_f32, 860_f32))
      bounds = viewport.game_panel[Garnet::UI::Bounds].rect.should_not be_nil
      router.move(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2)
      router.down
      viewport.advance(16.milliseconds)
      devices = viewport.game_input_devices.should_not be_nil
      devices.mouse.held?(Garnet::Input::MouseButton::Left).should be_false
      viewport.game_panels.last_action.should be_nil
      router.up
      viewport.game_panels.last_action.should eq("open_map")
    ensure
      router.try(&.close)
    end
  end
end
