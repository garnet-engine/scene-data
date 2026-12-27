require "spec"
require "file_utils"
require "uuid"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/editor/workspace"

private module AssetsModeFixture
  alias D = Garnet::SceneData
  alias E = Garnet::Editor
  alias U = Garnet::UI

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-assets-mode-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(root, "assets", "scenes"))
    Dir.mkdir_p(File.join(root, "assets", "textures"))
    Dir.mkdir_p(File.join(root, "assets", "props"))
    File.write(File.join(root, "garnet.project.json"), <<-JSON)
      {
        "schema": 1,
        "name": "Assets Mode Test",
        "app_id": "org.example.assetsmode",
        "executable": "AssetsModeTest",
        "entry": "game.cr",
        "assets": {"roots": ["assets"]},
        "scenes": {"paths": ["assets/scenes/main.json"], "start": "main"},
        "targets": {"desktop": {"platform": "desktop", "backend": "gl"}}
      }
      JSON
    File.write(File.join(root, "game.cr"), %q(puts "ok"))
    File.write(File.join(root, "assets", "scenes", "main.json"),
      %({"version": 1, "root": {"id": "main", "children": [{"id": "door", "instance": "door"}]}}))
    File.write(File.join(root, "assets", "scenes", "main.json.garnet.json"),
      {guid: UUID.random.to_s, kind: "scene", id: "main", settings: {} of String => String}.to_json)
    File.write(File.join(root, "assets", "props", "door.json"),
      %({"version": 1, "root": {"id": "door", "name": "Door"}}))
    File.write(File.join(root, "assets", "props", "door.json.garnet.json"),
      {guid: UUID.random.to_s, kind: "scene", id: "door", settings: {} of String => String}.to_json)
    File.write(File.join(root, "assets", "textures", "crate.png"), Bytes.new(64, 0x7f_u8))
    File.write(File.join(root, "assets", "textures", "crate.png.garnet.json"),
      {guid: UUID.random.to_s, kind: "texture", id: "tex.crate", settings: {} of String => String}.to_json)

    project = E::Project.open(root)
    plugins = E::PluginSet.discover
    factory = ->(_p : E::Project) { D::Registry.new }
    session = E::ProjectSession.new(project, factory, documents: plugins.document_registry)
    editor = E::Workspace.new(session.active.document.to_json, font, session.active.path,
      project_session: session, plugins: plugins)
    begin
      yield root, editor, session, plugins
    ensure
      editor.close
      FileUtils.rm_rf(root)
    end
  end
end

describe Garnet::Editor::AssetsMode do
  it "reopens the captured scene or asset selection only when every target still exists" do
    AssetsModeFixture.with_project do |_, editor, session, plugins|
      editor.select_nodes(["main", "door"])
      scene = plugins.mode("scenes").mode.attachment_sources.first.capture
      editor.select_node(nil)
      editor.set_mode("assets")
      mode = plugins.mode("assets").mode.as(Garnet::Editor::AssetsMode)
      guid = session.database.entry("tex.crate").guid
      mode.select_asset(guid)
      asset = mode.attachment_sources.first.capture
      mode.clear_selection
      mode.search = "missing"
      mode.open_trash
      editor.reveal_reference("garnet://scenes/main/door/gone").should be_false
      editor.mode.should eq("assets")
      editor.selection.should be_nil
      editor.reveal_reference(scene.target || fail("Missing attachment target")).should be_true
      editor.mode.should eq("scenes")
      editor.mode_context.selection.should eq(["main", "door"])
      editor.mode_snapshot["ids"].as_a.map(&.as_s).should eq(["main", "door"])
      editor.reveal_reference("garnet://assets/tex.crate/missing").should be_false
      editor.mode.should eq("scenes")
      editor.reveal_reference(asset.target || fail("Missing attachment target")).should be_true
      editor.frame(1280_f32, 820_f32).find(test_id: "assets-item:tex.crate").size.should eq(1)
      mode.selected.should eq([guid])
      editor.mode.should eq("assets")
      editor.mode_snapshot["ids"].as_a.map(&.as_s).should eq([guid])
      editor.mode_snapshot("scenes")["selection"]["target"].as_s.should eq(scene.target)
      editor.mode.should eq("assets")
    end
  end

  it "captures only the selected scene entities or asset sources when requested" do
    AssetsModeFixture.with_project do |root, editor, session, plugins|
      scene = plugins.mode("scenes").mode.attachment_sources
      scene.map(&.kind).should eq([Garnet::Editor::AttachmentKind::Selection])
      editor.select_node("door")
      selection = scene.first.capture
      selection.files.should be_empty
      node = JSON.parse(selection.text)["entities"].as_a.first
      node["id"].should eq("door")
      node["parent"].should eq("main")
      node["name"].should eq("Door")

      editor.set_mode("assets")
      mode = plugins.mode("assets").mode.as(Garnet::Editor::AssetsMode)
      mode.attachment_sources.map(&.kind).should eq([Garnet::Editor::AttachmentKind::Selection])
      source = mode.attachment_sources.first
      expect_raises(ArgumentError, /Select/) { source.capture }
      mode.select_asset(session.database.entry("tex.crate").guid)
      asset = source.capture
      asset.files.should eq([File.join(File.realpath(root), "assets", "textures", "crate.png")])
      JSON.parse(asset.text)["assets"][0]["id"].should eq("tex.crate")
      mode.select_asset(session.database.entry("door").guid)
      source.capture.files.first.should end_with("door.json")
      asset.files.first.should end_with("crate.png")
    end
  end

  it "browses folders, filters by search and kind, switches Grid/List, and selects assets" do
    AssetsModeFixture.with_project do |_root, editor, session, plugins|
      editor.set_mode("assets")
      mode = plugins.mode("assets").mode.as(Garnet::Editor::AssetsMode)
      frame = editor.frame(1280_f32, 820_f32)

      # All 3 assets visible at root
      frame.find(test_id: "assets-item:main").size.should eq(1)
      frame.find(test_id: "assets-item:door").size.should eq(1)
      frame.find(test_id: "assets-item:tex.crate").size.should eq(1)

      # Filter to folder "props"
      mode.select_folder("props")
      frame = editor.frame(1280_f32, 820_f32)
      frame.find(test_id: "assets-item:door").size.should eq(1)
      frame.find(test_id: "assets-item:tex.crate").should be_empty

      # Back to root, search by kind
      mode.select_folder("")
      mode.search = "kind:texture"
      frame = editor.frame(1280_f32, 820_f32)
      frame.find(test_id: "assets-item:tex.crate").size.should eq(1)
      frame.find(test_id: "assets-item:main").should be_empty

      # Switch to List view & clear search
      mode.search = ""
      mode.grid_view = false
      frame = editor.frame(1280_f32, 820_f32)
      frame.find(test_id: "assets-col:name").size.should eq(1)
      frame.find(test_id: "assets-item:door").size.should eq(1)

      # Selecting door shows its references (used by main) in the inspector
      door_guid = session.database.entry("door").guid
      mode.select_asset(door_guid)
      frame = editor.frame(1280_f32, 820_f32)
      frame.find(test_id: "assets-open-primary").size.should eq(1)
      frame.find(test_id: "assets-usedby:main").size.should eq(1)
    end
  end

  it "renames, trashes, restores, and undoes asset operations end to end" do
    AssetsModeFixture.with_project do |root, editor, session, plugins|
      editor.set_mode("assets")
      mode = plugins.mode("assets").mode.as(Garnet::Editor::AssetsMode)
      editor.frame(1280_f32, 820_f32)

      crate_guid = session.database.entry("tex.crate").guid
      mode.select_asset(crate_guid)
      mode.begin_rename
      mode.commit_rename("wood_crate.png").should be_true
      File.exists?(File.join(root, "assets", "textures", "wood_crate.png")).should be_true
      session.database.entry("tex.crate").path.should eq("textures/wood_crate.png")

      # Wait for background reimport triggered by rename before undoing
      deadline = Time.instant + 5.seconds
      while session.refreshing?
        raise "import timed out" if Time.instant > deadline
        editor.frame(1280_f32, 820_f32)
        sleep 5.milliseconds
      end

      # Undo rename via mode history
      mode.history(true).should be_true
      File.exists?(File.join(root, "assets", "textures", "crate.png")).should be_true

      deadline = Time.instant + 5.seconds
      while session.refreshing?
        raise "import timed out" if Time.instant > deadline
        editor.frame(1280_f32, 820_f32)
        sleep 5.milliseconds
      end

      # Trash and restore
      mode.select_asset(crate_guid)
      mode.trash_selected
      session.database.entry?("tex.crate").should be_nil
      deadline = Time.instant + 5.seconds
      while session.refreshing?
        raise "import timed out" if Time.instant > deadline
        editor.frame(1280_f32, 820_f32)
        sleep 5.milliseconds
      end
      mode.open_trash
      frame = editor.frame(1280_f32, 820_f32)
      frame.find(test_id: "assets-restore:#{crate_guid}").size.should eq(1)
      mode.restore_trashed(crate_guid)
      session.database.entry?("tex.crate").should_not be_nil
    end
  end

  it "answers AssetPicker requests from other modes" do
    AssetsModeFixture.with_project do |_root, editor, session, plugins|
      editor.frame(1280_f32, 820_f32)
      picked = nil.as(String?)
      editor.mode_context.pick_asset("Door scene", kinds: ["scene"]) { |ref| picked = ref }
      editor.mode.should eq("assets")
      frame = editor.frame(1280_f32, 820_f32)
      frame.find(test_id: "assets-pick-cancel").size.should eq(1)
      frame.find(test_id: "assets-item:tex.crate").should be_empty

      mode = plugins.mode("assets").mode.as(Garnet::Editor::AssetsMode)
      mode.open_asset(session.database.entry("door")).should be_true
      picked.should eq("door")
      editor.mode.should eq("scenes")
    end
  end
end
