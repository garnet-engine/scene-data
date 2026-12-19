require "spec"
require "file_utils"
require "garnet-ui/testing"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/editor/workspace"

private def builder_project(&)
  dir = File.tempname("ui-project")
  Dir.mkdir_p(File.join(dir, "assets"))
  File.write(File.join(dir, "garnet.project.json"), {
    schema: 1, name: "Designer", app_id: "org.example.designer", assets: {roots: ["assets"]},
    scenes: {start: "main"}, targets: {desktop: {backend: "gl"}},
  }.to_json)
  path = File.join(dir, "assets/main.scene.json")
  File.write(path, %({"version":1,"root":{"id":"world"}}))
  File.write(path + ".garnet.json", {version: 1, guid: "00000000-0000-4000-8000-000000000001", kind: "scene", id: "main"}.to_json)
  session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(dir),
    ->(_project : Garnet::Editor::Project) { Garnet::SceneData::Registry.new },
    documents: Garnet::Editor::PluginSet.discover.document_registry)
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  workspace = Garnet::Editor::Workspace.new(session.active.document.to_json, font, path, project_session: session)
  workspace.frame(1280_f32, 820_f32)
  workspace.set_mode("ui", switch: true)
  workspace.frame(1280_f32, 820_f32)
  mode = workspace.plugins.mode("ui").mode.as(Garnet::Editor::UIBuilder)
  yield workspace, session, mode
ensure
  workspace.try(&.close)
  FileUtils.rm_rf(dir) if dir
end

describe Garnet::Editor::UIDocument do
  it "preserves extensions and rejects duplicate IDs, invalid style, cycles and stale edits atomically" do
    doc = Garnet::Editor::UIDocument.new("ui", JSON.parse(%({"schema":"garnet-ui-v1","root":{"type":"column","id":"a","custom":42,"children":[{"type":"row","id":"b"}]}})))
    before = doc.tree
    add = JSON.parse(%({"op":"add_node","parent":"b","node":{"type":"panel","id":"c"}}))
    expect_raises(Garnet::SceneData::Error) { doc.apply_json([add, add]) }
    doc.tree.should eq(before)
    doc.can_undo?.should be_false
    inverse = doc.apply_json([add])
    doc.tree["root"]["custom"].as_i.should eq(42)
    expect_raises(Garnet::SceneData::Error) { doc.apply_json(inverse, 0_u64) }
    expect_raises(Garnet::SceneData::Error) { doc.apply_json([JSON.parse(%({"op":"move_node","id":"b","parent":"c"}))]) }
    expect_raises(Garnet::SceneData::Error) { doc.apply_json([JSON.parse(%({"op":"set_style","id":"b","values":{"width":"bad"}}))]) }
    doc.revision.should eq(1)
    doc.apply_json(inverse)
    doc.tree.should eq(before)
    doc.undo.should be_true
    doc.redo.should be_true
    doc.tree.should eq(before)
  end

  it "edits validated theme tokens and restores the base theme" do
    doc = Garnet::Editor::UIDocumentType.new("theme").create_blank(Garnet::SceneData::Registry.new)
    doc.apply_json([JSON.parse(%({"op":"set_token","group":"colors","name":"primary","value":"#abc123"}))])
    doc.tree["colors"]["primary"].as_s.should eq("#abc123")
    expect_raises(Garnet::SceneData::Error) { doc.apply_json([JSON.parse(%({"op":"set_token","group":"colors","name":"primary","value":"invalid"}))]) }
    doc.undo.should be_true
    doc.tree["colors"].as_h.should be_empty
  end
end

describe Garnet::Editor::UIBuilder do
  it "saves pending inspector edits and preserves units on a single-axis resize" do
    builder_project do |ws, session, mode|
      driver = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 820_f32)
      driver.click(test_id: "ui-new")
      deadline = Time.instant + 8.seconds
      until mode.active_reference || Time.instant > deadline
        ws.frame(1280_f32, 820_f32)
        sleep 10.milliseconds
      end
      ref = mode.active_reference || fail("Screen did not import")
      assets = driver.refresh.accessibility.find!(&.test_id.==("ui-asset:#{ref}"))
      assets.bounds.height.should be <= 32_f32
      driver.click(test_id: "ui-add:button")
      mode.refresh
      mode.selected.should eq("button")
      doc = session.document(ref).document
      driver.click(test_id: "ui-field:bind")
      driver.type("skill").should be_true
      driver.click(test_id: "ui-save")
      mode.refresh
      saved = JSON.parse(File.read(session.document(ref).path))
      saved["root"]["children"][0]["bind"]?.should eq("skill")
      doc.apply_json([JSON.parse(%({"op":"set_style","id":"button","values":{"width":"50%","height":"20%"}}))])
      ws.frame(1280_f32, 820_f32)
      canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
      preview = mode.canvas.frame || fail("Missing canvas frame")
      box = preview.elements.find! { |item| item[1] == "button" }[3]
      scale = {(canvas.width - 32)/960, (canvas.height - 32)/540}.min
      x = canvas.x + canvas.width/2 + (box.x + box.width - 480) * scale
      y = canvas.y + canvas.height/2 + (box.y + box.height - 270) * scale
      driver.router.move(x, y)
      driver.router.down
      driver.router.move(x + 30_f32, y)
      driver.router.up
      mode.refresh
      style = doc.tree["root"]["children"][0]["style"]
      style["width"].as_s.ends_with?("%").should be_true
      style["width"].as_s.rchop('%').to_f.should be > 50.0
      style["height"].as_s.should eq("20%")
      mode.history(true)
      doc.tree["root"]["children"][0]["style"]["width"].as_s.should eq("50%")
    end
  end

  it "authors through Workshop, tests scaled clicks, undoes and reloads the game document" do
    builder_project do |ws, session, mode|
      driver = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 820_f32)
      driver.click(test_id: "ui-new")
      deadline = Time.instant + 8.seconds
      until mode.active_reference || Time.instant > deadline
        ws.frame(1280_f32, 820_f32)
        sleep 10.milliseconds
      end
      ref = mode.active_reference || fail("Screen did not import")
      assets = driver.refresh.accessibility.find!(&.test_id.==("ui-asset:#{ref}"))
      assets.bounds.height.should be <= 32_f32
      driver.click(test_id: "ui-add:button")
      mode.refresh
      mode.selected.should eq("button")
      doc = session.document(ref).document
      canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
      preview = mode.canvas.frame || fail("Missing canvas frame")
      box = preview.elements.find! { |item| item[1] == "button" }[3]
      scale = {(canvas.width - 32)/960, (canvas.height - 32)/540}.min
      x = canvas.x + canvas.width/2 + (box.x + box.width/2 - 480) * scale
      y = canvas.y + canvas.height/2 + (box.y + box.height/2 - 270) * scale
      driver.click(test_id: "ui-node:screen")
      mode.refresh
      driver.refresh
      driver.pointer_click(x, y)
      mode.selected.should eq("button")
      mode.canvas.action.should be_nil
      mode.refresh
      driver.click(test_id: "ui-test")
      mode.refresh
      driver.pointer_click(x, y)
      mode.canvas.action.should eq("confirm")
      driver.click(test_id: "ui-test")
      mode.refresh
      driver.click(test_id: "ui-field:bind")
      driver.type("skill").should be_true
      driver.press(:enter)
      mode.refresh
      doc.tree["root"]["children"][0]["bind"].as_s.should eq("skill")
      driver.click(test_id: "ui-field:sample")
      driver.type("Tide").should be_true
      driver.press(:enter)
      mode.refresh
      doc.tree.to_json.should_not contain("Tide")
      sample_frame = mode.canvas.frame || fail("Missing preview")
      sample_frame.elements.find! { |item| item[1] == "button" }[0][Garnet::UI::Caption].label.text.should eq("Tide")
      mode.history(true)
      mode.history(true)
      doc.tree["root"]["children"].as_a.should be_empty
      mode.history(false)
      mode.save
      path = session.document(ref).path
      Garnet::UI::Declarative::Document.from_json(File.read(path)).root.children.first.action.should eq("confirm")
      session.refresh
      deadline = Time.instant + 8.seconds
      while session.refreshing? && Time.instant < deadline
        session.poll
        sleep 10.milliseconds
      end
      session.refreshing?.should be_false
      session.close_document(ref)
      mode.open_asset(ref).should be_true
      session.document(ref).document.tree.should eq(doc.tree)
    end
  end
end
