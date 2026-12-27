require "spec"
require "file_utils"
require "garnet-ui/testing"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/editor/workspace"

private def builder_project(*, themes = 0, &)
  dir = File.tempname("ui-project")
  Dir.mkdir_p(File.join(dir, "assets"))
  File.write(File.join(dir, "garnet.project.json"), {
    schema: 1, name: "Designer", app_id: "org.example.designer", assets: {roots: ["assets"]},
    scenes: {start: "main"}, targets: {desktop: {backend: "gl"}},
  }.to_json)
  path = File.join(dir, "assets/main.scene.json")
  File.write(path, %({"version":1,"root":{"id":"world"}}))
  File.write(path + ".garnet.json", {version: 1, guid: "00000000-0000-4000-8000-000000000001", kind: "scene", id: "main"}.to_json)
  themes.times do |i|
    theme = File.join(dir, "assets/harbor#{i}.theme.json")
    File.write(theme, Garnet::UI::ThemeAsset.new.to_json)
    File.write(theme + ".garnet.json", {version: 1, guid: UUID.random.to_s, kind: "theme", id: "theme.harbor#{i}"}.to_json)
  end
  reopen_builder(dir, path) { |workspace, session, mode| yield workspace, session, mode }
ensure
  FileUtils.rm_rf(dir) if dir
end

private def reopen_builder(dir, path, *, layout_path = nil, &)
  session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(dir),
    ->(_project : Garnet::Editor::Project) { Garnet::SceneData::Registry.new },
    documents: Garnet::Editor::PluginSet.discover.document_registry)
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  workspace = Garnet::Editor::Workspace.new(session.active.document.to_json, font, path, layout_path, project_session: session)
  workspace.frame(1280_f32, 820_f32)
  workspace.set_mode("ui", switch: true)
  workspace.frame(1280_f32, 820_f32)
  mode = workspace.plugins.mode("ui").mode.as(Garnet::Editor::UIBuilder)
  yield workspace, session, mode
ensure
  workspace.try(&.close)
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

private def review_baseline_files(project, expected)
  # A native Windows path is not a portable glob pattern.
  dir = File.join(project.root, ".garnet", "ui-baselines")
  files = Dir.children(dir).select(&.ends_with?(".json"))
  files.size.should eq(expected)
  files.map { |name| File.join(dir, name) }
end

describe Garnet::Editor::UIBuilder do
  it "reviews four independent sizes in the device grid and restores the prior comparison" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"column","children":[
          {"id":"start","type":"button","text":"Play","style":{"width":180,"height":56},
           "sizes":{"phone":{"width":100},"tablet":{"width":210},"hd":{"width":280}}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      revision = doc.revision
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review compare all-devices].each { |key| click.call(key) }
      views = mode.preview_views
      views.map(&.first).should eq(%w[Desktop Phone Tablet HD])
      views.map { |_, canvas| (canvas.frame || fail("Missing preview")).width }.should eq([960, 390, 1024, 1920])
      bounds = views.map do |name, _|
        driver.refresh.accessibility.find!(&.test_id.==("ui-grid:#{name}")).bounds
      end
      bounds[0].x.should be < bounds[1].x
      bounds[0].y.should be < bounds[2].y
      bounds[3].x.should eq(bounds[1].x)
      bounds[3].y.should eq(bounds[2].y)
      button = ->(canvas : Garnet::Editor::UICanvas) { (canvas.frame || fail("Missing preview")).elements.find!(&.[1].==("start"))[3] }
      views.map { |_, canvas| button.call(canvas).width }.should eq([180, 100, 210, 280])
      click.call("safe")
      views.map { |_, canvas| canvas.safe_bounds.y }.should eq([24, 47, 24, 54])
      click.call("grid:Tablet")
      (mode.canvas.frame || fail("Missing primary")).width.should eq(1024)
      mode.preview_views.map(&.first).sort!.should eq(%w[Desktop HD Phone Tablet])
      doc.revision.should eq(revision)
      doc.apply_json([JSON.parse(%({"op":"set_style","id":"start","values":{"height":64}}))])
      mode.refresh
      mode.preview_views.each { |_, canvas| button.call(canvas).height.should eq(64) }
      click.call("all-devices")
      mode.preview_views.map(&.first).should eq(%w[Tablet Phone])
      views.last[1].frame.should be_nil
      (mode.comparison.frame || fail("Missing comparison")).width.should eq(390)
    end
  end

  it "synchronizes device grid guides without losing a matched RTL comparison" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"bar","type":"row","style":{"width":"100%"},"children":[
          {"id":"first","type":"panel","style":{"width":60,"height":24}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      mode.context.commands.run("ui.compare_directions", "ui")
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      x = ->(canvas : Garnet::Editor::UICanvas) {
        (canvas.frame || fail("Missing preview")).elements.find!(&.[1].==("first"))[3].x
      }
      x.call(mode.comparison).should eq(900)
      %w[all-devices rotate density density:200 guides focus-map].each { |key| click.call(key) }
      mode.preview_views.map { |_, canvas| canvas.frame.try(&.width) }.should eq([270, 390, 1024, 1920])
      mode.preview_views.each do |_, canvas|
        x.call(canvas).should eq(0)
        canvas.guides?.should be_true
        canvas.focus_map?.should be_true
      end
      click.call("all-devices")
      x.call(mode.comparison).should eq(210)
      mode.comparison.guides?.should be_false
      mode.comparison.focus_map?.should be_false
      mode.canvas.guides?.should be_true
      doc.tree.should eq(data)
    end
  end

  it "routes device grid issues and saved baselines to the chosen preview" do
    design_screen do |driver, mode, doc|
      project = mode.context.session.try(&.project) || fail("Missing project")
      root = JSON.parse(%({"id":"screen","type":"column","children":[{"id":"tiny","type":"button","text":"OK","style":{"width":40,"height":36}}]}))
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review all-devices issues].each { |key| click.call(key) }
      click.call("issue:Phone:tiny:Touch target under 44 units")
      mode.selected.should eq("tiny")
      %w[baselines baseline-save baseline-device:Tablet baseline-save baseline-device:HD baseline-save].each { |key| click.call(key) }
      files = review_baseline_files(project, 3)
      files.map { |path| JSON.parse(File.read(path))["profile"]["device"].as_s }.sort!.should eq(%w[Desktop HD Tablet])
      click.call("pixel-save")
      job = mode.context.workspace.take_ui_capture || fail("Missing HD capture")
      {job.width, job.height}.should eq({1920, 1080})
      click.call("review")
      mode.preview_views.size.should eq(1)
      job.finish("Stale capture")
      %w[review all-devices].each { |key| click.call(key) }
      driver.refresh.find(test_id: "ui-pixel-error").should be_empty
      driver.refresh.find(test_id: "ui-pixel-save").size.should eq(1)
    end
  end

  it "captures pixel baselines on demand and links changed pixels to visible widgets" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","style":{"width":300,"height":180},"children":[
          {"type":"button","id":"play","text":"Start","style":{"width":150,"height":48}}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      revision = doc.revision
      workspace = mode.context.workspace
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review baselines].each { |key| click.call(key) }
      driver.refresh.find(test_id: "ui-pixel-save").size.should eq(1)
      workspace.take_ui_capture.should be_nil
      click.call("pixel-save")
      capture = workspace.take_ui_capture || fail("Missing capture")
      capture.drawing.same?((mode.canvas.frame || fail("Missing preview")).drawing).should be_true
      workspace.take_ui_capture.should be_nil
      width, height = capture.width, capture.height
      {width, height}.should eq({960, 540})
      stride = width * 4 + 4
      pixels = Bytes.new(stride * height)
      capture.finish(Garnet::Graphics::Image.new(width, height, pixels, row_stride: stride))
      mode.refresh
      click.call("pixel-compare")
      pixels[width * 4] = 255_u8 # row padding
      pixels[4 * 14 + stride * 13] = 200_u8
      pixels[4 * 15 + stride * 14 + 3] = 1_u8
      request = workspace.take_ui_capture || fail("Missing comparison")
      request.finish(Garnet::Graphics::Image.new(width, height, pixels, row_stride: stride))
      mode.refresh
      result = -> { driver.refresh.accessibility.find!(&.test_id.==("ui-pixel-result")).label.to_s }
      result.call.should contain("2 pixels")
      mode.canvas.pixel_overlay.should_not be_nil
      click.call("pixel-overlay")
      mode.canvas.pixel_overlay.should be_nil
      click.call("pixel-tolerance")
      result.call.should contain("1 pixel")
      workspace.take_ui_capture.should be_nil
      click.call("pixel-widget:play")
      mode.selected.should eq("play")
      click.call("pixel-update")
      click.call("pixel-confirm")
      click.call("pixel-compare")
      request = workspace.take_ui_capture || fail("Missing updated comparison")
      request.finish(Garnet::Graphics::Image.new(width, height, pixels, row_stride: stride))
      mode.refresh
      result.call.should contain("Match")
      doc.revision.should eq(revision)
    end
  end

  it "uses the pixel inspector to reach a layer behind a transparent widget at the zoomed sample" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"type":"panel","id":"screen","style":{"width":960,"height":540},"children":[
          {"type":"panel","id":"base","style":{"absolute":true,"x":300,"y":150,"width":250,"height":180}},
          {"type":"panel","id":"edge","style":{"absolute":true,"x":300,"y":150,"width":100,"height":180}},
          {"type":"panel","id":"glass","style":{"absolute":true,"x":380,"y":200,"width":200,"height":120,"opacity":0.25}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      revision = doc.revision
      workspace = mode.context.workspace
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review baselines pixel-save].each { |key| click.call(key) }
      stride = 960 * 4 + 8
      bytes = Bytes.new(stride * 540)
      offset = 220 * stride + 400 * 4
      bytes[offset, 4].copy_from(Bytes[17, 34, 51, 255])
      job = workspace.take_ui_capture || fail("No baseline")
      job.finish(Garnet::Graphics::Image.new(960, 540, bytes, row_stride: stride))
      mode.refresh
      click.call("pixel-compare")
      bytes[offset, 4].copy_from(Bytes[17, 34, 52, 255])
      job = workspace.take_ui_capture || fail("No comparison")
      job.finish(Garnet::Graphics::Image.new(960, 540, bytes, row_stride: stride))
      mode.refresh
      driver.refresh.find(test_id: "ui-pixel-widget:glass").size.should eq(1)
      driver.refresh.find(test_id: "ui-pixel-widget:base").should be_empty
      driver.refresh.find(test_id: "ui-pixel-pick").size.should eq(1)
      click.call("pixel-pick")
      driver.refresh.find(test_id: "ui-pixel-result").size.should eq(1)
      mode.canvas.zoom(2_f32)
      canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
      scale = {(canvas.width - 32)/960, (canvas.height - 32)/540}.min * 2
      driver.pointer_click(canvas.x + canvas.width/2 - 79.5_f32 * scale, canvas.y + canvas.height/2 - 49.5_f32 * scale)
      mode.refresh
      sample = driver.refresh.accessibility.find!(&.test_id.==("ui-pixel-sample")).label.to_s
      sample.should contain("400, 220")
      sample.should contain("#112233FF")
      sample.should contain("#112234FF")
      layers = driver.refresh.accessibility.compact_map(&.test_id).select(&.starts_with?("ui-pixel-layer:"))
      layers.should eq(%w[ui-pixel-layer:glass ui-pixel-layer:base ui-pixel-layer:screen])
      click.call("pixel-layer:base")
      mode.selected.should eq("base")
      click.call("pixel-tolerance")
      driver.refresh.find(test_id: "ui-pixel-sample").should be_empty
      mode.canvas.pixel_overlay.should be_nil
      workspace.take_ui_capture.should be_nil
      doc.revision.should eq(revision)
    end
  end

  it "cancels the pixel inspector when leaving review and restores ordinary canvas selection" do
    design_screen do |driver, mode, doc|
      driver.click(test_id: "ui-add:button")
      mode.refresh
      revision = doc.revision
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review baselines pixel-save].each { |key| click.call(key) }
      capture = ->(value : UInt8) {
        request = mode.context.workspace.take_ui_capture || fail("No capture")
        request.finish(Garnet::Graphics::Image.new(960, 540, Bytes.new(960 * 540 * 4, value)))
        mode.refresh
      }
      capture.call(0_u8)
      click.call("pixel-compare")
      capture.call(100_u8)
      driver.refresh.find(test_id: "ui-pixel-pick").size.should eq(1)
      click.call("pixel-pick")
      click_preview_widget(driver, mode, "screen")
      mode.selected.should eq("button")
      driver.refresh.find(test_id: "ui-pixel-sample").size.should eq(1)
      click.call("review")
      click_preview_widget(driver, mode, "screen")
      mode.selected.should eq("screen")
      doc.revision.should eq(revision)
    end
  end

  it "pages the pixel inspector on a reference device and exits with Escape" do
    design_screen do |driver, mode, doc|
      data = doc.tree
      layers = Array.new(8) { |i| {type: "panel", id: "overlay#{i}", style: {absolute: true, width: "100%", height: "100%"}} }
      data["root"].as_h["children"] = JSON.parse(layers.to_json)
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      revision = doc.revision
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review all-devices baselines baseline-device:Phone pixel-save].each { |key| click.call(key) }
      capture = ->(value : UInt8) {
        job = mode.context.workspace.take_ui_capture || fail("No phone capture")
        {job.width, job.height}.should eq({390, 844})
        job.finish(Garnet::Graphics::Image.new(390, 844, Bytes.new(390 * 844 * 4, value)))
        mode.refresh
      }
      capture.call(10_u8)
      click.call("pixel-compare")
      capture.call(20_u8)
      click.call("pixel-pick")
      bounds = driver.refresh.accessibility.find!(&.test_id.==("ui-comparison")).bounds
      driver.pointer_click(bounds.x + bounds.width/2, bounds.y + bounds.height/2)
      mode.refresh
      driver.refresh.find(test_id: "ui-pixel-layer:overlay7").size.should eq(1)
      driver.refresh.find(test_id: "ui-pixel-layer:overlay0").should be_empty
      click.call("pixel-next")
      click.call("pixel-layer:overlay0")
      mode.selected.should eq("overlay0")
      mode.canvas.pixel_marker.should be_nil
      mode.comparison.pixel_marker.should_not be_nil
      driver.pointer_click(bounds.x + bounds.width/2, bounds.y + bounds.height/2)
      mode.refresh
      driver.press(:escape)
      mode.refresh
      mode.comparison.pixel_marker.should be_nil
      driver.refresh.find(test_id: "ui-pixel-sample").should be_empty
      driver.refresh.find(test_id: "ui-pixel-update").size.should eq(1)
      doc.revision.should eq(revision)
    end
  end

  it "preserves an externally edited pixel baseline and reports corrupt data" do
    design_screen do |driver, mode, _|
      workspace = mode.context.workspace
      project = mode.context.session.try(&.project) || fail("Missing project")
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      capture = ->(value : UInt8) {
        job = workspace.take_ui_capture || fail("Missing request")
        pixels = Bytes.new(job.width * job.height * 4)
        pixels[0] = value
        job.finish(Garnet::Graphics::Image.new(job.width, job.height, pixels))
        mode.refresh
      }
      %w[review baselines pixel-save].each { |key| click.call(key) }
      capture.call(0_u8)
      click.call("pixel-compare")
      capture.call(1_u8)
      click.call("pixel-update")
      dir = File.join(project.root, ".garnet", "ui-baselines")
      path = File.join(dir, Dir.children(dir).find!(&.ends_with?(".grtf")))
      File.write(path, "external edit")
      click.call("pixel-confirm")
      error = -> { driver.refresh.accessibility.find!(&.test_id.==("ui-pixel-error")).label.to_s }
      error.call.should contain("changed on disk")
      mode.canvas.pixel_overlay.should be_nil
      click.call("pixel-compare")
      capture.call(2_u8)
      error.call.should contain("Invalid pixel baseline")
      driver.refresh.find(test_id: "ui-pixel-update").should be_empty
      File.read(path).should eq("external edit")
    end
  end

  it "discards late pixel baselines when the preview changes and surfaces capture failures" do
    design_screen do |driver, mode, _|
      workspace = mode.context.workspace
      project = mode.context.session.try(&.project) || fail("Missing project")
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review baselines pixel-save].each { |key| click.call(key) }
      capture = workspace.take_ui_capture || fail("Missing request")
      click.call("device:Phone")
      capture.finish(Garnet::Graphics::Image.new(960, 540, Bytes.new(960 * 540 * 4)))
      mode.refresh
      Dir.exists?(File.join(project.root, ".garnet", "ui-baselines")).should be_false
      click.call("pixel-save")
      second = workspace.take_ui_capture || fail("Missing phone request")
      {second.width, second.height}.should eq({390, 844})
      second.finish("Readback failed")
      mode.refresh
      driver.refresh.accessibility.find!(&.test_id.==("ui-pixel-error")).label.to_s.should contain("Readback failed")
      driver.refresh.find(test_id: "ui-pixel-save").size.should eq(1)
      mode.canvas.pixel_overlay.should be_nil
    end
  end

  it "compares saved review baselines independently by device and language and frames a changed instance" do
    design_screen do |driver, mode, doc|
      project = mode.context.session.try(&.project) || fail("Missing project")
      dir = File.join(project.root, "locales")
      Dir.mkdir_p(dir)
      catalog = File.join(dir, "fr.json")
      File.write(catalog, %({"start":"Jouer"}))
      screen = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","components":{"menu":{"root":{"id":"base","type":"column","children":[
          {"id":"play","type":"button","text":"Play","locale_key":"start","style":{"width":180,"height":48}}]}}},
         "root":{"type":"column","id":"screen","children":[{"id":"card","type":"instance","component":"menu"}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: screen}.to_json)])
      revision = doc.revision
      mode.context.commands.run("ui.reload_locales", "ui")
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      click.call("review")
      driver.refresh.find(test_id: "ui-baselines").size.should eq(1)
      %w[compare baselines baseline-save baseline-other baseline-save compare-locale compare-locale:fr baseline-save].each { |key| click.call(key) }
      review_baseline_files(project, 3)
      File.write(catalog, %({"start":"Démarrer"}))
      click.call("reload-locales")
      change = "baseline-change:card/play"
      label = driver.refresh.accessibility.find!(&.test_id.==("ui-#{change}")).label
      label.to_s.should contain("Jouer")
      label.to_s.should contain("Démarrer")
      click.call(change)
      mode.selected.should eq("card")
      click.call("baseline-primary")
      driver.refresh.find(test_id: "ui-baseline-match").size.should eq(1)
      click.call("baseline-other")
      click.call("baseline-update")
      click.call("baseline-cancel")
      driver.refresh.find(test_id: "ui-#{change}").size.should eq(1)
      click.call("baseline-update")
      click.call("baseline-confirm")
      driver.refresh.find(test_id: "ui-baseline-match").size.should eq(1)
      click.call("expand")
      driver.refresh.find(test_id: "ui-baseline-save").size.should eq(1)
      click.call("expand")
      driver.refresh.find(test_id: "ui-baseline-match").size.should eq(1)
      doc.revision.should eq(revision)
      doc.tree.should eq(screen)
    end
  end

  it "reports review baseline geometry, paint, additions and removals and protects an unreadable file" do
    design_screen do |driver, mode, doc|
      project = mode.context.session.try(&.project) || fail("Missing project")
      screen = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"type":"column","id":"menu","children":[
          {"id":"play","type":"button","text":"Play","style":{"width":100,"height":48,"background":"#123456"}},
          {"id":"old","type":"label","text":"Old"}]}}
        JSON
      replace = -> { doc.apply_json([JSON.parse({op: "replace_document", value: screen}.to_json)]); mode.refresh }
      replace.call
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      click.call("review")
      driver.refresh.find(test_id: "ui-baselines").size.should eq(1)
      %w[baselines baseline-save].each { |key| click.call(key) }
      children = screen["root"]["children"].as_a
      children[0]["style"].as_h.merge!(JSON.parse(%({"width":150,"background":"#654321"})).as_h)
      children[1].as_h["id"] = JSON::Any.new("new")
      replace.call
      find = ->(id : String) { driver.refresh.accessibility.find!(&.test_id.==("ui-baseline-change:#{id}")) }
      find.call("play").label.to_s.should contain("Width")
      find.call("play").label.to_s.should contain("#654321")
      before = driver.refresh.accessibility.find!(&.test_id.==("ui-baseline-before:play:Background"))
      after = driver.refresh.accessibility.find!(&.test_id.==("ui-baseline-after:play:Background"))
      before.label.should eq("#123456")
      after.label.should eq("#654321")
      before.bounds.width.should be > 0
      (before.bounds.x + before.bounds.width).should be <= after.bounds.x
      find.call("old").enabled.should be_false
      find.call("new").label.to_s.should contain("Added")
      mode.history(true)
      mode.refresh
      driver.refresh.find(test_id: "ui-baseline-match").size.should eq(1)
      click.call("test")
      driver.refresh.find(test_id: "ui-baseline-match").should be_empty
      file = review_baseline_files(project, 1).first
      File.write(file, "{broken")
      click.call("test")
      driver.refresh.find(test_id: "ui-baseline-error").size.should eq(1)
      driver.refresh.find(test_id: "ui-baseline-save").should be_empty
      File.read(file).should eq("{broken")
    end
  end

  it "rejects a stale review baseline replacement after a concurrent file change" do
    design_screen do |driver, mode, _|
      project = mode.context.session.try(&.project) || fail("Missing project")
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review baselines baseline-save].each { |key| click.call(key) }
      file = review_baseline_files(project, 1).first
      click.call("add:button")
      click.call("baseline-update")
      external = File.read(file) + "\n"
      File.write(file, external)
      click.call("baseline-confirm")
      File.read(file).should eq(external)
      driver.refresh.find(test_id: "ui-baseline-confirm").should be_empty
      driver.refresh.find(test_id: "ui-baseline-update").size.should eq(1)
    end
  end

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

private def design_screen(&)
  builder_project do |ws, session, mode|
    driver = Garnet::UI::TestDriver.new(mode.view, 1420_f32, 980_f32)
    driver.click(test_id: "ui-new")
    deadline = Time.instant + 8.seconds
    until mode.active_reference || Time.instant > deadline
      ws.frame(1420_f32, 980_f32)
      sleep 10.milliseconds
    end
    ref = mode.active_reference || fail("Screen did not import")
    yield driver, mode, session.document(ref).document, ws
  end
end

describe "Workshop panel layouts" do
  it "keeps the revealed row visible when the window shrinks until the designer scrolls away" do
    design_screen do |driver, mode, doc|
      data = doc.tree
      children = Array.new(50) { |i| {type: "button", id: "item#{i}", text: "Item", style: {absolute: true, width: 100, height: 44}} }
      data["root"].as_h["children"] = JSON.parse(children.to_json)
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click_preview_widget(driver, mode, "item49")
      driver.refresh
      mode.refresh
      driver.refresh.find(test_id: "ui-node:item49").size.should eq(1)
      narrow = Garnet::UI::TestDriver.new(mode.view, 960_f32, 580_f32)
      narrow.refresh
      mode.refresh
      narrow.refresh.find(test_id: "ui-node:item49").size.should eq(1)
      list = narrow.refresh.find(test_id: "ui-layer-list").first
      list[Garnet::UI::Scroll].position.offset = 0_f32
      mode.refresh
      driver.refresh
      mode.refresh
      driver.refresh.find(test_id: "ui-node:item49").should be_empty
      list[Garnet::UI::Scroll].position.offset.should eq(0)
    end
  end

  it "reopens the saved stack and resets it even before an asset is open" do
    builder_project do |_, session, _|
      root = session.project.root
      scene = File.join(root, "assets/main.scene.json")
      layout = File.join(root, "layout.json")
      reopen_builder(root, scene, layout_path: layout) do |ws, _, _|
        ws.run_command("ui.stack_panels").should be_true
        ws.run_command("ui.show_hierarchy").should be_true
        ws.save_layout
      end
      reopen_builder(root, scene, layout_path: layout) do |ws, _, mode|
        saved = mode.layout_state || fail("Missing saved layout")
        saved["active"].as_s.should eq("library")
        ws.run_command("ui.previous_layout").should be_false
        ws.run_command("ui.reset_layout").should be_true
        reset = mode.layout_state || fail("Missing reset layout")
        reset["first"]["active"].as_s.should eq("library")
        ws.frame(960_f32, 660_f32)
      end
    end
  end

  it "reclaims both sidebars and brings them back at the saved widths" do
    design_screen do |driver, mode, doc|
      bounds = -> { driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds }
      before = bounds.call
      saved = mode.layout_state
      revision = doc.revision
      driver.refresh.find(test_id: "toggle:library").size.should eq(1)
      driver.click(test_id: "toggle:library")
      bounds.call.width.should be > before.width
      driver.click(test_id: "toggle:inspector")
      bounds.call.width.should be > 1350
      folded = mode.layout_state || fail("No layout")
      folded["first"]["collapsed"].as_bool.should be_true
      folded["second"]["second"]["collapsed"].as_bool.should be_true
      driver.click(test_id: "toggle:inspector")
      driver.click(test_id: "toggle:library")
      bounds.call.should eq(before)
      mode.layout_state.should eq(saved)
      mode.restore_layout_state(folded)
      bounds.call.width.should be > 1350
      doc.revision.should eq(revision)
    end
  end

  it "resets a cramped layout after resize without changing the draft, selection, history or device insets" do
    design_screen do |driver, mode, doc|
      driver.click(test_id: "ui-add:button")
      mode.refresh
      mode.selected.should eq("button")
      revision = doc.revision
      before = doc.tree
      defaults = mode.layout_state || fail("No layout")
      defaults.as_h["device_insets"] = JSON.parse(%({"Desktop":[20,12,10,5]}))
      custom = defaults.clone
      custom.as_h["ratio"] = JSON::Any.new(0.5)
      custom["second"].as_h["ratio"] = JSON::Any.new(0.25)
      mode.restore_layout_state(custom)
      mode.refresh
      narrow = Garnet::UI::TestDriver.new(mode.view, 960_f32, 660_f32)
      width = -> { narrow.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds.width }
      width.call.should be < 160
      mode.context.commands["ui.reset_layout"]?.should_not be_nil
      mode.context.commands.run("ui.reset_layout", "ui").should be_true
      mode.refresh
      width.call.should be > 480
      mode.layout_state.should eq(defaults)
      mode.context.commands.run("ui.previous_layout", "ui").should be_true
      width.call.should be < 160
      mode.layout_state.should eq(custom)
      mode.selected.should eq("button")
      doc.revision.should eq(revision)
      doc.tree.should eq(before)
      mode.history(true)
      doc.tree["root"]["children"].as_a.should be_empty
    end
  end

  it "switches full-width tabs by command and returns to the exact custom arrangement" do
    design_screen do |driver, mode, doc|
      commands = mode.context.commands
      custom = mode.layout_state || fail("No layout")
      custom.as_h["ratio"] = JSON::Any.new(0.25)
      mode.restore_layout_state(custom)
      commands["ui.stack_panels"]?.should_not be_nil
      commands.run("ui.previous_layout", "ui").should be_false
      revision = doc.revision
      commands.run("ui.stack_panels", "ui").should be_true
      stacked = mode.layout_state || fail("No tabs")
      stacked["active"].as_s.should eq("canvas")
      stacked["panels"].as_a.map(&.as_s).should eq(%w[library canvas inspector])
      driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds.width.should be > 1350
      commands.run("ui.show_hierarchy", "ui").should be_true
      driver.refresh.find(test_id: "ui-new").size.should eq(1)
      commands.run("ui.show_inspector", "ui").should be_true
      driver.refresh.find(test_id: "ui-field:id").size.should eq(1)
      commands.run("ui.show_canvas", "ui").should be_true
      commands.run("ui.stack_panels", "ui").should be_true
      commands.run("ui.previous_layout", "ui").should be_true
      mode.layout_state.should eq(custom)
      doc.revision.should eq(revision)
    end
  end
end

describe "Workshop Inspector keyboard" do
  it "paints the focused section distinctly and clears the ring on traversal" do
    design_screen do |driver, _, _|
      section = driver.refresh.find(test_id: "ui-section:Layout").first
      resting = section[Garnet::UI::BoxStyle]
      driver.router.focus_by_id("ui-section:Layout").should be_true
      driver.refresh
      section[Garnet::UI::BoxStyle].should_not eq(resting)
      driver.press(:tab)
      driver.refresh
      section[Garnet::UI::BoxStyle].should eq(resting)
    end
  end

  it "retains focus on a section when toggled and skips closed controls in both directions" do
    design_screen do |driver, mode, doc|
      revision = doc.revision
      driver.click(test_id: "ui-field:id")
      30.times do
        driver.press(:tab)
        break if driver.refresh.accessibility.any? { |node| node.focused && node.test_id == "ui-section:Layout" }
      end
      driver.press(:enter)
      mode.refresh
      driver.refresh
      driver.router.focused_id.should eq("ui-section:Layout")
      driver.press(:tab)
      driver.refresh.accessibility.find(&.focused).try(&.test_id).should eq("ui-section:Constraints")
      driver.press(:tab, Garnet::Input::Modifiers::Shift)
      driver.press(:enter)
      mode.refresh
      driver.refresh
      driver.router.focused_id.should eq("ui-section:Layout")
      driver.press(:tab)
      driver.refresh.accessibility.find(&.focused).try(&.test_id).should eq("ui-direction:column")
      doc.revision.should eq(revision)
    end
  end

  it "commits a typed width once and keeps focus on the adjacent unit button after rebuilding" do
    design_screen do |driver, mode, doc|
      revision = doc.revision
      driver.click(test_id: "ui-field:width")
      driver.router.text_command(:select_all)
      driver.type("360")
      driver.press(:tab)
      mode.refresh
      doc.revision.should eq(revision + 1)
      doc.tree["root"]["style"]["width"].as_f.should eq(360)
      driver.refresh
      driver.router.focused_id.should eq("ui-unit:width")
      driver.press(:tab, Garnet::Input::Modifiers::Shift)
      driver.router.focused_id.should eq("ui-field:width")
      doc.revision.should eq(revision + 1)
    end
  end

  it "preserves keyboard focus on reset and token controls after editing padding" do
    design_screen do |driver, mode, doc|
      doc.apply_json([JSON.parse(%({"op":"set_style","id":"screen","values":{"padding":10}}))])
      mode.refresh
      driver.click(test_id: "ui-field:padding")
      driver.router.text_command(:select_all)
      driver.type("24")
      driver.press(:tab)
      mode.refresh
      driver.refresh
      driver.router.focused_id.should eq("ui-reset:padding")
      driver.press(:tab, Garnet::Input::Modifiers::Shift)
      driver.router.text_command(:select_all)
      driver.type("18")
      driver.press(:tab, Garnet::Input::Modifiers::Shift)
      mode.refresh
      driver.refresh
      driver.router.focused_id.should eq("ui-swatch:padding")
      doc.tree["root"]["style"]["padding"].as_f.should eq(18)
      driver.press(:enter)
      mode.refresh
      driver.refresh.find(test_id: "ui-find-token:padding").size.should eq(1)
    end
  end

  it "tabs through a short viewport to an offscreen section and back without losing the focus indicator" do
    design_screen do |_, mode, doc|
      driver = Garnet::UI::TestDriver.new(mode.view, 1180_f32, 560_f32)
      revision = doc.revision
      driver.click(test_id: "ui-field:id")
      target = "ui-section:Accessibility"
      driver.refresh.find(test_id: target).should be_empty
      2.times do |pass|
        120.times do
          driver.press(:tab, pass.zero? ? Garnet::Input::Modifiers::None : Garnet::Input::Modifiers::Shift)
          mode.refresh
          focused = driver.refresh.accessibility.find(&.focused) || fail("Focus left the visible inspector")
          break if focused.test_id == target
        end
        driver.refresh.accessibility.find(&.focused).try(&.test_id).should eq(target)
        target = "ui-field:id"
      end
      doc.revision.should eq(revision)
    end
  end
end

describe "Workshop inspector search" do
  it "filters tokens live, keeps typing focus and applies only exact or unique matches" do
    design_screen do |driver, mode, doc|
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      click.call("section:Layout")
      click.call("swatch:background")
      click.call("find-token:background")
      revision = doc.revision
      driver.type("PRI")
      mode.refresh
      driver.refresh.find(test_id: "ui-token:background:accent").should be_empty
      driver.refresh.find(test_id: "ui-token:background:primary").size.should eq(1)
      driver.press(:enter)
      mode.refresh
      doc.revision.should eq(revision)
      driver.type("mary fore").should be_true
      driver.refresh.find(test_id: "ui-token:background:primary").should be_empty
      driver.press(:enter)
      mode.refresh
      doc.tree["root"]["style"]["background"].as_s.should eq("primary_foreground")
      doc.revision.should eq(revision + 1)
      mode.history(true)
      mode.refresh
      click.call("swatch:background")
      click.call("find-token:background")
      driver.type("unknown")
      driver.press(:enter)
      mode.refresh
      driver.refresh.find(label: "No matching tokens").size.should eq(1)
      click.call("clear-token:background")
      click.call("find-token:background")
      driver.type("primary")
      driver.press(:enter)
      mode.refresh
      doc.tree["root"]["style"]["background"].as_s.should eq("primary")
    end
  end

  it "traverses the filtered token buttons with Tab and activates the focused result" do
    design_screen do |driver, mode, doc|
      %w[section:Layout swatch:background find-token:background].each do |key|
        driver.click(test_id: "ui-#{key}")
        mode.refresh
      end
      driver.type("pri")
      driver.press(:tab)
      driver.press(:tab)
      driver.press(:tab)
      driver.press(:enter)
      mode.refresh
      doc.tree["root"]["style"]["background"].as_s.should eq("primary_foreground")
    end
  end

  it "searches only compatible spacing tokens and retains device scope" do
    design_screen do |driver, mode, doc|
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[size-scope swatch:padding find-token:padding].each { |key| click.call(key) }
      driver.refresh.find(test_id: "ui-token:padding:pill").should be_empty
      driver.type("md")
      driver.press(:enter)
      mode.refresh
      root = doc.tree["root"]
      root["style"]["padding"].as_i.should eq(24)
      root["sizes"]["desktop"]["padding"].as_s.should eq("md")
      mode.history(true)
      mode.refresh
      doc.tree["root"]["sizes"]?.should be_nil
    end
  end

  it "finds screens and assigns themes without leaving the canvas or mounting every match" do
    builder_project(themes: 64) do |ws, session, mode|
      ref = create_component_screen(ws, mode, "menu")
      doc = session.document(ref).document
      revision = doc.revision
      driver = Garnet::UI::TestDriver.new(mode.view, 1420_f32, 980_f32)
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[section:Layout section:Appearance section:Theme find-theme].each { |key| click.call(key) }
      driver.type("missing")
      driver.refresh.find(label: "No matching assets").size.should eq(1)
      click.call("clear-theme")
      click.call("find-theme")
      driver.type("harbor")
      driver.press(:enter)
      mode.refresh
      doc.revision.should eq(revision)
      driver.refresh.find(label: "Showing 6 of 64 matches").size.should eq(1)
      driver.refresh.accessibility.count(&.test_id.try(&.starts_with?("ui-theme:"))).should eq(6)
      driver.type("42.theme").should be_true
      click.call("theme:theme.harbor42")
      doc.tree["theme"].as_s.should eq("theme.harbor42")
      ws.mode.should eq("ui")
      click.call("find-asset")
      driver.type("THEME.HARBOR5")
      driver.refresh.accessibility.find!(&.test_id.try(&.starts_with?("ui-asset:"))).test_id.should eq("ui-asset:theme.harbor5")
      driver.press(:enter)
      mode.refresh
      mode.active_reference.should eq("theme.harbor5")
      click.call("find-asset")
      driver.type("menu")
      driver.press(:enter)
      mode.refresh
      mode.active_reference.should eq(ref)
      doc.tree["theme"].as_s.should eq("theme.harbor42")
      ws.mode.should eq("ui")
    end
  end

  it "browses a large theme library through Assets and returns without editing on cancellation" do
    builder_project(themes: 64) do |ws, session, mode|
      ref = create_component_screen(ws, mode, "menu")
      doc = session.document(ref).document
      revision = doc.revision
      driver = Garnet::UI::TestDriver.new(mode.view, 1420_f32, 980_f32)
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      driver.refresh.accessibility.count(&.test_id.try(&.starts_with?("ui-asset:"))).should be <= 6
      %w[section:Layout section:Appearance section:Theme pick-theme].each { |key| click.call(key) }
      ws.mode.should eq("assets")
      mode.context.asset_picker.pending.try(&.kinds).should eq(["theme"])
      mode.context.cancel_asset_pick
      ws.mode.should eq("ui")
      doc.revision.should eq(revision)
      click.call("pick-theme")
      assets = ws.plugins.mode("assets").mode.as(Garnet::Editor::AssetsMode)
      assets.search = "harbor63"
      frame = ws.frame(1420_f32, 980_f32)
      frame.find(test_id: "assets-item:theme.harbor63").size.should eq(1)
      frame.find(test_id: "assets-item:theme.harbor62").should be_empty
      assets.open_asset(session.database.entry("theme.harbor63")).should be_true
      ws.mode.should eq("ui")
      mode.active_reference.should eq(ref)
      doc.tree["theme"].as_s.should eq("theme.harbor63")
      doc.revision.should eq(revision + 1)
      mode.history(true)
      mode.refresh
      doc.tree["theme"]?.should be_nil
      click.call("browse-ui")
      mode.context.asset_picker.pending.try(&.kinds).should eq(%w[ui theme])
      assets.open_asset(session.database.entry("theme.harbor63")).should be_true
      mode.active_reference.should eq("theme.harbor63")
    end
  end
end

describe "Workshop UI authoring" do
  it "edits typed project widget properties, rejects invalid values and reloads the saved preview" do
    properties = [
      Garnet::UI::Declarative::WidgetProperty.number("fraction", 0.5, minimum: 0, maximum: 1, label: "Fill"),
      Garnet::UI::Declarative::WidgetProperty.integer("segments", 6, minimum: 1, maximum: 32),
      Garnet::UI::Declarative::WidgetProperty.choice("origin", "top", %w[top left]),
      Garnet::UI::Declarative::WidgetProperty.boolean("clockwise", true),
      Garnet::UI::Declarative::WidgetProperty.text("caption", "Mana"),
    ]
    Garnet::UI::Declarative::Catalog.register("test_meter", properties: properties) do |spec, ctx|
      meter = Garnet::UI::Widgets.panel(spec.style.to_ui_style(ctx.theme))
      meter << Garnet::UI::Amount.new(spec.number("fraction"))
      meter
    end
    design_screen do |driver, mode, doc|
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      set = ->(key : String, value : String) {
        driver.click(test_id: "ui-field:property:#{key}")
        driver.router.text_command(:select_all)
        driver.type(value)
        driver.press(:enter)
        mode.refresh
      }
      %w[group:Project add:test_meter].each { |key| click.call(key) }
      widget = -> { doc.tree["root"]["children"][0] }
      amount = -> {
        frame = mode.canvas.frame || fail("Missing preview")
        frame.elements.find!(&.[1].==("test_meter"))[0][Garnet::UI::Amount].value
      }
      amount.call.should eq(0.5)
      widget.call["fraction"]?.should be_nil
      revision = doc.revision
      set.call("fraction", "1.5")
      doc.revision.should eq(revision)
      amount.call.should eq(0.5)
      set.call("fraction", "0.8")
      amount.call.should eq(0.8_f32)
      set.call("segments", "12")
      set.call("caption", "Stamina")
      click.call("property:origin:left")
      click.call("property:clockwise")
      widget.call["clockwise"].as_bool.should be_false
      click.call("reset:property:clockwise")
      widget.call["clockwise"]?.should be_nil
      mode.history(true)
      mode.refresh
      widget.call["clockwise"].as_bool.should be_false
      driver.click(test_id: "ui-field:property:segments")
      driver.router.text_command(:select_all)
      driver.type("16")
      mode.save
      session = mode.context.session || fail("Missing session")
      file = session.document(mode.active_reference || fail("Missing screen"))
      saved = Garnet::UI::Declarative::Document.from_json(File.read(file.path))
      attrs = saved.root.children.first.attributes
      attrs["segments"].as_i.should eq(16)
      attrs["fraction"].as_f.should eq(0.8)
      attrs["origin"].as_s.should eq("left")
      attrs["caption"].as_s.should eq("Stamina")
      attrs["clockwise"].as_bool.should be_false
      schema = Garnet::Editor::UIDocumentType.new("ui").document_schema(Garnet::SceneData::Registry.new)
      schema["x-widgets"]["test_meter"]["properties"]["fraction"]["maximum"].as_f.should eq(1)
    end
  end

  it "uses catalog controls, types numeric settings and isolates preview samples" do
    design_screen do |driver, mode, doc|
      driver.click(test_id: "ui-add:slider")
      mode.refresh
      driver.click(test_id: "ui-field:maximum")
      driver.type("100")
      driver.press(:enter)
      mode.refresh
      driver.click(test_id: "ui-field:bind")
      driver.type("volume")
      driver.press(:enter)
      mode.refresh
      driver.click(test_id: "ui-field:sample")
      driver.type("75")
      driver.press(:enter)
      mode.refresh
      widget = mode.canvas.frame.try(&.elements.find!(&.[1].==("slider"))[0]) || fail("Missing preview")
      widget[Garnet::UI::Amount].value.should eq(75)
      doc.tree.to_json.should_not contain("75")
      driver.click(test_id: "ui-review")
      mode.refresh
      driver.click(test_id: "ui-safe")
      mode.refresh
      mode.canvas.safe_area?.should be_true
      driver.click(test_id: "ui-compare")
      mode.refresh
      other = mode.comparison.frame || fail("Missing phone preview")
      other.elements.find!(&.[1].==("slider"))[0][Garnet::UI::Amount].value.should eq(75)
      driver.click(test_id: "ui-rotate")
      mode.refresh
      driver.click(test_id: "ui-density")
      mode.refresh
      driver.click(test_id: "ui-density:200")
      mode.refresh
      (mode.canvas.frame || fail("Missing rotated preview")).elements.find!(&.[1].==("screen"))[3].width.should eq(246)
      doc.tree.to_json.should_not contain("75")
      driver.click(test_id: "ui-group:Content")
      mode.refresh
      driver.click(test_id: "ui-add:list")
      mode.refresh
      doc.tree["root"]["children"][1]["row_height"].as_i.should eq(28)
    end
  end

  it "drags the first selected root in both previews and restores it when returning to the start" do
    design_screen do |driver, mode, doc|
      %w[review compare].each { |key| driver.click(test_id: "ui-#{key}"); mode.refresh }
      data = JSON.parse(%({"schema":"garnet-ui-v1","root":{"id":"menu","type":"column","style":{"width":"100%","height":70}}}))
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      revision = doc.revision
      widths = -> {
        [mode.canvas, mode.comparison].map do |canvas|
          (canvas.frame || fail("Missing preview")).elements.find!(&.[1].==("menu"))[3].width
        end
      }
      bounds = driver.refresh.accessibility.find!(&.test_id.==("ui-drag:width")).bounds
      driver.router.move(bounds.x + 53, bounds.y + 5)
      driver.router.down
      driver.router.move(bounds.x + 28, bounds.y + 5)
      mode.refresh
      # The runtime snaps 75% of 390 to the nearest physical pixel at 1×.
      widths.call.should eq([720, 293])
      driver.router.move(bounds.x + 53, bounds.y + 5)
      mode.refresh
      widths.call.should eq([960, 390])
      driver.router.up
      mode.refresh
      doc.revision.should eq(revision)
      doc.tree.should eq(data)
      driver.click(test_id: "ui-lock:menu")
      mode.refresh
      driver.refresh.find(test_id: "ui-drag:width").should be_empty
    end
  end

  it "previews percentage drags, cancels on capture loss and commits once on release" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"column","style":{"width":400},"children":[
          {"type":"panel","id":"card","style":{"width":"50%","height":100,"padding":"md"}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      driver.click(test_id: "ui-node:card")
      mode.refresh
      driver.refresh.find(test_id: "ui-drag:padding").should be_empty
      begin_drag = -> {
        bounds = driver.refresh.accessibility.find!(&.test_id.==("ui-drag:width")).bounds
        driver.router.move(bounds.x + 5, bounds.y + 5)
        driver.router.down
        bounds
      }
      width = -> { (mode.canvas.frame || fail("Missing preview")).elements.find!(&.[1].==("card"))[3].width }
      revision = doc.revision
      root = (mode.canvas.frame || fail("Missing preview")).elements.find!(&.[1].==("screen"))[0]
      bounds = begin_drag.call
      driver.router.move(bounds.x + 15, bounds.y + 5)
      mode.refresh
      (mode.canvas.frame || fail("Missing preview")).elements.find!(&.[1].==("screen"))[0].same?(root).should be_true
      width.call.should be_close(240, 0.01)
      doc.tree.should eq(data)
      driver.router.blur
      mode.refresh
      width.call.should eq(200)
      doc.revision.should eq(revision)
      bounds = begin_drag.call
      driver.router.modifiers = Garnet::Input::Modifiers::Shift
      driver.router.move(bounds.x + 20, bounds.y + 5)
      mode.refresh
      width.call.should be_close(206, 0.01)
      driver.router.move(bounds.x + 30, bounds.y + 5)
      mode.refresh
      width.call.should be_close(210, 0.01)
      doc.revision.should eq(revision)
      driver.router.up
      driver.router.modifiers = Garnet::Input::Modifiers::None
      mode.refresh
      doc.revision.should eq(revision + 1)
      doc.tree["root"]["children"][0]["style"]["width"].as_s.should eq("52.5%")
      mode.history(true)
      mode.refresh
      doc.tree.should eq(data)
      width.call.should eq(200)
      bounds = begin_drag.call
      driver.router.move(bounds.x + 15, bounds.y + 5)
      doc.apply_json([JSON.parse(%({"op":"set_style","id":"card","values":{"width":180}}))])
      driver.router.up
      mode.refresh
      width.call.should eq(180)
    end
  end

  it "adjusts mixed padding relatively in one undo and isolates device overrides" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"menu","type":"column","children":[
          {"type":"panel","id":"a","style":{"padding":8,"width":"50%"},"sizes":{"desktop":{"padding":16}}},
          {"type":"panel","id":"b","style":{"padding":3,"width":100}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click = ->(id : String) { driver.click(test_id: "ui-#{id}"); mode.refresh }
      drag = ->(dx : Int32) {
        rect = driver.refresh.accessibility.find!(&.test_id.==("ui-drag:padding")).bounds
        driver.router.move(rect.x + 10, rect.y + 5)
        driver.router.down
        driver.router.move(rect.x + 10 + dx, rect.y + 5)
        mode.refresh
        driver.router.up
        mode.refresh
      }
      click.call("node:a")
      click.call("size-scope")
      drag.call(5)
      card = doc.tree["root"]["children"][0]
      card["sizes"]["desktop"]["padding"].as_f.should eq(21)
      card["style"]["padding"].as_i.should eq(8)
      mode.history(true)
      mode.refresh
      click.call("size-scope")
      driver.router.modifiers = Garnet::Input::Modifiers::Shift
      click.call("node:b")
      driver.router.modifiers = Garnet::Input::Modifiers::None
      driver.refresh.find(test_id: "ui-drag:width").should be_empty
      revision = doc.revision
      drag.call(-5)
      doc.tree["root"]["children"].as_a.map(&.["style"]["padding"].as_f).should eq([3, 0])
      doc.revision.should eq(revision + 1)
      mode.history(true)
      mode.refresh
      doc.tree.should eq(data)
    end
  end

  it "keeps HUD pins fixed while snapping, aligning and overriding one device" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"panel","style":{"width":"100%","height":"100%"},"children":[
          {"type":"panel","id":"badge","style":{"absolute":true,"x":20,"y":16,"width":80,"height":44}},
          {"type":"panel","id":"peer","style":{"absolute":true,"pin_right":true,"x":120,"y":430,"width":50,"height":40}},
          {"type":"panel","id":"origin","style":{"absolute":true,"x":30,"y":64,"width":50,"height":40}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      rect = -> { (mode.canvas.frame || fail("Missing preview")).elements.find!(&.[1].==("badge"))[3] }
      %w[node:badge pin:right pin:bottom guides].each { |key| click.call(key) }
      rect.call.should eq(Garnet::Layout::Rect.new(860, 480, 80, 44))
      canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
      scale = {(canvas.width - 32)/960, (canvas.height - 32)/540}.min
      x = canvas.x + canvas.width/2 - 480 * scale
      y = canvas.y + canvas.height/2 - 270 * scale
      driver.router.move(x + 860 * scale, y + 480 * scale)
      driver.router.down
      driver.router.move(x + 842 * scale, y + 471 * scale)
      driver.refresh
      driver.router.up
      mode.refresh
      rect.call.should eq(Garnet::Layout::Rect.new(840, 470, 100, 54))
      mode.history(true)
      mode.refresh
      rect.call.should eq(Garnet::Layout::Rect.new(860, 480, 80, 44))
      driver.router.modifiers = Garnet::Input::Modifiers::Control
      click.call("node:origin")
      driver.router.modifiers = Garnet::Input::Modifiers::None
      click.call("arrange:x:start")
      rect.call.x.should eq(30)
      mode.history(true)
      mode.refresh
      %w[node:badge size-scope pin:left].each { |key| click.call(key) }
      rect.call.x.should eq(20)
      doc.tree["root"]["children"][0]["style"]["pin_right"].as_bool.should be_true
      click.call("reset:pin_right")
      rect.call.x.should eq(860)
      %w[review all-devices].each { |key| click.call(key) }
      mode.preview_views.size.should eq(4)
      mode.preview_views.each do |_, preview|
        frame = preview.frame || fail("Missing preview")
        box = frame.elements.find!(&.[1].==("badge"))[3]
        (frame.width - box.x - box.width).should eq(20)
        (frame.height - box.y - box.height).should eq(16)
      end
    end
  end

  it "snaps a free resize edge to visible siblings before the grid and preserves percentages" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"panel","style":{"width":400,"height":300},"children":[
          {"type":"panel","id":"card","style":{"absolute":true,"x":20,"y":10,"width":"25%","height":40}},
          {"type":"panel","id":"target","style":{"absolute":true,"x":173,"y":80,"width":70,"height":40}},
          {"type":"panel","id":"hidden","style":{"visible":false,"absolute":true,"x":175,"width":70,"height":40}},
          {"type":"panel","id":"group","style":{"absolute":true,"x":10,"y":180,"width":300,"height":70},"children":[
            {"type":"panel","id":"nested","style":{"absolute":true,"x":165,"width":40,"height":40}}]}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      driver.click(test_id: "ui-node:card")
      mode.refresh
      driver.click(test_id: "ui-guides")
      mode.refresh
      drag = ->(dest : Int32) {
        canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
        scale = {(canvas.width - 32)/960, (canvas.height - 32)/540}.min
        x = canvas.x + canvas.width/2 - 480 * scale
        y = canvas.y + canvas.height/2 - 240 * scale
        driver.router.move(x + 120 * scale, y)
        driver.router.down
        driver.router.move(x + dest * scale, y)
        driver.router.up
        mode.refresh
      }
      drag.call(175)
      style = doc.tree["root"]["children"][0]["style"]
      style["width"].as_s.should eq("38.25%")
      style["height"].as_i.should eq(40)
      mode.history(true)
      mode.refresh
      drag.call(146)
      doc.tree["root"]["children"][0]["style"]["width"].as_s.should eq("32.0%")
      mode.history(true)
      mode.refresh
      driver.click(test_id: "ui-guides")
      mode.refresh
      drag.call(175)
      doc.tree["root"]["children"][0]["style"]["width"].as_s.should eq("38.75%")
    end
  end

  it "selects on the canvas and spaces absolute siblings in visual order with one undo" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"panel","style":{"width":400,"height":300},"children":[
          {"type":"panel","id":"last","style":{"absolute":true,"x":310,"y":210,"width":60,"height":40}},
          {"type":"panel","id":"first","style":{"absolute":true,"x":10,"y":20,"width":"10%","height":30}},
          {"type":"panel","id":"middle","style":{"absolute":true,"x":90,"y":70,"margin_left":5,"width":80,"height":50}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      rect = ->(id : String) { (mode.canvas.frame || fail("No preview")).elements.find!(&.[1].==(id))[3] }
      canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
      scale = {(canvas.width - 32)/960, (canvas.height - 32)/540}.min
      %w[first middle last].each do |id|
        box = rect.call(id)
        driver.pointer_click(canvas.x + canvas.width/2 + (box.x + box.width/2 - 480)*scale,
          canvas.y + canvas.height/2 + (box.y + box.height/2 - 270)*scale)
        mode.refresh
        driver.router.modifiers = Garnet::Input::Modifiers::Control
      end
      driver.router.modifiers = Garnet::Input::Modifiers::None
      mode.canvas.selected_layers.should eq(Set{"first", "middle", "last"})
      click = ->(key : String) { driver.click(test_id: "ui-arrange:#{key}"); mode.refresh }
      revision = doc.revision
      click.call("x:space")
      rect.call("first").x.should eq(10)
      rect.call("middle").x.should eq(140)
      rect.call("last").x.should eq(310)
      doc.tree["root"]["children"][2]["style"]["x"].as_f.should eq(135)
      doc.tree["root"]["children"][1]["style"]["width"].as_s.should eq("10%")
      doc.revision.should eq(revision + 1)
      click.call("x:space")
      doc.revision.should eq(revision + 1)
      mode.history(true)
      mode.refresh
      doc.tree.should eq(data)
      click.call("y:space")
      rect.call("middle").y.should eq(105)
      mode.history(true)
      mode.refresh
      click.call("y:center")
      %w[first middle last].each do |id|
        box = rect.call(id)
        (box.y + box.height/2).should eq(135)
      end
      mode.history(true)
      mode.refresh
      doc.tree.should eq(data)
      click.call("x:end")
      %w[first middle last].each do |id|
        box = rect.call(id)
        (box.x + box.width).should eq(370)
      end
      mode.history(true)
      mode.refresh
      doc.tree.should eq(data)
      driver.click(test_id: "ui-lock:middle")
      mode.refresh
      driver.refresh.find(test_id: "ui-arrange:x:start").should be_empty
    end
  end

  it "respects axis overrides and disables spacing without enough room" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"panel","style":{"width":400,"height":300},"children":[
          {"type":"panel","id":"a","style":{"absolute":true,"width":80,"height":40},"sizes":{"desktop":{"x":10}}},
          {"type":"panel","id":"b","style":{"absolute":true,"x":120,"y":5,"width":80,"height":40}},
          {"type":"panel","id":"c","style":{"absolute":true,"x":250,"y":10,"width":80,"height":40}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      driver.click(test_id: "ui-node:a")
      mode.refresh
      driver.router.modifiers = Garnet::Input::Modifiers::Shift
      driver.click(test_id: "ui-node:c")
      driver.router.modifiers = Garnet::Input::Modifiers::None
      mode.refresh
      buttons = driver.refresh.accessibility
      buttons.find!(&.test_id.==("ui-arrange:x:start")).enabled.should be_false
      buttons.find!(&.test_id.==("ui-arrange:y:space")).enabled.should be_false
      driver.click(test_id: "ui-arrange:y:start")
      mode.refresh
      doc.tree["root"]["children"].as_a.first["sizes"]["desktop"]["x"].as_i.should eq(10)
      doc.tree["root"]["children"].as_a.last["style"]["y"].as_f.should eq(0)
      mode.history(true)
      mode.refresh
      doc.tree.should eq(data)
    end
  end

  it "offers the parent layout for flow children without converting them to absolute coordinates" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"row","children":[
          {"type":"button","id":"first","text":"Start"},{"type":"button","id":"last","text":"Quit"}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      driver.click(test_id: "ui-node:first")
      mode.refresh
      driver.router.modifiers = Garnet::Input::Modifiers::Shift
      driver.click(test_id: "ui-node:last")
      driver.router.modifiers = Garnet::Input::Modifiers::None
      mode.refresh
      driver.refresh.find(test_id: "ui-arrange:x:start").should be_empty
      driver.click(test_id: "ui-layout-parent")
      mode.refresh
      mode.selected.should eq("screen")
      mode.canvas.selected_layers.should be_empty
      doc.tree.should eq(data)
    end
  end

  it "converts actual layout sizes using the padded parent and shows mixed style values" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"column","style":{"width":400,"padding":20},"children":[
          {"type":"label","id":"a","text":"A","style":{"width":"50%"}},
          {"type":"label","id":"b","text":"B","style":{"width":42}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      driver.click(test_id: "ui-node:a")
      mode.refresh
      driver.click(test_id: "ui-unit:width")
      mode.refresh
      doc.tree["root"]["children"][0]["style"]["width"].as_f.should eq(180)
      driver.click(test_id: "ui-unit:width")
      mode.refresh
      doc.tree["root"]["children"][0]["style"]["width"].as_s.should eq("50.0%")
      driver.router.modifiers = Garnet::Input::Modifiers::Shift
      driver.click(test_id: "ui-node:b")
      driver.router.modifiers = Garnet::Input::Modifiers::None
      mode.refresh
      driver.refresh.accessibility.any?(&.label.==("Mixed")).should be_true
      driver.click(test_id: "ui-reset:width")
      mode.refresh
      doc.tree["root"]["children"].as_a.map(&.["style"]["width"]?).should eq([nil, nil])
      mode.history(true)
      doc.tree["root"]["children"][1]["style"]["width"].as_i.should eq(42)
    end
  end

  it "keeps Workshop layer history and selection together across group, style and delete" do
    design_screen do |driver, mode, doc|
      2.times do
        driver.click(test_id: "ui-add:button")
        mode.refresh
      end
      driver.router.modifiers = Garnet::Input::Modifiers::Shift
      driver.click(test_id: "ui-node:button")
      driver.router.modifiers = Garnet::Input::Modifiers::None
      mode.refresh
      driver.click(test_id: "ui-field:width")
      driver.type("80%")
      driver.press(:enter)
      mode.refresh
      doc.tree["root"]["children"].as_a.map(&.["style"]["width"].as_s).should eq(["80%", "80%"])
      driver.click(test_id: "ui-group-layers")
      mode.refresh
      doc.tree["root"]["children"][0]["children"].as_a.size.should eq(2)
      mode.canvas.selected.should eq("group")
      undo = -> { mode.history(true); mode.refresh }
      redo = -> { mode.history(false); mode.refresh }
      undo.call
      mode.canvas.selected.should eq("button")
      mode.canvas.selected_layers.should eq(Set{"button", "button_2"})
      undo.call
      doc.tree["root"]["children"].as_a.map(&.["style"]["width"]?).should eq([nil, nil])
      mode.canvas.selected_layers.should eq(Set{"button", "button_2"})
      redo.call
      redo.call
      mode.canvas.selected.should eq("group")
      mode.canvas.selected_layers.should be_empty
      undo.call
      driver.click(test_id: "ui-remove-layers")
      mode.refresh
      mode.canvas.selected.should eq("screen")
      mode.history_state.should eq({true, false})
      undo.call
      mode.canvas.selected_layers.should eq(Set{"button", "button_2"})
      redo.call
      mode.canvas.selected.should eq("screen")
      mode.canvas.selected_layers.should be_empty
    end
  end

  it "moves a sparse Workshop layer selection up and down without closing gaps" do
    design_screen do |driver, mode, doc|
      data = doc.tree
      data["root"].as_h["children"] = JSON.parse(%w[a b c d].map { |id| {type: "button", id: id} }.to_json)
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click = ->(id : String) { driver.click(test_id: "ui-#{id}"); mode.refresh }
      click.call("node:d")
      driver.router.modifiers = Garnet::Input::Modifiers::Control
      click.call("node:b")
      driver.router.modifiers = Garnet::Input::Modifiers::None
      order = -> { doc.tree["root"]["children"].as_a.map(&.["id"].as_s) }
      revision = doc.revision
      click.call("up")
      order.call.should eq(%w[b a d c])
      doc.revision.should eq(revision + 1)
      driver.refresh.accessibility.find!(&.test_id.==("ui-up")).enabled.should be_false
      click.call("down")
      order.call.should eq(%w[a b c d])
      mode.history(true)
      mode.refresh
      order.call.should eq(%w[b a d c])
      mode.canvas.selected_layers.should eq(Set{"b", "d"})
    end
  end

  it "shows a layer insertion guide and moves a selection in sibling order in one undo" do
    design_screen do |driver, mode, doc, ws|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"menu","type":"column","children":[
          {"type":"button","id":"a"},{"type":"button","id":"b"},
          {"type":"button","id":"c"},{"type":"panel","id":"container"}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click = ->(id : String) { driver.click(test_id: "ui-node:#{id}"); mode.refresh }
      click.call("c")
      driver.router.modifiers = Garnet::Input::Modifiers::Shift
      click.call("b")
      driver.router.modifiers = Garnet::Input::Modifiers::None
      order = -> { doc.tree["root"]["children"].as_a.map(&.["id"].as_s) }
      drag = ->(target : String, fraction : Float32) {
        nodes = driver.refresh.accessibility
        start = nodes.find!(&.test_id.==("ui-node:c")).bounds
        dest = nodes.find!(&.test_id.==("ui-node:#{target}")).bounds
        driver.router.move(start.x + 10, start.y + 10)
        driver.router.down
        driver.router.move(dest.x + 10, dest.y + dest.height * fraction)
        dest
      }
      revision = doc.revision
      row = drag.call("a", 0.1_f32)
      guide = driver.refresh.accessibility.find!(&.test_id.==("ui-insert:a")).bounds
      guide.y.should be_close(row.y, 1)
      doc.revision.should eq(revision)
      driver.router.up
      mode.refresh
      order.call.should eq(%w[b c a container])
      doc.revision.should eq(revision + 1)
      mode.canvas.selected_layers.should eq(Set{"b", "c"})
      captured = ws.mode_snapshot("ui")
      widgets = JSON.parse(captured["selection"]["text"].as_s)["widgets"]
      widgets.as_a.map(&.["id"].as_s).sort!.should eq(%w[b c])
      row = drag.call("a", 0.9_f32)
      guide = driver.refresh.accessibility.find!(&.test_id.==("ui-insert:a")).bounds
      (guide.y + guide.height).should be_close(row.y + row.height, 1)
      driver.router.up
      mode.refresh
      order.call.should eq(%w[a b c container])
      drag.call("container", 0.5_f32)
      driver.router.up
      mode.refresh
      doc.tree["root"]["children"].as_a.last["children"].as_a.map(&.["id"].as_s).should eq(%w[b c])
      mode.history(true)
      mode.refresh
      order.call.should eq(%w[a b c container])
      mode.canvas.selected_layers.should eq(Set{"b", "c"})
      doc.apply_json([JSON.parse(%({"op":"set_style","id":"a","values":{"padding":15}}))])
      click.call("a")
      mode.history(true)
      mode.refresh
      mode.canvas.selected.should eq("a")
      mode.canvas.selected_layers.should be_empty
      target = captured["selection"]["target"].as_s
      ws.reveal_reference("#{target}/missing").should be_false
      mode.selected.should eq("a")
      ws.reveal_reference(target).should be_true
      mode.refresh
      mode.selected.should eq(captured["primary"].as_s)
      mode.canvas.selected_layers.should eq(Set{"b", "c"})
    end
  end

  it "links component instances and reverts overrides without modifying the source" do
    design_screen do |driver, mode, doc, ws|
      driver.click(test_id: "ui-add:button")
      mode.refresh
      driver.click(test_id: "ui-section:Appearance")
      mode.refresh
      driver.click(test_id: "ui-section:Layout")
      mode.refresh
      driver.click(test_id: "ui-section:Component")
      mode.refresh
      driver.click(test_id: "ui-make-component")
      mode.refresh
      driver.click(test_id: "ui-field:override:button")
      driver.router.text_command(:select_all)
      driver.type("Hello")
      driver.press(:enter)
      mode.refresh
      doc.tree["components"]["button"]["root"]["text"].as_s.should eq("Button")
      doc.tree["root"]["children"][0]["overrides"]["button"]["text"].as_s.should eq("Hello")
      driver.click(test_id: "ui-reset-overrides")
      mode.refresh
      driver.click(test_id: "ui-edit-source")
      mode.refresh
      mode.selected.should eq("button")
      link = [mode.active_reference || fail("No screen"), "button", "button"]
      mode.reveal_reference(link).should be_true
      snapshot = ws.mode_snapshot("ui")
      snapshot["selection"]["target"].as_s.should eq(mode.attachment_sources.last.capture.target)
      snapshot["component"].as_s.should eq("button")
      mode.mode_state["primary"].as_s.should eq("button")
      JSON.parse(mode.attachment_sources.last.capture.text)["id"].as_s.should eq("button")
      mode.refresh
      mode.reveal_reference([link.first, "button", "missing"]).should be_false
      driver.click(test_id: "ui-leave-source")
      mode.refresh
      mode.selected.should eq("screen")
    end
  end

  it "forces state paint after device styles on both previews and keeps the original inspector values" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","styles":{"control":{"background":"primary","radius":"md"}},
         "root":{"type":"button","id":"play","text":"Play","class":"control",
           "style":{"width":180,"height":50,"radius":8,"border":1},
           "sizes":{"desktop":{"radius":12,"background":"surface"},"phone":{"radius":16}},
           "states":{"hover":{"radius":24,"background":"accent","border":4},"pressed":{"radius":3},
             "focus":{"radius":7},"selected":{"radius":11},"disabled":{"radius":0}}}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      views = [mode.canvas, mode.comparison]
      paint = ->(canvas : Garnet::Editor::UICanvas) {
        (canvas.frame || fail("Missing state preview")).elements.find!(&.[1].==("play"))[0][Garnet::UI::BoxStyle]
      }
      %w[review compare section:Layout state:hover].each { |key| click.call(key) }
      views.each do |view|
        paint.call(view).radius.should eq(24)
        paint.call(view).fill.should eq(Garnet::UI::Theme.dark.color(:accent))
        entry = (view.frame || fail("Missing preview")).elements.find!(&.[1].==("play"))
        entry[0][Garnet::UI::Style].layout.border.should eq(1)
      end
      driver.refresh.find(test_id: "ui-reset:radius").size.should eq(1)
      {"focus" => 7, "selected" => 11, "disabled" => 0, "pressed" => 3}.each do |state, radius|
        click.call("state:#{state}")
        views.map { |view| paint.call(view).radius }.should eq([radius, radius])
      end
      click.call("test")
      views.map { |view| paint.call(view).radius }.should eq([12, 16])
      click.call("test")
      views.map { |view| paint.call(view).radius }.should eq([3, 3])
      click.call("state:normal")
      views.map { |view| paint.call(view).radius }.should eq([12, 16])
      doc.tree.should eq(data)
    end
  end

  it "traces competing rules and resets only the requested property in each scope" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","styles":{"pill":{"background":"primary","padding":"sm","radius":"md"}},
         "root":{"type":"button","id":"play","text":"Play","class":"pill",
           "style":{"width":180,"height":50,"radius":10},
           "sizes":{"desktop":{"radius":12,"padding":5},"phone":{"radius":16}},
           "states":{"hover":{"radius":20,"background":"accent"},"pressed":{"radius":4}}}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      source = ->(key : String) { driver.refresh.accessibility.find!(&.test_id.==("ui-source:#{key}")).label || fail("Missing label") }
      %w[section:Layout state:hover section:Inspect source:radius].each { |key| click.call(key) }
      source.call("radius").should eq("Radius · 20 · Hover")
      source.call("background").should eq("Background · accent · #34445a · Hover")
      driver.refresh.find(test_id: "ui-source-reset:class:radius").should be_empty
      revision = doc.revision
      click.call("source-reset:states:radius")
      source.call("radius").should eq("Radius · 12 · Desktop")
      doc.tree["root"]["states"]["hover"].as_h.keys.should eq(["background"])
      doc.tree["root"]["states"]["pressed"]["radius"].as_i.should eq(4)
      click.call("source-reset:style:radius")
      source.call("radius").should eq("Radius · 12 · Desktop")
      click.call("source-reset:sizes:radius")
      source.call("radius").should eq("Radius · md · 8 · Style · pill")
      doc.tree["root"]["sizes"]["desktop"].as_h.keys.should eq(["padding"])
      doc.tree["root"]["sizes"]["phone"]["radius"].as_i.should eq(16)
      doc.tree["root"]["style"]["width"].as_i.should eq(180)
      doc.tree["styles"].should eq(data["styles"])
      doc.revision.should eq(revision + 3)
      3.times { mode.history(true); mode.refresh }
      doc.tree.should eq(data)
      source.call("radius").should eq("Radius · 20 · Hover")
      ["ACCENT", "#34445a", "background"].each do |term|
        click.call("style-filter")
        driver.type(term)
        driver.press(:enter)
        mode.refresh
        driver.refresh.find(test_id: "ui-source:radius").should be_empty
        source.call("background").should contain("accent")
        click.call("clear-style-filter")
      end
      source.call("radius").should contain("Hover")
      click.call("lock:play")
      driver.refresh.accessibility.find!(&.test_id.==("ui-source-reset:states:radius")).enabled.should be_false
      doc.tree.should eq(data)
    end
  end

  it "shows component defaults behind a local instance property without editing the definition" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","components":{"badge":{"root":{"type":"button","id":"base","text":"Go",
          "style":{"radius":"lg","height":48},"states":{"hover":{"radius":18}}}}},
         "root":{"type":"instance","component":"badge","id":"play","style":{"radius":5}}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[section:Inspect source:radius source-reset:style:radius].each { |key| click.call(key) }
      driver.refresh.accessibility.find!(&.test_id.==("ui-source:radius")).label.should eq("Radius · lg · 12 · Component · badge")
      doc.tree["components"].should eq(data["components"])
      mode.history(true)
      mode.refresh
      doc.tree.should eq(data)
    end
  end

  it "creates a shared style, previews interaction states and detaches the resolved values" do
    design_screen do |driver, mode, doc|
      driver.click(test_id: "ui-add:button")
      mode.refresh
      %w[Appearance Layout Shared].each do |name|
        section = name == "Shared" ? "Shared style" : name
        driver.click(test_id: "ui-section:#{section}")
        mode.refresh
      end
      driver.click(test_id: "ui-make-style")
      mode.refresh
      doc.tree["styles"]["button"]["height"].as_i.should eq(40)
      driver.click(test_id: "ui-detach-style")
      mode.refresh
      doc.tree["root"]["children"][0]["style"]["height"].as_i.should eq(40)
      doc.apply_json([JSON.parse(%({"op":"update_node","id":"button","values":{"states":{"hover":{"radius":16}}}}))])
      mode.refresh
      driver.click(test_id: "ui-section:Appearance")
      mode.refresh
      driver.click(test_id: "ui-state:hover")
      mode.refresh
      frame = mode.canvas.frame || fail("No state preview")
      frame.elements.find!(&.[1].==("button"))[0][Garnet::UI::BoxStyle].radius.should eq(16)
      doc.tree["root"]["children"][0]["style"]["radius"].as_i.should eq(5)
    end
  end

  it "keeps formatted numeric captions linked independent of layer order and flags conflicts" do
    design_screen do |_driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","children":[
          {"type":"label","id":"readout","bind":"hp","format":"HP {}"},
          {"type":"slider","id":"health","bind":"hp","value":67,"maximum":100},
          {"type":"switch","id":"wrong","bind":"hp"}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      mode.canvas.issues.should contain({"wrong", "hp expects both number and boolean"})
      frame = mode.canvas.frame || fail("Missing preview")
      value = frame.elements.find!(&.[1].==("readout"))[0][Garnet::UI::LabelText].value
      value.should start_with("HP 67")
    end
  end

  it "reuses compatible fields, edits boolean samples and resolves a maximum declared later" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"screen","children":[
          {"type":"progress","id":"meter","bind":"hp","bind_divisor":"max","style":{"height":12}},
          {"type":"slider","id":"health","bind":"hp","maximum":100,"value":45},
          {"type":"slider","id":"capacity","bind":"max","maximum":100,"value":90},
          {"type":"switch","id":"selector","bind":"active","checked":true},
          {"type":"panel","id":"card","bind_selected":"active","style":{"height":16}},
          {"type":"label","id":"readout","text":"Health","format":"HP {}"}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      frame = mode.canvas.frame || fail("Missing preview")
      frame.elements.find!(&.[1].==("meter"))[0][Garnet::UI::Amount].value.should eq(0.5_f32)
      frame.elements.find!(&.[1].==("card"))[0][Garnet::UI::Checked].checked?.should be_true
      driver.click(test_id: "ui-node:readout")
      mode.refresh
      %w[Appearance Layout Content Bindings].each do |section|
        driver.click(test_id: "ui-section:#{section}")
        mode.refresh
      end
      driver.refresh.accessibility.any?(&.test_id.==("ui-use:bind:active")).should be_false
      driver.click(test_id: "ui-use:bind:hp")
      mode.refresh
      doc.tree["root"]["children"][5]["bind"].as_s.should eq("hp")
      driver.click(test_id: "ui-consumer:bind:health")
      mode.refresh
      mode.selected.should eq("health")
      driver.click(test_id: "ui-node:card")
      mode.refresh
      revision = doc.revision
      driver.click(test_id: "ui-data:bind_selected:Off")
      mode.refresh
      frame = mode.canvas.frame || fail("Missing sample")
      frame.elements.find!(&.[1].==("card"))[0][Garnet::UI::Checked].checked?.should be_false
      doc.revision.should eq(revision)
    end
  end

  it "traces screen routes and reports unreachable pages" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"stack","id":"menu","children":[
        {"type":"panel","id":"home","children":[{"type":"button","id":"go","navigate":"prefs"}]},
        {"type":"panel","id":"prefs"},{"type":"panel","id":"credits"}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      mode.canvas.routes.should eq([{"home", "go", "prefs"}])
      mode.canvas.issues.should contain({"credits", "No path from home"})
      driver.click(test_id: "ui-section:Layout")
      mode.refresh
      driver.click(test_id: "ui-section:Screen flow")
      mode.refresh
      driver.click(test_id: "ui-route:go")
      mode.refresh
      mode.selected.should eq("go")
    end
  end

  it "restores Workshop layer history at the original scroll position in a virtual list" do
    design_screen do |driver, mode, doc|
      data = doc.tree
      data["root"].as_h["children"] = JSON.parse(Array.new(100) { |index| {type: "label", text: "Item", id: "t#{index}"} }.to_json)
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      scroll = -> { driver.refresh.find(test_id: "ui-layer-list").first[Garnet::UI::Scroll].position }
      scroll.call.offset = 1120_f32
      driver.click(test_id: "ui-node:t40")
      mode.refresh
      driver.router.modifiers = Garnet::Input::Modifiers::Shift
      driver.click(test_id: "ui-node:t42")
      driver.router.modifiers = Garnet::Input::Modifiers::None
      mode.refresh
      driver.refresh
      driver.router.focused_id.should eq("ui-node:t42")
      driver.click(test_id: "ui-group-layers")
      mode.refresh
      scroll.call.offset = 0_f32
      mode.history(true)
      mode.refresh
      scroll.call.offset.should eq(1120_f32)
      mode.canvas.selected_layers.should eq(Set{"t40", "t41", "t42"})
      mode.history(false)
      mode.refresh
      scroll.call.offset.should eq(0_f32)
      mode.canvas.selected.should eq("group")
    end
  end

  it "limits mounted layer rows and retains other entities when editing a large screen" do
    design_screen do |driver, mode, doc|
      root = doc.tree
      root["root"].as_h["children"] = JSON.parse(Array.new(100) { |index| {type: "label", text: "Hello", id: "t#{index}"} }.to_json)
      doc.apply_json([JSON.parse({op: "replace_document", value: root}.to_json)])
      mode.refresh
      driver.click(test_id: "ui-node:t0")
      mode.refresh
      root["root"].as_h["children"] = JSON.parse(Array.new(500) { |index| {type: "label", text: "Hello", id: "t#{index}", style: {height: 22}} }.to_json)
      doc.apply_json([JSON.parse({op: "replace_document", value: root}.to_json)])
      mode.refresh
      driver.refresh.accessibility.count(&.test_id.try(&.starts_with?("ui-node:"))).should be < 25
      driver.click(test_id: "ui-node:t0")
      mode.refresh
      sibling = mode.canvas.frame.try(&.elements.find!(&.[1].==("t1"))[0]) || fail("Missing label")
      inverse = doc.apply_json([JSON.parse(%({"op":"update_node","id":"t0","values":{"text":"New"}}))])
      mode.refresh
      current = mode.canvas.frame || fail("Missing preview")
      current.elements.find!(&.[1].==("t1"))[0].same?(sibling).should be_true
      current.elements.find!(&.[1].==("t0"))[0][Garnet::UI::Caption].label.text.should eq("New")
      doc.apply_json([JSON.parse(%({"op":"set_style","id":"t0","values":{"padding":4,"height":36}}))])
      mode.refresh
      resized = mode.canvas.frame || fail("Missing preview after layout edit")
      resized.elements.find!(&.[1].==("t1"))[0].same?(sibling).should be_true
      resized.elements.find!(&.[1].==("t0"))[0][Garnet::UI::Style].layout.padding.should eq(4)
      doc.apply_json(inverse)
      doc.tree["root"]["children"][0]["text"].as_s.should eq("Hello")
      expect_raises(Garnet::SceneData::Error) { doc.apply_json([JSON.parse(%({"op":"set_style","id":"t0","values":{"widht":99}}))]) }
    end
  end
end

describe "Component property authoring" do
  it "exposes a source field, edits an instance and bakes resolved values on detach" do
    design_screen do |driver, mode, doc|
      %w[add:button section:Appearance section:Layout section:Content section:Component make-component edit-source expose expose:text].each do |key|
        driver.click(test_id: "ui-#{key}")
        mode.refresh
      end
      driver.click(test_id: "ui-field:expose-name")
      driver.type("title")
      driver.press(:enter)
      mode.refresh
      doc.tree["components"]["button"]["inputs"]["title"]["targets"][0]["field"].as_s.should eq("text")
      driver.click(test_id: "ui-leave-source")
      mode.refresh
      driver.click(test_id: "ui-node:button")
      mode.refresh
      driver.click(test_id: "ui-field:prop:title")
      driver.type("Resume")
      driver.press(:enter)
      mode.refresh
      doc.tree["root"]["children"][0]["props"]["title"].as_s.should eq("Resume")
      doc.tree["components"]["button"]["root"]["text"].as_s.should eq("Button")
      driver.click(test_id: "ui-reset:prop:title")
      mode.refresh
      doc.tree["root"]["children"][0]["props"]?.should be_nil
      mode.history(true)
      mode.refresh
      driver.click(test_id: "ui-detach")
      mode.refresh
      copy = doc.tree["root"]["children"][0]
      copy["type"].as_s.should eq("button")
      copy["text"].as_s.should eq("Resume")
      copy["props"]?.should be_nil
    end
  end
end

describe "Reusable UI content" do
  it "promotes a caption to a shared variant and can return to the base" do
    design_screen do |driver, mode, doc|
      %w[add:button section:Appearance section:Layout section:Content section:Component make-component].each do |key|
        driver.click(test_id: "ui-#{key}")
        mode.refresh
      end
      driver.click(test_id: "ui-field:override:button")
      driver.router.text_command(:select_all)
      driver.type("Options")
      driver.press(:enter)
      mode.refresh
      driver.click(test_id: "ui-field:new-variant")
      driver.type("settings")
      driver.press(:enter)
      mode.refresh
      doc.tree["components"]["button"]["variants"]["settings"]["button"]["text"].as_s.should eq("Options")
      doc.tree["root"]["children"][0]["overrides"]?.should be_nil
      driver.click(test_id: "ui-variant-base")
      mode.refresh
      doc.tree["root"]["children"][0]["variant"]?.should be_nil
      driver.click(test_id: "ui-variant:settings")
      mode.refresh
      doc.tree["root"]["children"][0]["variant"].as_s.should eq("settings")
    end
  end

  it "fills and restores a named content slot without editing the component" do
    design_screen do |driver, mode, doc|
      %w[add:button copy node:screen group:Layout add:panel section:Appearance section:Layout section:Component make-component edit-source content-slot leave-source node:panel fill:panel].each do |key|
        driver.click(test_id: "ui-#{key}")
        mode.refresh
      end
      doc.tree["root"]["children"][1]["slots"]["panel"][0]["type"].as_s.should eq("button")
      doc.tree["components"]["panel"]["root"]["children"].as_a.should be_empty
      driver.click(test_id: "ui-restore:panel")
      mode.refresh
      doc.tree["root"]["children"][1]["slots"]?.should be_nil
    end
  end
end

describe "Resolved preview content" do
  it "expands nested captions and sample text without changing source or binding keys" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","components":{"member":{"root":{"id":"base","type":"column","children":[
          {"id":"title","type":"label","text":"Member"},{"id":"name","type":"label","bind":"member.name","text":"Hero"}]}}},
         "root":{"id":"screen","type":"column","children":[
          {"type":"instance","id":"card","component":"member","overrides":{"title":{"text":"Nerea"}}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      driver.click(test_id: "ui-review")
      mode.refresh
      driver.click(test_id: "ui-expand")
      mode.refresh
      frame = mode.canvas.frame || fail("preview missing")
      frame.elements.find!(&.[1].==("card/title"))[0][Garnet::UI::Caption].label.text.should eq(Garnet::Localization.pseudo("Nerea"))
      frame.elements.find!(&.[1].==("card/name"))[0][Garnet::UI::Caption].label.text.should eq(Garnet::Localization.pseudo("Hero"))
      mode.canvas.preview_data.try(&.kinds["member.name"]?).should eq("text")
      doc.tree.should eq(data)
    end
  end
end

describe "Project UI contracts" do
  it "filters the model and lets designers pick a previously unused compatible field" do
    fields = (1..25).to_h { |i| {"item.#{i}", "text"} }
    fields["item.25.selected"] = "boolean"
    Garnet::UI::Declarative::ModelSchema.register("review.items", fields)
    design_screen do |driver, mode, doc|
      data = JSON.parse(%({"schema":"garnet-ui-v1","model":"review.items","root":{"id":"screen","type":"label","text":"Name"}}))
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      %w[Appearance Layout Content Bindings].each do |section|
        driver.click(test_id: "ui-section:#{section}")
        mode.refresh
      end
      driver.click(test_id: "ui-filter-bindings")
      driver.type("ITEM.25")
      driver.press(:enter)
      mode.refresh
      names = driver.refresh.accessibility.map(&.test_id)
      names.should_not contain("ui-use:bind:item.1")
      names.should_not contain("ui-use:bind:item.25.selected")
      driver.click(test_id: "ui-use:bind:item.25")
      mode.refresh
      doc.tree["root"]["bind"].as_s.should eq("item.25")
      doc.validate
    end
  end

  it "keeps invalid bindings inspectable, reports them to agents and prevents a bad save" do
    Garnet::UI::Declarative::ModelSchema.register("review.battle", {"nerea.hp" => "number", "bram.hp" => "number"}, ["Strike"])
    design_screen do |_, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","model":"review.battle","root":{"id":"screen","type":"column","children":[
          {"type":"progress","id":"hp","bind":"nerea.hpp","style":{"height":24,"width":180}},
          {"type":"button","id":"attack","action":"Stirke","text":"Go"}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      mode.canvas.frame.should_not be_nil
      mode.canvas.issues.any? { |id, message| id == "hp" && message.includes?("nerea.hpp") }.should be_true
      mode.canvas.preview_data.try(&.kinds["nerea.hpp"]?).should be_nil
      mode.canvas.preview_data.try(&.kinds["bram.hp"]?).should eq("number")
      doc.metadata["binding_issues"].as_a.size.should eq(2)
      expect_raises(Garnet::SceneData::Error, /nerea.hpp/) { doc.validate }
      session = mode.context.session || fail("Missing session")
      file = session.document(mode.active_reference || fail("Missing document"))
      mode.save
      file.dirty?.should be_true
      doc.apply_json([JSON.parse(%({"op":"update_node","id":"hp","values":{"bind":"nerea.hp"}})),
                      JSON.parse(%({"op":"update_node","id":"attack","values":{"action":"Strike"}}))])
      doc.validate
      mode.save
      file.dirty?.should be_false
    end
  end

  it "lets a designer find binding errors beyond the first fifty results" do
    Garnet::UI::Declarative::ModelSchema.register("review.pages", {"ready" => "boolean"})
    design_screen do |driver, mode, doc|
      children = Array.new(55) { |i| {type: "panel", id: "slot#{i}", bind_visible: "missing#{i}", style: {height: 6}} }
      data = {schema: "garnet-ui-v1", model: "review.pages", root: {type: "column", id: "screen", children: children}}
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      %w[show-issues issues-next issues-next].each do |key|
        driver.click(test_id: "ui-#{key}")
        mode.refresh
      end
      driver.refresh.accessibility.any?(&.test_id.try(&.starts_with?("ui-issue:Desktop:slot54:"))).should be_true
    end
  end

  it "surfaces phone-only issues and selects the offending layer from a comparison" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"column","children":[
          {"id":"tiny","type":"button","text":"OK","style":{"width":40,"height":36}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      %w[review compare issues].each do |key|
        driver.click(test_id: "ui-#{key}")
        mode.refresh
      end
      mode.canvas.issues.should be_empty
      driver.click(test_id: "ui-issue:Phone:tiny:Touch target under 44 units")
      mode.refresh
      mode.selected.should eq("tiny")
    end
  end

  it "compares two model scenarios without changing the source, including expanded samples" do
    Garnet::UI::Declarative::ModelSchema.register("review.names", {"name" => "text"},
      scenarios: {"Party" => {"name" => "Nerea"}, "Solo" => {"name" => "Koa"}})
    design_screen do |driver, mode, doc|
      data = JSON.parse(%({"schema":"garnet-ui-v1","model":"review.names","root":{"type":"label","id":"screen","text":"Name","bind":"name"}}))
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      %w[review compare scenario scenario compare-scenario expand].each do |key|
        driver.click(test_id: "ui-#{key}")
        mode.refresh
      end
      first = mode.canvas.frame || fail("No main preview")
      second = mode.comparison.frame || fail("No second preview")
      first.elements.find!(&.[1].==("screen"))[0][Garnet::UI::Caption].label.text.should eq(Garnet::Localization.pseudo("Koa"))
      second.elements.find!(&.[1].==("screen"))[0][Garnet::UI::Caption].label.text.should eq(Garnet::Localization.pseudo("Nerea"))
      doc.tree.should eq(data)
    end
  end
end

describe "UI Builder collections" do
  it "keeps the row binding context while editing a reusable tile" do
    item = Garnet::UI::Declarative::Item.new("lamp", {"name" => "Lantern"})
    schema = Garnet::UI::Declarative::CollectionSchema.new({"name" => "text"}, [item])
    Garnet::UI::Declarative::ModelSchema.register("review.linked", {} of String => String, collections: {"cargo" => schema})
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","model":"review.linked","components":{"part":{"root":{"id":"tile","type":"label","bind":"item.name"}}},
         "root":{"type":"collection","id":"screen","bind":"cargo","children":[{"type":"instance","id":"cell","component":"part"}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      %w[node:cell section:Appearance section:Layout section:Component edit-source].each do |key|
        driver.click(test_id: "ui-#{key}")
        mode.refresh
      end
      mode.canvas.preview_data.try(&.item_fields["tile"]["item.name"]).should eq("text")
      mode.canvas.frame.try(&.find(label: "Lantern", role: :text).size).should eq(1)
      doc.tree.should eq(data)
    end
  end

  it "authors a responsive inventory grid across four preview sizes and restores fixed columns" do
    rows = Array.new(12) { |i| Garnet::UI::Declarative::Item.new("i#{i}", {"name" => "Item #{i}"}) }
    bag = Garnet::UI::Declarative::CollectionSchema.new({"name" => "text"}, rows)
    Garnet::UI::Declarative::ModelSchema.register("review.grid", {} of String => String, collections: {"cargo" => bag})
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","model":"review.grid","root":{"id":"screen","type":"column","style":{"width":"100%","height":"100%"},"children":[
          {"id":"gear","type":"collection","bind":"cargo","columns":6,"style":{"height":230,"width":"100%"},
           "children":[{"id":"cell","type":"label","bind":"item.name","style":{"grow":1,"font_size":16}}]}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      click.call("node:gear")
      driver.click(test_id: "ui-field:min_cell_width")
      driver.type("200")
      driver.press(:enter)
      mode.refresh
      doc.tree["root"]["children"][0]["min_cell_width"].as_f.should eq(200)
      %w[review all-devices].each { |key| click.call(key) }
      counts = -> {
        mode.preview_views.map do |_, canvas|
          frame = canvas.frame || fail("Missing preview")
          cells = frame.accessibility.select(&.test_id.try(&.starts_with?("gear.i")))
          cells.count(&.bounds.y.==(cells.first.bounds.y))
        end
      }
      counts.call.should eq([4, 1, 5, 6])
      phone = mode.preview_views[1][1]
      phone.frame.try(&.accessibility.find!(&.test_id.==("gear.i5")).bounds.height).should eq(10)
      phone.issues.should_not contain({"cell", "Text may overflow"})
      driver.refresh.find(label: "1 × 390.0 pt").size.should eq(1)
      mode.history(true)
      mode.refresh
      counts.call.should eq([6, 6, 6, 6])
      doc.tree.should eq(data)
    end
  end

  it "creates a grid, exposes record fields only within the template and previews stress and empty states" do
    row = Garnet::UI::Declarative::Item.new("rope", {"name" => "Rope", "quantity" => "12"})
    bag = Garnet::UI::Declarative::CollectionSchema.new({"name" => "text", "quantity" => "number"}, [row])
    Garnet::UI::Declarative::ModelSchema.register("review.inventory", {} of String => String, collections: {"cargo" => bag})
    design_screen do |driver, mode, doc|
      doc.apply_json([JSON.parse({op: "set_model", value: "review.inventory"}.to_json)])
      mode.refresh
      %w[group:Content add:collection].each do |key|
        driver.click(test_id: "ui-#{key}")
        mode.refresh
      end
      doc.tree["root"]["children"][0]["bind"].as_s.should eq("cargo")
      driver.click(test_id: "ui-field:columns")
      driver.router.text_command(:select_all)
      driver.type("2")
      driver.press(:enter)
      mode.refresh
      data = doc.tree
      data["root"]["children"][0]["columns"].as_i.should eq(2)
      driver.click(test_id: "ui-collection:cargo:1,000")
      mode.refresh
      preview = mode.canvas.preview_data || fail("missing model")
      preview.model.collections["cargo"].items.size.should eq(1000)
      preview.item_fields["item_title"]["item.quantity"].should eq("number")
      preview.item_fields.has_key?("screen").should be_false
      driver.click(test_id: "ui-collection:cargo:Empty")
      mode.refresh
      mode.canvas.frame.try(&.find(label: "No items").size).should eq(1)
      doc.tree.should eq(data)
      doc.validate
    end
  end
end

describe Garnet::Editor::WidgetTimeline do
  it "round trips weighted keys and retains the source on failed operations" do
    motion = JSON.parse(%({"tracks":{"rotation":[{"time":0,"value":12,"tangent_mode":"free","out_weight":0.2,"out_slope":8},{"time":0.5,"value":0}]}}))
    mirror = Garnet::Editor::WidgetTimeline.project(Garnet::UI::MotionClip.new(motion))
    change = Garnet::UI::Timeline::Operation.parse(JSON.parse(%({"op":"set_item","id":"rotation:1","changes":{"time":0.7}})))
    result = Garnet::Editor::WidgetTimeline.change(mirror, [change])
    result["rotation"][0]["out_weight"].as_f.should eq(0.2)
    result["rotation"][0]["out_slope"].as_f.should eq(8)
    result["rotation"][1]["time"].as_f.should eq(0.7)
    mirror.curve("rotation").keys.last.time.should eq(0.5)
    bad = Garnet::UI::Timeline::Operation.parse(JSON.parse(%({"op":"remove_item","id":"missing"})))
    expect_raises(Garnet::UI::Timeline::Error) { Garnet::Editor::WidgetTimeline.change(mirror, [bad]) }
    mirror.curve("rotation").size.should eq(2)
  end

  it "creates a clip, scrubs and switches views without losing undo or persisting the pose" do
    builder_project do |ws, session, mode|
      driver = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 820_f32)
      driver.click(test_id: "ui-new")
      deadline = Time.instant + 8.seconds
      until mode.active_reference || Time.instant > deadline
        ws.frame(1280_f32, 820_f32)
        sleep 10.milliseconds
      end
      ref = mode.active_reference || fail("Screen did not import")
      doc = session.document(ref).document
      driver.click(test_id: "ui-motion")
      mode.refresh
      driver.click(test_id: "ui-motion:Rise")
      mode.refresh
      driver.refresh.find(test_id: "timeline").size.should eq(1)
      clip = doc.tree["root"]["motion"]
      clip["tracks"]["y"].as_a.size.should eq(2)
      id = doc.tree["root"]["id"].as_s
      driver.click(test_id: "timeline-ruler")
      mode.refresh
      mode.canvas.pose(id, 0.125)
      player = (mode.canvas.frame || fail("No motion preview")).elements.find!(&.[1].==(id))[0][Garnet::UI::Motion].player
      player.opacity.should be_close(0.5, 0.01)
      driver.click(test_id: "timeline-track-opacity-mute")
      player.opacity.should eq(1.0)
      doc.tree["root"]["motion"].should eq(clip)
      driver.click(test_id: "timeline-track-opacity-mute")
      driver.click(test_id: "ui-motion-curves")
      mode.refresh
      driver.refresh.find(test_id: "curve-editor").size.should eq(1)
      driver.click(test_id: "ui-motion-key:rotation")
      mode.refresh
      doc.tree["root"]["motion"]["tracks"]["rotation"].as_a.size.should eq(2)
      driver.click(test_id: "ui-reset:key-value")
      mode.refresh
      doc.tree["root"]["motion"]["tracks"]["rotation"][0]["value"].as_f.should eq(0.0)
      mode.history(true)
      mode.history(true)
      mode.refresh
      doc.tree["root"]["motion"].should eq(clip)
      driver.click(test_id: "ui-motion-remove")
      mode.refresh
      doc.tree["root"]["motion"]?.should be_nil
      mode.history(true)
      mode.save
      JSON.parse(File.read(session.document(ref).path))["root"]["motion"].should eq(clip)
    end
  end
end

describe Garnet::Editor::UIFlow do
  it "routes a pointer wire, follows hidden pages, and starts Test at the authored entry" do
    design_screen do |driver, mode, _|
      driver.click(test_id: "ui-flow")
      mode.refresh
      driver.click(test_id: "ui-flow-menu")
      mode.refresh
      graph = mode.flow_editor || fail("Missing graph")
      mode.canvas.routes.should contain({"home", "open_settings", "settings"})
      driver.refresh
      mode.refresh
      driver.click(test_id: "ui-flow-fit")
      driver.refresh
      nodes = driver.refresh.accessibility
      from = nodes.find!(&.test_id.==("graph-port:p0:b0")).bounds
      to = nodes.find!(&.test_id.==("graph-port:p2:in")).bounds
      driver.router.move(from.x + from.width/2, from.y + from.height/2)
      driver.router.down
      driver.router.move(to.x + to.width/2, to.y + to.height/2)
      driver.router.up
      mode.refresh
      mode.canvas.routes.should contain({"home", "open_settings", "dialog"})
      mode.history(true)
      mode.refresh
      mode.canvas.routes.should contain({"home", "open_settings", "settings"})
      (graph.on_activate || fail("Missing callback")).call("p1")
      mode.refresh
      mode.selected.should eq("settings")
      (mode.canvas.frame || fail("Missing frame")).elements.map(&.[1]).should contain("sound")
      driver.click(test_id: "ui-test")
      mode.refresh
      mode.canvas.testing?.should be_true
      (mode.canvas.frame || fail("Missing frame")).elements.map(&.[1]).should contain("open_settings")
      (mode.canvas.frame || fail("Missing frame")).elements.map(&.[1]).should_not contain("sound")
      mode.canvas.handle_key(Garnet::UI::KeyStroke.new(:enter))
      (mode.canvas.frame || fail("Missing frame")).elements.map(&.[1]).should contain("sound")
      mode.canvas.handle_key(Garnet::UI::KeyStroke.new(:escape))
      mode.canvas.testing?.should be_true
      (mode.canvas.frame || fail("Missing frame")).elements.map(&.[1]).should contain("open_settings")
      driver.click(test_id: "ui-test")
      mode.refresh
      (mode.canvas.frame || fail("Missing frame")).elements.map(&.[1]).should contain("sound")
    end
  end

  it "keeps page geometry, entry changes and disconnects undoable in the UI document" do
    design_screen do |driver, mode, doc|
      driver.click(test_id: "ui-flow")
      mode.refresh
      driver.click(test_id: "ui-flow-menu")
      mode.refresh
      graph = mode.flow_editor || fail("Missing graph")
      graph.emit([Garnet::UIGraph::MoveNodes.new(["p0", "p1"], 32.0, 25.0)] of Garnet::UIGraph::Operation)
      mode.refresh
      graph.graph.node("p0").x.should eq(32)
      graph.graph.node("p1").x.should eq(332)
      driver.click(test_id: "ui-flow-arrange")
      mode.refresh
      graph.graph.node("p0").x.should eq(0)
      graph.selection.replace(["p1"])
      mode.refresh
      driver.click(test_id: "ui-flow-start")
      mode.refresh
      (Garnet::Editor::UIDocument.find(doc.tree["root"], "menu") || fail("Missing menu"))["start"].should eq("settings")
      graph.emit([Garnet::UIGraph::Disconnect.new(from: Garnet::UIGraph::PortRef.new("p0", "b0"))] of Garnet::UIGraph::Operation)
      mode.refresh
      mode.canvas.routes.should_not contain({"home", "open_settings", "settings"})
      driver.click(test_id: "ui-flow-dialog")
      mode.refresh
      graph.graph.node?("p3").should_not be_nil
      before = doc.revision
      graph.emit([Garnet::UIGraph::Connect.new(Garnet::UIGraph::PortRef.new("p2", "b0"), Garnet::UIGraph::PortRef.new("p3", "in"))] of Garnet::UIGraph::Operation)
      doc.revision.should eq(before)
    end
  end
end

describe Garnet::Editor::UIDocument do
  it "repairs routes and focus on rename or delete and validates scoped destinations on save" do
    doc = Garnet::Editor::UIDocument.new("ui", JSON.parse(<<-JSON))
      {"schema":"garnet-ui-v1","root":{"type":"stack","id":"menu","start":"prefs","children":[
        {"type":"column","id":"home","children":[{"type":"button","id":"go","navigate":"prefs","focus":{"down":"prefs"}}]},
        {"type":"column","id":"prefs","children":[{"type":"button","id":"close","navigate":"back"}]},
        {"type":"column","id":"prompt","modal":true}]}}
      JSON
    doc.apply_json([JSON.parse({op: "update_node", id: "prefs", values: {id: "settings"}}.to_json)])
    doc.validate
    root = doc.tree["root"]
    root["start"].should eq("settings")
    root["children"][0]["children"][0]["navigate"].should eq("settings")
    root["children"][0]["children"][0]["focus"]["down"].should eq("settings")
    doc.apply_json([JSON.parse({op: "remove_node", id: "settings"}.to_json)])
    doc.validate
    doc.tree["root"]["start"].should eq("home")
    doc.tree["root"]["children"][0]["children"][0]["navigate"]?.should be_nil
    doc.undo
    doc.tree["root"].should eq(root)
    doc.apply_json([JSON.parse({op: "update_node", id: "go", values: {navigate: "missing"}}.to_json)])
    expect_raises(Garnet::SceneData::Error, /Unknown destination/) { doc.validate }
    doc.undo
    doc.apply_json([JSON.parse({op: "update_node", id: "menu", values: {start: "prompt"}}.to_json)])
    expect_raises(Garnet::SceneData::Error, /non-modal/) { doc.validate }
  end
end

describe Garnet::Editor::UIFlow do
  it "scopes ports to the nearest stack even with punctuation in page names" do
    root = JSON.parse(<<-JSON)
      {"type":"stack","id":"outer","children":[
        {"type":"column","id":"main menu","children":[
          {"type":"button","id":"outside","navigate":"other.page"},
          {"type":"stack","id":"inner","children":[
            {"type":"column","id":"list","children":[{"type":"button","id":"inside","navigate":"detail"}]},
            {"type":"column","id":"detail"}]}]},
        {"type":"column","id":"other.page"}]}
      JSON
    flow = Garnet::Editor::UIFlow.new(root)
    flow.sources.values.should eq(["outside"])
    flow.graph.edges.first.to.node.should eq("p1")
    Garnet::Editor::UIFlow.new(root["children"][0]["children"][1]).sources.values.should eq(["inside"])
    doc = Garnet::Editor::UIDocument.new("ui", JSON.parse({schema: "garnet-ui-v1", root: root}.to_json))
    doc.validate
    doc.apply_json([JSON.parse({op: "update_node", id: "inside", values: {navigate: "other.page"}}.to_json)])
    expect_raises(Garnet::SceneData::Error, /Unknown destination/) { doc.validate }
  end
end

private def click_preview_widget(driver, mode, id)
  canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
  frame = mode.canvas.frame || fail("Missing frame")
  box = frame.elements.find!(&.[1].==(id))[3]
  scale = {(canvas.width - 32)/frame.width, (canvas.height - 32)/frame.height}.min
  driver.pointer_click(canvas.x + canvas.width/2 + (box.x + box.width/2 - frame.width/2) * scale,
    canvas.y + canvas.height/2 + (box.y + box.height/2 - frame.height/2) * scale)
  mode.refresh
end

describe "Workshop layer reveal" do
  it "opens only the selected branch and clears only a filter that hides the target" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"type":"column","id":"screen","children":[
          {"type":"panel","id":"other","children":[{"type":"label","id":"sibling","text":"Hidden"}]},
          {"type":"panel","id":"group","children":[{"type":"panel","id":"body","children":[
            {"type":"button","id":"actions/map","text":"Map","style":{"width":100,"height":44}}]}]}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      revision = doc.revision
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[fold:other fold:body fold:group].each { |key| click.call(key) }
      driver.refresh.find(test_id: "ui-node:actions/map").should be_empty
      click_preview_widget(driver, mode, "actions/map")
      mode.selected.should eq("actions/map")
      driver.refresh.find(test_id: "ui-node:actions/map").size.should eq(1)
      driver.refresh.find(test_id: "ui-node:sibling").should be_empty
      click.call("filter-layers")
      driver.type("button")
      driver.press(:enter)
      mode.refresh
      click_preview_widget(driver, mode, "actions/map")
      driver.refresh.find(test_id: "ui-node:screen").should be_empty
      click_preview_widget(driver, mode, "sibling")
      driver.refresh.find(test_id: "ui-node:sibling").size.should eq(1)
      driver.refresh.find(test_id: "ui-node:screen").size.should eq(1)
      doc.revision.should eq(revision)
    end
  end

  it "reveals the right nested instance and opens its component layer without detaching" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","components":{
          "icon":{"root":{"type":"panel","id":"face","children":[{"type":"button","id":"label","text":"Set sail","style":{"width":120,"height":44}}]}},
          "card":{"root":{"type":"panel","id":"tile","children":[{"type":"instance","id":"icon","component":"icon"}]}}},
         "root":{"type":"column","id":"screen","children":[
          {"type":"panel","id":"group","children":[{"type":"instance","id":"crew","component":"card"}]},
          {"type":"instance","id":"crew/main","component":"card"}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      revision = doc.revision
      driver.click(test_id: "ui-fold:group")
      mode.refresh
      driver.click(test_id: "ui-lock:group")
      mode.refresh
      click_preview_widget(driver, mode, "crew/main/icon/label")
      mode.selected.should eq("crew/main")
      driver.click(test_id: "ui-reveal-source")
      mode.refresh
      mode.selected.should eq("label")
      driver.refresh.find(test_id: "ui-node:label").size.should eq(1)
      driver.click(test_id: "ui-leave-source")
      mode.refresh
      mode.selected.should eq("crew/main")
      driver.refresh.find(test_id: "ui-node:crew").should be_empty
      driver.refresh.accessibility.find!(&.test_id.==("ui-eye:group")).enabled.should be_false
      doc.revision.should eq(revision)
    end
  end

  it "follows linked layers into their library only when the original still exists" do
    builder_project do |ws, session, mode|
      source = create_component_screen(ws, mode, "library")
      library = session.document(source)
      screen = library.document.tree
      screen.as_h["components"] = JSON.parse(%({"card":{"root":{"type":"panel","id":"face","children":[{"type":"button","id":"caption","text":"Cargo","style":{"width":100,"height":44}}]}}}))
      library.document.apply_json([JSON.parse({op: "replace_document", value: screen}.to_json)])
      library.save
      target = create_component_screen(ws, mode, "menu")
      doc = session.document(target).document
      data = doc.tree
      Garnet::Editor::UIComponentLinks.new(data).pull(source, screen, "card")
      data["root"].as_h["children"] = JSON.parse(%([{"type":"instance","id":"card1","component":"card"}]))
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      revision = doc.revision
      mode.refresh
      driver = Garnet::UI::TestDriver.new(mode.view, 1420_f32, 980_f32)
      click_preview_widget(driver, mode, "card1/caption")
      original = session.document(source).document
      changed = original.tree
      changed["components"]["card"]["root"]["children"][0].as_h["id"] = JSON::Any.new("newCaption")
      original.apply_json([JSON.parse({op: "replace_document", value: changed}.to_json)])
      driver.click(test_id: "ui-reveal-source")
      mode.refresh
      mode.active_reference.should eq(target)
      mode.selected.should eq("card1")
      original.undo
      driver.click(test_id: "ui-reveal-source")
      mode.refresh
      mode.active_reference.should eq(source)
      mode.selected.should eq("caption")
      doc.revision.should eq(revision)
    end
  end

  it "resolves overlapping instance prefixes from the expansion and respects replaced slots" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","components":{
          "card":{"root":{"type":"panel","id":"cardRoot","children":[{"type":"button","id":"main/title","text":"Mine","style":{"width":120,"height":44}}]}},
          "slot":{"root":{"type":"panel","id":"slotRoot","slot":true,"children":[{"type":"button","id":"caption","text":"Default"}]}}},
         "root":{"type":"column","id":"screen","children":[
          {"type":"instance","id":"crew","component":"card"},
          {"type":"instance","id":"crew/main","component":"slot","slots":{"slotRoot":[
            {"type":"button","id":"caption","text":"Override","style":{"width":110,"height":44}}]}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click_preview_widget(driver, mode, "crew/main/title")
      mode.selected.should eq("crew")
      driver.refresh.find(test_id: "ui-reveal-source").size.should eq(1)
      click_preview_widget(driver, mode, "crew/main/caption")
      mode.selected.should eq("crew/main")
      driver.refresh.find(test_id: "ui-reveal-source").should be_empty
    end
  end

  it "scrolls the hierarchy panel when a short non-virtual tree is below the palette" do
    design_screen do |_, mode, doc|
      data = doc.tree
      children = Array.new(17) { |i| {type: "button", id: "b#{i}", text: "Item", style: {absolute: true, width: 100, height: 44}} }
      data["root"].as_h["children"] = JSON.parse(children.to_json)
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      driver = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 580_f32)
      driver.refresh.find(test_id: "ui-node:b16").should be_empty
      click_preview_widget(driver, mode, "b16")
      driver.refresh
      mode.refresh
      row = driver.refresh.accessibility.find!(&.test_id.==("ui-node:b16"))
      row.bounds.height.should eq(26)
    end
  end

  it "scrolls a distant selection into view once and lets the designer scroll away" do
    design_screen do |driver, mode, doc|
      data = doc.tree
      children = Array.new(150) { |i| {type: "button", id: "item#{i}", text: "Item", style: {absolute: true, x: i == 140 ? 250 : 0, width: 100, height: 44}} }
      data["root"].as_h["children"] = JSON.parse(children.to_json)
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      revision = doc.revision
      visible = -> { driver.refresh.find(test_id: "ui-node:item140").size == 1 }
      visible.call.should be_false
      click_preview_widget(driver, mode, "item140")
      driver.refresh
      mode.refresh
      visible.call.should be_true
      mode.selected.should eq("item140")
      list = driver.refresh.find(test_id: "ui-layer-list").first
      list[Garnet::UI::Scroll].position.offset = 0_f32
      mode.refresh
      visible.call.should be_false
      ref = mode.active_reference || fail("Missing screen")
      mode.reveal_reference([ref, "item140"]).should be_true
      mode.refresh
      driver.refresh
      mode.refresh
      visible.call.should be_true
      doc.revision.should eq(revision)
    end
  end
end

private def preview_trade_menu(mode, doc, first)
  children = %w[buy sell].map { |id| {type: "button", id: id, text: id, action: id, initial_focus: first == id, style: {width: 160, height: 48}} }
  root = {type: "column", id: "menu", children: children}
  doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
  mode.refresh
end

private def preview_pad(workspace, driver, button : Garnet::Input::GamepadButton?)
  buttons = button ? 1_u16 << button.value : 0_u16
  workspace.poll_ui_gamepads(driver.router, focused: true) do |pads|
    pads.poll({0 => Garnet::Input::GamepadSample.reading(0, 0, buttons: buttons)})
  end
end

describe "Workshop focus map" do
  it "finds a bypassed control, skips disabled controls and clears issues on repair or dismissal" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","children":[
          {"type":"button","id":"top","text":"First","initial_focus":true,"focus":{"down":"last"},"style":{"width":160,"height":48}},
          {"type":"button","id":"middle","text":"Second","style":{"width":160,"height":48}},
          {"type":"button","id":"last","text":"Last","focus":{"up":"top"},"style":{"width":160,"height":48}},
          {"type":"button","id":"off","text":"Skip","style":{"width":160,"height":48,"enabled":false}}]}
        JSON
      mount = -> {
        doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
        mode.refresh
      }
      mount.call
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      routes = -> { mode.canvas.issues.select(&.[1].starts_with?("No D-pad route")) }
      click.call("review")
      routes.call.should be_empty
      click.call("focus-map")
      routes.call.should eq([{"middle", "No D-pad route from top"}])
      click.call("all-devices")
      click.call("issues")
      click.call("issue:Phone:middle:No D-pad route from top")
      mode.selected.should eq("middle")
      click.call("all-devices")
      click.call("focus-map")
      routes.call.should be_empty
      click.call("focus-map")
      click.call("test")
      warning = "ui-issue:Desktop:middle:No D-pad route from top"
      driver.refresh.accessibility.any?(&.test_id.==(warning)).should be_true
      driver.press(:tab).should be_true
      mode.refresh
      routes.call.should be_empty
      driver.refresh.accessibility.any?(&.test_id.==(warning)).should be_false
      click.call("test")
      root["children"][0].as_h.delete("focus")
      mount.call
      routes.call.should be_empty
    end
  end
end

private class WorkshopPressQueue
  def initialize(@pending = true)
  end

  def dispatch_accessibility : Bool
    @pending.tap { @pending = false }
  end
end

describe "Workshop controller navigation" do
  it "wakes an idle editor for a native accessibility press even outside controller Test mode" do
    design_screen do |driver, _, _, workspace|
      input = WorkshopPressQueue.new
      workspace.poll_ui_devices(input, driver.router, focused: true) { fail("Polled in Edit") }.should be_true
      workspace.poll_ui_devices(input, driver.router, focused: true) { fail("Polled in Edit") }.should be_false
    end
  end

  it "switches between a controller and keyboard in a modal, restores focus and replays the route" do
    design_screen do |driver, mode, doc, workspace|
      root = JSON.parse(<<-JSON)
        {"type":"stack","id":"menu","start":"home","children":[
          {"type":"column","id":"home","children":[
            {"type":"button","id":"open","text":"Open","navigate":"prompt","style":{"width":160,"height":48}}]},
          {"type":"column","id":"prompt","modal":true,"style":{"width":200,"height":200},"children":[
            {"type":"button","id":"first","text":"First","style":{"width":160,"height":48}},
            {"type":"button","id":"disabled","text":"Skip","style":{"width":160,"height":48,"enabled":false}},
            {"type":"button","id":"last","text":"Last","style":{"width":160,"height":48}}]}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      driver.refresh
      pad = ->(button : Garnet::Input::GamepadButton) {
        preview_pad(workspace, driver, nil)
        preview_pad(workspace, driver, button).should be_true
        mode.refresh
      }
      pad.call(Garnet::Input::GamepadButton::A)
      pad.call(Garnet::Input::GamepadButton::DpadDown)
      driver.press(:up).should be_true
      mode.refresh
      pad.call(Garnet::Input::GamepadButton::B)
      trace = mode.canvas.trace || fail("No trace")
      trace.failure.should be_nil
      run = trace.recording || fail("No recording")
      run.steps.map(&.selector).should eq(%w[open last first open])
      run.steps.map(&.key).should eq(["Pad A", "D-pad Down", "Up", "Pad B"])
      run.steps.last.pages["menu"].should eq("home")
      run.version.should eq(6)
      invalid = JSON.parse(run.to_json)
      invalid.as_h["version"] = JSON::Any.new(5_i64)
      expect_raises(ArgumentError, /keyboard/) { run.load(invalid.to_json) }
      %w[trace-save trace-replay].each { |key| click.call(key) }
      workspace.poll_ui_gamepads(driver.router, focused: true) { fail("Polled during replay") }.should be_false
      6.times { mode.refresh }
      trace = mode.canvas.trace || fail("Missing replay")
      trace.failure.should be_nil
      trace.passed?.should be_true
      frame = mode.canvas.frame || fail("Missing frame")
      Garnet::Editor::UIPlaythrough.focused(frame).try(&.entity[Garnet::Name].value).should eq("open")
    end
  end

  it "ignores controller presses held across activation or focus loss and stops polling outside Test" do
    design_screen do |driver, mode, doc, workspace|
      preview_trade_menu(mode, doc, "buy")
      workspace.poll_ui_gamepads(driver.router, focused: true) { fail("Polled in Edit") }.should be_false
      driver.click(test_id: "ui-test")
      mode.refresh
      driver.refresh
      preview_pad(workspace, driver, Garnet::Input::GamepadButton::A).should be_false
      preview_pad(workspace, driver, nil)
      preview_pad(workspace, driver, Garnet::Input::GamepadButton::DpadDown).should be_true
      workspace.poll_ui_gamepads(driver.router, focused: false) { fail("Polled while blurred") }.should be_false
      preview_pad(workspace, driver, Garnet::Input::GamepadButton::A).should be_false
      mode.canvas.action.should be_nil
      preview_pad(workspace, driver, nil)
      preview_pad(workspace, driver, Garnet::Input::GamepadButton::A).should be_true
      preview_pad(workspace, driver, Garnet::Input::GamepadButton::A).should be_false
      mode.canvas.action.should eq("sell")
      driver.click(test_id: "ui-trace")
      mode.refresh
      driver.refresh
      workspace.poll_ui_gamepads(driver.router, focused: true) { fail("Polled outside canvas") }.should be_false
    end
  end

  it "gives the Test canvas keyboard and controller focus without a pointer click on the game UI" do
    design_screen do |driver, mode, doc|
      preview_trade_menu(mode, doc, "buy")
      driver.click(test_id: "ui-test")
      mode.refresh
      driver.refresh
      driver.router.key_focused?.should be_true
      driver.press(:down).should be_true
      driver.press(:enter).should be_true
      mode.canvas.action.should eq("sell")
    end
  end
end

private def preview_wheel(driver, mode, id, delta)
  canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
  frame = mode.canvas.frame || fail("Missing preview")
  box = frame.elements.find!(&.[1].==(id))[3]
  scale = {(canvas.width - 32)/frame.width, (canvas.height - 32)/frame.height}.min
  x = canvas.x + canvas.width/2 + (box.x + box.width/2 - frame.width/2) * scale
  y = canvas.y + canvas.height/2 + (box.y + box.height/2 - frame.height/2) * scale
  driver.router.move(x, y)
  driver.router.wheel(x, y, delta)
  mode.refresh
end

describe Garnet::Editor::UITrace do
  it "checks the keyboard playthrough path before activating the focused button" do
    design_screen do |driver, mode, doc|
      buttons = %w[map cargo sail].map do |id|
        {type: "button", id: id, text: id, test_id: "open-#{id}", action: id, initial_focus: id == "map", style: {width: 160, height: 48}}
      end
      replace = -> {
        root = {type: "column", id: "menu", children: buttons}
        doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
        mode.refresh
      }
      replace.call
      now = Time.instant
      mode.canvas.preview_clock = -> { now }
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      driver.refresh
      driver.router.key_focused?.should be_true
      keys = [Garnet::UI::KeyStroke.new(:tab), Garnet::UI::KeyStroke.new(:down),
              Garnet::UI::KeyStroke.new(:tab, modifiers: :shift), Garnet::UI::KeyStroke.new(:enter)]
      keys.each do |stroke|
        now += 100.milliseconds
        driver.press(stroke.key, stroke.modifiers).should be_true
        mode.refresh
      end
      mode.canvas.action.should eq("cargo")
      run = mode.canvas.trace.try(&.recording) || fail("Missing recording")
      run.steps.map(&.selector).should eq(%w[open-cargo open-sail open-cargo open-cargo])
      %w[trace-save test].each { |key| click.call(key) }
      buttons[1] = buttons[1].merge({id: "hold"})
      replace.call
      %w[device:Phone test trace trace-timed].each { |key| click.call(key) }
      mode.canvas.handle_key(Garnet::UI::KeyStroke.new(:space))
      mode.canvas.action.should be_nil
      now += 300.milliseconds
      mode.refresh
      mode.canvas.trace.try(&.completed).should eq(3)
      mode.canvas.action.should be_nil
      now += 100.milliseconds
      mode.refresh
      mode.canvas.trace.try(&.passed?).should be_true
      mode.canvas.action.should eq("cargo")
      click.call("test")
      buttons.swap(1, 2)
      replace.call
      %w[test trace trace-replay].each { |key| click.call(key) }
      5.times { mode.refresh }
      trace = mode.canvas.trace || fail("Missing trace")
      trace.completed.should eq(0)
      trace.failure.should eq("Tab · expected open-cargo, got open-sail")
      mode.canvas.action.should be_nil
      click.call("replay-show")
      mode.selected.should eq("hold")
    end
  end

  it "rejects an unhandled playthrough direction even if its destination already has focus" do
    design_screen do |driver, mode, doc|
      preview_trade_menu(mode, doc, "buy")
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      driver.press(:down).should be_true
      mode.refresh
      %w[trace-save test].each { |key| click.call(key) }
      preview_trade_menu(mode, doc, "sell")
      %w[test trace trace-replay].each { |key| click.call(key) }
      mode.canvas.trace.try(&.failure).should eq("Down · no response from sell")
    end
  end

  it "stops a keyboard playthrough if initial focus moves before Space" do
    design_screen do |driver, mode, doc|
      preview_trade_menu(mode, doc, "buy")
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      mode.canvas.handle_key(Garnet::UI::KeyStroke.new(:space))
      mode.refresh
      %w[trace-save test].each { |key| click.call(key) }
      preview_trade_menu(mode, doc, "sell")
      %w[test trace trace-replay].each { |key| click.call(key) }
      mode.canvas.action.should be_nil
      mode.canvas.trace.try(&.failure).should eq("Space · expected buy, got sell")
    end
  end

  it "replays a click, a Tab into a clipped row and a wheel step in one playthrough" do
    design_screen do |driver, mode, doc|
      items = Array.new(6) { |i| {type: "button", id: "item#{i}", action: "select#{i}", text: "Item #{i}", style: {height: 44, shrink: 0}} }
      view = {type: "scroll_view", id: "inventory", style: {width: 260, height: 88}, children: items}
      root = {type: "column", id: "menu", children: [view]}
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      click_preview_widget(driver, mode, "item1")
      driver.press(:tab).should be_true
      mode.refresh
      driver.press(:space).should be_true
      mode.refresh
      mode.canvas.action.should eq("select2")
      preview_wheel(driver, mode, "inventory", 500_f32)
      run = mode.canvas.trace.try(&.recording) || fail("Missing recording")
      run.version.should eq(5)
      run.steps.map(&.selector).should eq(%w[item1 item2 item2 inventory])
      %w[trace-save trace-replay].each { |key| click.call(key) }
      6.times { mode.refresh }
      trace = mode.canvas.trace || fail("Missing trace")
      trace.failure.should be_nil
      trace.passed?.should be_true
      trace.samples.flat_map(&.actions).should eq(%w[select1 select2])
    end
  end

  it "rejects keyboard playthroughs with invalid keys, versions or activation flags" do
    run = Garnet::Editor::UIPlaythrough.new("menu", nil)
    step = {id: "items", actions: [] of String, changes: {} of String => String, pages: {} of String => String, clicked: false, at_ms: 50, key: "Tab"}
    data = {screen: "menu", version: 5, steps: [step]}
    run.load(data.to_json).steps.size.should eq(1)
    expect_raises(ArgumentError, /keyboard/) { run.load(data.merge({version: 4}).to_json) }
    [step.merge({key: "A"}), step.merge({key: "Enter"}), step.merge({clicked: true})].each do |bad|
      expect_raises(ArgumentError, /keyboard/) { run.load(data.merge({steps: [bad]}).to_json) }
    end
  end

  it "records a wheel burst as one playthrough step and routes it before an offscreen activation on Phone" do
    design_screen do |driver, mode, doc|
      items = Array.new(20) { |i| {type: "button", id: "item#{i}", action: "buy#{i}", text: "Item #{i}", style: {height: 44, shrink: 0}} }
      view = {type: "scroll_view", id: "inventory", test_id: "stock", style: {width: 260, height: 132}, sizes: {phone: {height: 88}}, children: items}
      replace = ->(id : String) {
        root = {type: "column", id: "menu", children: [view.merge({id: id})]}
        doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
        mode.refresh
      }
      replace.call("inventory")
      now = Time.instant
      mode.canvas.preview_clock = -> { now }
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      preview_wheel(driver, mode, "inventory", -100_f32)
      trace = mode.canvas.trace || fail("Missing trace")
      recording = trace.recording || fail("Missing recording")
      recording.steps.should be_empty
      now += 100.milliseconds
      preview_wheel(driver, mode, "inventory", 374_f32)
      now += 150.milliseconds
      preview_wheel(driver, mode, "inventory", 10000_f32)
      preview_wheel(driver, mode, "inventory", 10000_f32)
      recording.steps.size.should eq(1)
      recording.version.should eq(4)
      recording.steps.first.selector.should eq("stock")
      now += 1.second
      click_preview_widget(driver, mode, "item19")
      mode.canvas.action.should eq("buy19")
      %w[trace-save test].each { |key| click.call(key) }
      replace.call("renamed")
      %w[device:Phone test trace trace-timed].each { |key| click.call(key) }
      offset = -> {
        frame = mode.canvas.frame || fail("Missing frame")
        frame.elements.find!(&.[1].==("renamed"))[0][Garnet::UI::Scroll].position.offset
      }
      preview_wheel(driver, mode, "renamed", 10000_f32)
      offset.call.should eq(0)
      now += 100.milliseconds
      mode.refresh
      offset.call.should be_close(396, 0.01)
      now += 150.milliseconds
      mode.refresh
      offset.call.should eq(792)
      mode.canvas.action.should be_nil
      now += 1.second
      mode.refresh
      mode.canvas.trace.try(&.passed?).should be_true
      mode.canvas.action.should eq("buy19")
      click.call("trace-replay")
      4.times { mode.refresh }
      mode.canvas.trace.try(&.passed?).should be_true
      offset.call.should eq(792)
      mode.canvas.action.should eq("buy19")
    end
  end

  it "replays nested playthrough scrolling and fails at the source when an overlay intercepts the wheel" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","children":[
          {"type":"scroll_view","id":"outer","style":{"width":240,"height":160},"children":[
            {"type":"scroll_view","id":"inner","style":{"height":100,"shrink":0},"children":[
              {"type":"panel","id":"content","style":{"height":350,"shrink":0}}]},
            {"type":"panel","id":"tail","style":{"height":240,"shrink":0}}]}]}
        JSON
      replace = -> { doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)]); mode.refresh }
      replace.call
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      preview_wheel(driver, mode, "inner", 280_f32)
      %w[trace-save trace-replay].each { |key| click.call(key) }
      mode.canvas.trace.try(&.passed?).should be_true
      driver.refresh.find(test_id: "ui-trace-scroll:0").size.should eq(1)
      driver.refresh.find(test_id: "ui-trace-scroll:1").size.should eq(1)
      frame = mode.canvas.frame || fail("Missing frame")
      %w[outer inner].map { |id| frame.elements.find!(&.[1].==(id))[0][Garnet::UI::Scroll].position.offset }.should eq([30, 250])
      click.call("test")
      root["children"].as_a << JSON.parse(%({"type":"button","id":"cover","text":"Overlay","action":"wrong","style":{"absolute":true,"width":240,"height":160}}))
      replace.call
      %w[test trace trace-replay].each { |key| click.call(key) }
      trace = mode.canvas.trace || fail("Missing trace")
      trace.failure.should eq("Scroll mismatch · inner")
      trace.completed.should eq(0)
      mode.canvas.action.should be_nil
      click.call("replay-show")
      mode.selected.should eq("inner")
      root["children"].as_a.pop
      root["children"][0]["children"][0]["children"][0]["style"].as_h["height"] = JSON::Any.new(70_i64)
      replace.call
      %w[test trace trace-replay].each { |key| click.call(key) }
      mode.canvas.trace.try(&.failure).should eq("Scroll unavailable · inner")
    end
  end

  it "rejects malformed scroll playthroughs and incompatible version tags" do
    run = Garnet::Editor::UIPlaythrough.new("menu", nil)
    target = {id: "items", fraction: 0.5}
    point = {position: [0.5, 0.2], targets: [target], at_ms: 50}
    step = {id: "items", actions: [] of String, changes: {} of String => String, pages: {} of String => String, clicked: false, at_ms: 50, scroll: [point]}
    data = {screen: "menu", version: 4, steps: [step]}
    run.load(data.to_json).steps.size.should eq(1)
    expect_raises(ArgumentError, /scroll/) { run.load(data.merge({version: 3}).to_json) }
    bad = [point.merge({position: [-0.2, 0.5]}), point.merge({targets: [target.merge({fraction: 1.1})]}),
           point.merge({targets: [target.merge({id: "other"})]}), point.merge({targets: [target].clear})]
    bad.each do |entry|
      expect_raises(ArgumentError, /scroll/) { run.load(data.merge({steps: [step.merge({scroll: [entry]})]}).to_json) }
    end
    expect_raises(ArgumentError, /timing/) { run.load(data.merge({steps: [step.merge({scroll: [point.merge({at_ms: 51}), point]})]}).to_json) }
  end

  it "offers timed playthroughs for new recordings and keeps fast replay for older files" do
    design_screen do |driver, mode, _|
      project = mode.context.session.try(&.project) || fail("Missing project")
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[add:button test trace trace-record].each { |key| click.call(key) }
      click_preview_widget(driver, mode, "button")
      recording = mode.canvas.trace.try(&.recording) || fail("Missing playthrough")
      file = recording.path(project.root)
      click.call("trace-save")
      driver.refresh.find(test_id: "ui-trace-timed").size.should eq(1)
      data = JSON.parse(File.read(file))
      data["version"].as_i.should eq(3)
      data["steps"][0]["at_ms"].as_i64.should be >= 0
      data.as_h["version"] = JSON::Any.new(2_i64)
      data["steps"][0].as_h.delete("at_ms")
      File.write(file, data.to_json)
      %w[trace-close trace].each { |key| click.call(key) }
      driver.refresh.find(test_id: "ui-trace-timed").should be_empty
      click.call("trace-replay")
      mode.canvas.trace.try(&.passed?).should be_true
    end
  end

  it "rejects negative, missing and out-of-order playthrough timestamps including early releases" do
    run = Garnet::Editor::UIPlaythrough.new("menu", nil)
    point = {position: [0.5, 0.5], value: 50, writes: ["level"], at_ms: 75}
    step = {id: "volume", actions: [] of String, changes: {} of String => String, pages: {} of String => String}
    drag = step.merge({slider: [point], at_ms: 100})
    data = {screen: "menu", version: 3, steps: [drag, step.merge({at_ms: 100})]}
    run.load(data.to_json).steps.size.should eq(2)
    bad = [step, step.merge({at_ms: -1}), drag.merge({at_ms: 74}),
           drag.merge({slider: [point, point.merge({at_ms: 71})]})]
    bad.each do |item|
      expect_raises(ArgumentError, /timing/) { run.load(data.merge({steps: [item]}).to_json) }
    end
    expect_raises(ArgumentError, /timing/) { run.load(data.merge({steps: [drag, drag]}).to_json) }
  end

  it "replays a timed playthrough against absolute deadlines including the initial wait and a held slider" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","children":[
          {"type":"slider","id":"volume","bind":"level","maximum":100,"step":5,"style":{"width":240,"height":44},
           "motion":{"trigger":"press","tracks":{"opacity":[{"time":0,"value":1},{"time":1,"value":0.5}]}}},
          {"type":"button","id":"apply","text":"Apply","action":"save","style":{"width":140,"height":44}}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      now = Time.instant
      mode.canvas.preview_clock = -> { now }
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
      frame = mode.canvas.frame || fail("Missing preview")
      box = frame.elements.find!(&.[1].==("volume"))[3]
      scale = {(canvas.width - 32)/frame.width, (canvas.height - 32)/frame.height}.min
      x = canvas.x + canvas.width/2 + (box.x + box.width/2 - frame.width/2) * scale
      y = canvas.y + canvas.height/2 + (box.y + box.height/2 - frame.height/2) * scale
      now += 100.milliseconds
      driver.router.move(x, y)
      driver.router.down
      now += 80.milliseconds
      driver.router.move(x + 60 * scale, y)
      now += 20.milliseconds
      driver.router.move(x + 36 * scale, y)
      now += 300.milliseconds
      driver.router.up
      mode.refresh
      now += 500.milliseconds
      click_preview_widget(driver, mode, "apply")
      click.call("trace-save")
      now += 5.seconds
      click.call("trace-timed")
      trace = mode.canvas.trace || fail("Missing replay")
      slider = (mode.canvas.frame || fail("Missing preview")).elements.find!(&.[1].==("volume"))[0]
      start = now
      tick = ->(ms : Int32) { now = start + ms.milliseconds; mode.refresh }
      tick.call(99)
      slider[Garnet::UI::Interactive].state.pressed?.should be_false
      tick.call(100)
      slider[Garnet::UI::Interactive].state.pressed?.should be_true
      slider[Garnet::UI::Amount].value.should eq(50)
      tick.call(179)
      slider[Garnet::UI::Amount].value.should eq(50)
      tick.call(499)
      trace.samples.compact_map(&.changes["level"]?).should eq(["0.0 → 50.0", "50.0 → 75.0", "75.0 → 65.0"])
      slider[Garnet::UI::Interactive].state.pressed?.should be_true
      slider[Garnet::UI::Motion].player.time.should be_close(0.399, 0.0001)
      tick.call(500)
      slider[Garnet::UI::Interactive].state.pressed?.should be_false
      trace.completed.should eq(1)
      tick.call(650)
      slider[Garnet::UI::Motion].player.time.should be_close(0.250, 0.0001)
      tick.call(999)
      mode.canvas.action.should be_nil
      tick.call(1000)
      trace.passed?.should be_true
      trace.samples.flat_map(&.actions).should eq(["save"])
      click.call("trace-timed")
      tick.call(1750)
      second = (mode.canvas.frame || fail("Missing preview")).elements.find!(&.[1].==("volume"))[0]
      second[Garnet::UI::Motion].player.time.should be_close(0.15, 0.0001)
      click.call("trace-stop")
      tick.call(2500)
      mode.canvas.action.should be_nil
      mode.canvas.trace.try(&.failure).should eq("Replay stopped")
    end
  end

  it "keeps a burst of simultaneous playthrough actions ordered and interruptible" do
    design_screen do |driver, mode, doc|
      actions = Array.new(10) { |i| "action#{i}" }
      buttons = actions.map { |key| {type: "button", id: key, action: key, text: key, style: {width: 120, height: 44}} }
      root = {type: "column", id: "menu", children: buttons}
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      now = Time.instant
      mode.canvas.preview_clock = -> { now }
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      now += 2.seconds
      actions.each { |id| click_preview_widget(driver, mode, id) }
      click.call("trace-save")
      click.call("trace-timed")
      trace = mode.canvas.trace || fail("Missing replay")
      next_input = -> { driver.refresh.accessibility.find!(&.test_id.==("ui-replay-next")).label.to_s }
      driver.refresh.find(test_id: "ui-replay-next").size.should eq(1)
      next_input.call.should contain("action0")
      next_input.call.should contain("Next at 2.0 s")
      now += 3.seconds
      mode.refresh
      trace.completed.should eq(8)
      trace.samples.flat_map(&.actions).should eq(actions.first(8))
      next_input.call.should contain("action8")
      mode.refresh
      trace.passed?.should be_true
      trace.samples.flat_map(&.actions).should eq(actions)
      driver.refresh.find(test_id: "ui-replay-next").should be_empty
      click.call("trace-timed")
      now += 3.seconds
      mode.refresh
      click.call("trace-stop")
      mode.refresh
      mode.canvas.trace.try(&.completed).should eq(8)
      mode.canvas.action.should eq("action7")
    end
  end

  it "records a slider drag as one playthrough step and replays it on a narrower mirrored track" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","children":[
          {"type":"slider","id":"volume","test_id":"gain","bind":"level","maximum":100,"step":5,
           "style":{"width":320,"height":44,"padding":10},"sizes":{"phone":{"width":180,"writing_direction":"rtl"}}},
          {"type":"button","id":"apply","text":"Apply","action":"save","style":{"width":140,"height":44}}]}
        JSON
      replace = -> { doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)]); mode.refresh }
      replace.call
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
      frame = mode.canvas.frame || fail("No preview")
      box = frame.elements.find!(&.[1].==("volume"))[3]
      scale = {(canvas.width - 32)/frame.width, (canvas.height - 32)/frame.height}.min
      move = ->(offset : Float32) {
        driver.router.move(canvas.x + canvas.width/2 + (box.x + offset - frame.width/2) * scale,
          canvas.y + canvas.height/2 + (box.y + box.height/2 - frame.height/2) * scale)
      }
      move.call(70_f32)
      driver.router.down
      move.call(160_f32)
      move.call(235_f32)
      driver.router.up
      mode.refresh
      trace = mode.canvas.trace || fail("No trace")
      trace.failure.should be_nil
      trace.recording.try(&.steps.size).should eq(1)
      click_preview_widget(driver, mode, "apply")
      click.call("trace-save")
      click.call("test")
      root["children"][0].as_h["id"] = JSON::Any.new("renamed")
      replace.call
      revision = doc.revision
      %w[device:Phone test trace trace-replay].each { |key| click.call(key) }
      8.times { mode.refresh }
      trace = mode.canvas.trace || fail("No replay")
      trace.failure.should be_nil
      trace.completed.should eq(2)
      trace.passed?.should be_true
      trace.samples.compact_map(&.changes["level"]?).should eq(["0.0 → 20.0", "20.0 → 50.0", "50.0 → 75.0"])
      entry = (mode.canvas.frame || fail("No replay frame")).elements.find!(&.[1].==("renamed"))
      entry[3].width.should eq(180)
      entry[0][Garnet::UI::Box].writing_direction.rtl?.should be_true
      entry[0][Garnet::UI::Amount].value.should eq(75)
      mode.canvas.action.should eq("save")
      doc.revision.should eq(revision)
    end
  end

  it "stops slider playthroughs before a covered press or a changed range and releases capture" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","children":[
          {"type":"slider","id":"volume","bind":"level","maximum":100,"step":1,"style":{"width":240,"height":44}},
          {"type":"button","id":"apply","text":"Apply","action":"save","style":{"width":140,"height":44}}]}
        JSON
      replace = -> { doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)]); mode.refresh }
      replace.call
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      %w[volume apply].each { |id| click_preview_widget(driver, mode, id) }
      click.call("trace-save")
      click.call("test")
      root["children"].as_a << JSON.parse(%({"type":"button","id":"cover","text":"Overlay","action":"wrong","style":{"absolute":true,"width":240,"height":44}}))
      replace.call
      %w[test trace trace-replay].each { |key| click.call(key) }
      3.times { mode.refresh }
      trace = mode.canvas.trace || fail("No replay")
      trace.failure.to_s.should contain("covered")
      trace.failed_id.should eq("volume")
      mode.canvas.action.should be_nil
      click.call("test")
      root["children"].as_a.pop
      root["children"][0].as_h["maximum"] = JSON::Any.new(50_i64)
      replace.call
      %w[test trace trace-replay].each { |key| click.call(key) }
      3.times { mode.refresh }
      trace = mode.canvas.trace || fail("No replay")
      trace.failure.to_s.should contain("expected 50")
      trace.completed.should eq(0)
      mode.canvas.action.should be_nil
      frame = mode.canvas.frame || fail("No preview")
      frame.elements.find!(&.[1].==("volume"))[0][Garnet::UI::Interactive].state.pressed?.should be_false
      click.call("replay-show")
      mode.selected.should eq("volume")
    end
  end

  it "keeps a captured slider release outside its track from becoming a click during playthrough" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","children":[
          {"type":"slider","id":"volume","bind":"level","action":"clicked","maximum":100,"step":1,
           "style":{"width":240,"height":44,"padding":8}}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
      frame = mode.canvas.frame || fail("No preview")
      box = frame.elements.find!(&.[1].==("volume"))[3]
      scale = {(canvas.width - 32)/frame.width, (canvas.height - 32)/frame.height}.min
      x = canvas.x + canvas.width/2 + (box.x + box.width/2 - frame.width/2) * scale
      y = canvas.y + canvas.height/2 + (box.y + box.height/2 - frame.height/2) * scale
      driver.router.move(x, y)
      driver.router.down
      driver.router.move(x + 56 * scale, y)
      driver.router.move(x + 56 * scale, y + 64 * scale)
      driver.router.up
      mode.refresh
      mode.canvas.action.should be_nil
      click.call("trace-save")
      click.call("trace-replay")
      6.times { mode.refresh }
      trace = mode.canvas.trace || fail("No replay")
      trace.samples.flat_map(&.events).any?(&.kind.click?).should be_false
      trace.passed?.should be_true
      mode.canvas.action.should be_nil
      click.call("trace-replay")
      frame = mode.canvas.frame || fail("Missing preview")
      slider = frame.elements.find!(&.[1].==("volume"))[0]
      slider[Garnet::UI::Interactive].state.pressed?.should be_true
      click.call("trace-stop")
      slider[Garnet::UI::Interactive].state.pressed?.should be_false
      mode.canvas.action.should be_nil
    end
  end

  it "rejects malformed slider playthroughs and still reads earlier activation recordings" do
    run = Garnet::Editor::UIPlaythrough.new("menu", nil)
    step = {id: "volume", actions: [] of String, changes: {} of String => String, pages: {} of String => String}
    legacy = {screen: "menu", version: 1, steps: [step]}
    run.load(legacy.to_json).steps.first.slider.should be_nil
    drag = step.merge({slider: [{position: [0.5, 0.2], value: 50, writes: ["level"]}]})
    expect_raises(ArgumentError) { run.load(legacy.merge({steps: [drag]}).to_json) }
    current = legacy.merge({version: 2, steps: [drag]})
    run.load(current.to_json).steps.first.slider.try(&.size).should eq(1)
    [0, 513].each do |size|
      broken = drag.merge({slider: Array.new(size, drag[:slider].first)})
      expect_raises(ArgumentError, /Invalid slider/) { run.load(current.merge({steps: [broken]}).to_json) }
    end
  end

  it "replays a saved playthrough across layout, language and widget ID changes with fresh state" do
    design_screen do |driver, mode, doc|
      project = mode.context.session.try(&.project) || fail("Missing project")
      Dir.mkdir_p(File.join(project.root, "locales"))
      File.write(File.join(project.root, "locales", "fr.json"), %({"apply":"Appliquer"}))
      root = JSON.parse(<<-JSON)
        {"type":"stack","id":"menu","style":{"width":300,"height":240},"children":[
          {"type":"column","id":"home","children":[
            {"type":"button","id":"go","text":"Settings","navigate":"prefs","style":{"width":150,"height":48}}]},
          {"type":"column","id":"prefs","children":[
            {"type":"checkbox","id":"sound","text":"Audio","bind":"audio","style":{"width":150,"height":48}},
            {"type":"button","id":"apply","test_id":"save-prefs","text":"Apply","locale_key":"apply","action":"save",
              "style":{"width":150,"height":48},"sizes":{"phone":{"width":230}}}]}]}
        JSON
      replace = -> { doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)]); mode.refresh }
      replace.call
      mode.context.commands.run("ui.reload_locales", "ui")
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace].each { |key| click.call(key) }
      driver.refresh.find(test_id: "ui-trace-record").size.should eq(1)
      click.call("trace-record")
      %w[go sound apply].each { |id| click_preview_widget(driver, mode, id) }
      click.call("trace-save")
      mode.canvas.action.should eq("save")
      dir = File.join(project.root, ".garnet", "ui-playthroughs")
      Dir.children(dir).size.should eq(1)
      click.call("test")
      root["children"][1]["children"][1].as_h["id"] = JSON::Any.new("confirm")
      replace.call
      revision = doc.revision
      %w[device:Phone review locale locale:fr test trace].each { |key| click.call(key) }
      2.times do
        click.call("trace-replay")
        4.times { mode.refresh }
        driver.refresh.find(test_id: "ui-replay-pass").size.should eq(1)
        trace = mode.canvas.trace || fail("Missing replay")
        trace.samples.flat_map(&.actions).should eq(["save"])
        trace.samples.any?(&.changes.has_key?("audio")).should be_true
        frame = mode.canvas.frame || fail("Missing frame")
        entry = frame.elements.find!(&.[1].==("confirm"))
        entry[0][Garnet::UI::Caption].label.text.should eq("Appliquer")
        entry[3].width.should eq(230)
      end
      doc.revision.should eq(revision)
      click.call("test")
      root["children"][0]["children"][0].as_h.delete("navigate")
      replace.call
      %w[test trace trace-replay].each { |key| click.call(key) }
      failure = driver.refresh.accessibility.find!(&.test_id.==("ui-replay-failure")).label.to_s
      failure.should contain("prefs")
      failure.should contain("home")
      mode.canvas.action.should be_nil
    end
  end

  it "stops a playthrough on action drift and reveals the failing widget without dispatching later steps" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","children":[
          {"type":"button","id":"apply","text":"Apply","action":"save","initial_focus":true,"style":{"width":120,"height":48}},
          {"type":"button","id":"exit","text":"Exit","action":"exit","style":{"width":120,"height":48}}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace].each { |key| click.call(key) }
      driver.refresh.find(test_id: "ui-trace-record").size.should eq(1)
      click.call("trace-record")
      mode.canvas.handle_key(Garnet::UI::KeyStroke.new(:enter))
      mode.refresh
      click_preview_widget(driver, mode, "exit")
      click.call("trace-save")
      click.call("test")
      doc.apply_json([JSON.parse(%({"op":"update_node","id":"apply","values":{"action":"reset"}}))])
      mode.refresh
      %w[test trace trace-replay].each { |key| click.call(key) }
      3.times { mode.refresh }
      error = driver.refresh.accessibility.find!(&.test_id.==("ui-replay-failure")).label.to_s
      error.should contain("save")
      error.should contain("reset")
      mode.canvas.action.should eq("reset")
      click.call("replay-show")
      mode.selected.should eq("apply")
      mode.canvas.testing?.should be_false
    end
  end

  it "rejects a playthrough containing free text without writing field contents" do
    design_screen do |driver, mode, doc|
      project = mode.context.session.try(&.project) || fail("Missing project")
      root = JSON.parse(%({"type":"text_field","id":"name","bind":"player","style":{"width":240,"height":44}}))
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace].each { |key| click.call(key) }
      driver.refresh.find(test_id: "ui-trace-record").size.should eq(1)
      click.call("trace-record")
      click_preview_widget(driver, mode, "name")
      mode.canvas.insert_text("private input").should be_true
      mode.refresh
      driver.refresh.find(test_id: "ui-replay-failure").size.should eq(1)
      driver.refresh.accessibility.any?(&.label.to_s.includes?("private input")).should be_false
      driver.refresh.find(test_id: "ui-trace-save").should be_empty
      Dir.exists?(File.join(project.root, ".garnet", "ui-playthroughs")).should be_false
    end
  end

  it "blocks unavailable playthrough targets and preserves a recording changed by another editor" do
    design_screen do |driver, mode, doc|
      project = mode.context.session.try(&.project) || fail("Missing project")
      root = JSON.parse(%({"type":"button","id":"play","text":"Play","action":"start","style":{"width":150,"height":48}}))
      replace = -> { doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)]); mode.refresh }
      replace.call
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      click_preview_widget(driver, mode, "play")
      click.call("trace-save")
      dir = File.join(project.root, ".garnet", "ui-playthroughs")
      path = File.join(dir, Dir.children(dir).first)
      click.call("trace-record")
      click_preview_widget(driver, mode, "play")
      changed = File.read(path) + "\n"
      File.write(path, changed)
      click.call("trace-save")
      File.read(path).should eq(changed)
      click.call("trace-discard")
      click.call("test")
      root["style"].as_h["enabled"] = JSON::Any.new(false)
      replace.call
      %w[test trace trace-replay].each { |key| click.call(key) }
      driver.refresh.find(test_id: "ui-replay-failure").size.should eq(1)
      mode.canvas.action.should be_nil
      click.call("test")
      root.as_h["id"] = JSON::Any.new("replacement")
      root["style"].as_h["enabled"] = JSON::Any.new(true)
      replace.call
      %w[test trace trace-replay].each { |key| click.call(key) }
      driver.refresh.accessibility.find!(&.test_id.==("ui-replay-failure")).label.to_s.should contain("Missing target")
      driver.refresh.find(test_id: "ui-replay-show").should be_empty
      mode.canvas.action.should be_nil
    end
  end

  it "records real pointer dispatch with the corresponding action and opens its source without editing" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","style":{"width":320,"height":220},"children":[
          {"type":"button","id":"apply","text":"Apply","action":"save","style":{"width":160,"height":48}}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      revision = doc.revision
      driver.click(test_id: "ui-test")
      mode.refresh
      mode.canvas.trace.should be_nil
      driver.click(test_id: "ui-trace")
      mode.refresh
      trace = mode.canvas.trace || fail("Expected input trace")
      click_preview_widget(driver, mode, "apply")
      sample = trace.samples.find!(&.actions.includes?("save"))
      sample.stats.total_nodes.should be > 0
      event = sample.events.find!(&.kind.click?)
      event.path.compact_map(&.name).should eq(["menu", "apply"])
      event.handlers.any?(&.phase.target?).should be_true
      driver.click(test_id: "ui-trace-sample:#{sample.sequence}")
      mode.refresh
      trace.paused?.should be_true
      driver.click(test_id: "ui-trace-node:#{event.sequence}:#{event.path.size - 1}")
      mode.refresh
      mode.canvas.trace.should be_nil
      mode.canvas.testing?.should be_false
      mode.selected.should eq("apply")
      doc.revision.should eq(revision)
    end
  end

  it "ranks bounded widget timings and links the selected sample back to the authored layer" do
    design_screen do |driver, mode, doc|
      controls = Array.new(14) do |index|
        {type: "button", id: "button_#{index}", text: "Action", action: "apply", initial_focus: index == 0, style: {height: 30}}
      end
      root = {type: "column", id: "choices", children: controls}
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      revision = doc.revision
      mode.context.commands.run("ui.trace", "ui").should be_true
      mode.refresh
      trace = mode.canvas.trace || fail("Expected trace")
      mode.canvas.handle_key(Garnet::UI::KeyStroke.new(:tab))
      mode.refresh
      sample = trace.samples.last
      trace.pending_profile.should be_nil
      costs = sample.costs
      costs.widgets.size.should eq(8)
      costs.widgets.map(&.total).should eq(costs.widgets.map(&.total).sort!.reverse!)
      (costs.sync + costs.paint + costs.solve).should be <= sample.duration
      (costs.recorded + costs.cached).should be >= 14
      driver.click(test_id: "ui-trace-pause")
      mode.refresh
      driver.click(test_id: "ui-trace-costs")
      mode.refresh
      index = costs.widgets.index { |entry| entry.node.name.try(&.starts_with?("button_")) } || fail("No button timing")
      driver.click(test_id: "ui-trace-widget:#{index}")
      mode.refresh
      mode.selected.should eq(costs.widgets[index].node.name)
      mode.canvas.trace.should be_nil
      doc.revision.should eq(revision)
    end
  end

  it "links the measured consumers of a changed binding to the authored layer" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"hud","children":[
          {"type":"slider","id":"input","bind":"hp","value":70,"maximum":100,"style":{"height":32}},
          {"type":"progress","id":"health","bind":"hp","bind_divisor":"max","style":{"height":16}},
          {"type":"label","id":"caption","bind":"hp","format":"HP {:.0f}"},
          {"type":"label","id":"other","text":"Unrelated"}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      revision = doc.revision
      mode.context.commands.run("ui.trace", "ui").should be_true
      mode.refresh
      preview = mode.canvas.preview_data || fail("Missing model")
      preview.model.numbers["hp"].write(15_f32)
      mode.canvas.handle_key(Garnet::UI::KeyStroke.new(:tab))
      mode.refresh
      trace = mode.canvas.trace || fail("Expected trace")
      write = trace.samples.last
      trace.command("Continue")
      mode.canvas.handle_key(Garnet::UI::KeyStroke.new(:tab))
      mode.refresh
      trace.samples.last.changes.should be_empty
      driver.click(test_id: "ui-trace-bindings")
      mode.refresh
      driver.click(test_id: "ui-trace-previous-write")
      mode.refresh
      trace.paused?.should be_true
      controls = driver.refresh.accessibility
      controls.find!(&.test_id.==("ui-trace-sample:#{write.sequence}")).label.to_s.should contain("hp")
      controls.map(&.label).should contain("Fill · hp / max")
      controls.map(&.label).should contain("Text · hp")
      ids = controls.compact_map(&.test_id).select(&.starts_with?("ui-trace-binding:"))
      ids.sort.should eq(%w[ui-trace-binding:hp:caption ui-trace-binding:hp:health ui-trace-binding:hp:input])
      caption = controls.find! { |item| item.label.try(&.starts_with?("hp ")) }.bounds
      first = controls.select(&.test_id.try(&.starts_with?("ui-trace-binding:"))).min_of(&.bounds.y)
      (first - caption.y).should be < 64
      driver.click(test_id: "ui-trace-binding:hp:health")
      mode.refresh
      mode.selected.should eq("health")
      mode.canvas.trace.should be_nil
      doc.revision.should eq(revision)
    end
  end

  it "ranks each changed field independently of the eight global timings" do
    design_screen do |_, mode, doc|
      meters = Array.new(12) do |index|
        {type: "progress", id: "bar_#{index}", bind: "hp", bind_divisor: "max_#{index}", style: {height: 12}}
      end
      root = {type: "column", id: "meters", children: meters}
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      mode.context.commands.run("ui.trace", "ui").should be_true
      mode.refresh
      trace = mode.canvas.trace || fail("Expected trace")
      preview = mode.canvas.preview_data || fail("Missing model")
      preview.model.numbers["hp"].write(40_f32)
      meters.each_index { |i| preview.model.numbers["max_#{i}"].write(100_f32) }
      mode.canvas.handle_key(Garnet::UI::KeyStroke.new(:tab))
      mode.refresh
      costs = trace.samples.last.costs
      health = costs.bindings["hp"]
      health.count.should eq(12)
      health.widgets.size.should eq(8)
      health.widgets.map(&.total).should eq(health.widgets.map(&.total).sort!.reverse!)
      costs.widgets.size.should eq(8)
      meters.each_index do |i|
        costs.bindings["max_#{i}"].widgets.map(&.node.name).should eq(["bar_#{i}"])
      end
    end
  end

  it "shows sample writes without retaining typed text and freezes or clears recorded data" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"settings","children":[
          {"type":"checkbox","id":"effects","text":"Sound","bind":"sound","initial_focus":true,"style":{"height":36}},
          {"type":"text_field","id":"name","bind":"player","style":{"height":36}}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      mode.context.commands.run("ui.trace", "ui").should be_true
      mode.refresh
      mode.canvas.testing?.should be_true
      trace = mode.canvas.trace || fail("Missing trace")
      preview = mode.canvas.preview_data || fail("Missing model")
      preview.values["player"].write("private input")
      preview.model.flags["sound"].write(true)
      mode.canvas.handle_key(Garnet::UI::KeyStroke.new(:tab))
      mode.refresh
      sample = trace.samples.last
      sample.changes["sound"].should eq("false → true")
      sample.changes["player"].should eq("Changed")
      sample.costs.bindings["player"].widgets.map(&.node.name).should eq(["name"])
      sample.costs.bindings.to_s.should_not contain("private input")
      driver.click(test_id: "ui-trace-pause")
      mode.refresh
      count = trace.samples.size
      preview.model.flags["sound"].write(false)
      mode.canvas.handle_key(Garnet::UI::KeyStroke.new(:tab))
      trace.samples.size.should eq(count)
      driver.click(test_id: "ui-trace-clear")
      mode.refresh
      trace.samples.should be_empty
      driver.click(test_id: "ui-trace-close")
      mode.refresh
      mode.canvas.testing?.should be_true
      mode.canvas.trace.should be_nil
    end
  end
end

describe Garnet::Editor::UILocales do
  it "checks localized links on the comparison device and clears repaired destinations on reload" do
    design_screen do |driver, mode, doc|
      project = mode.context.session.try(&.project) || fail("Missing project")
      dir = File.join(project.root, "locales")
      Dir.mkdir_p(dir)
      path = File.join(dir, "fr.json")
      File.write(path, {routes: "<link=ships>Port</link> <link=back>Retour</link>"}.to_json)
      source = "<link=back>Back</link> <link=port>Port <b>Solis</b></link>"
      root = {id: "page", type: "column", children: [
        {id: "routes", type: "rich_text", markup: source, locale_key: "routes", style: {width: 250, height: 120}},
      ]}
      screen = JSON.parse({schema: "garnet-ui-v1", root: root}.to_json)
      doc.apply_json([JSON.parse({op: "replace_document", value: screen}.to_json)])
      mode.context.commands.run("ui.reload_locales", "ui").should be_true
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review compare].each { |key| click.call(key) }
      driver.click(test_id: "ui-compare-locale")
      driver.click(test_id: "ui-compare-locale:fr")
      mode.refresh
      links = ->(canvas : Garnet::Editor::UICanvas) { canvas.issues.select(&.[1].includes?("link ·")) }
      links.call(mode.comparison).should eq([{"routes", "fr · Missing link · port"}, {"routes", "fr · Unexpected link · ships"}])
      links.call(mode.canvas).should be_empty
      click.call("issues")
      click.call("issue:Phone:routes:fr · Missing link · port")
      mode.selected.should eq("routes")
      File.write(path, {routes: "<link=port>Port Solis</link> <link=back>Retour</link>"}.to_json)
      click.call("reload-locales")
      links.call(mode.comparison).should be_empty
      doc.tree.should eq(screen)
    end
  end

  it "compares localized links against fallback copy for key-only rich text and counts registered icon links" do
    builder_project do |_, session, mode|
      project = session.project
      dir = File.join(project.root, "locales")
      Dir.mkdir_p(dir)
      fonts = Garnet::Text::RichFontSet.new(mode.context.font, icons: {"pin" => Garnet::Vector::Path.rect(0, 0, 16, 16)})
      Garnet::UI::Declarative::FontLibrary.register("Audit fleet", fonts)
      File.write(File.join(dir, "en.json"), {routes: "<link=map><icon=pin/></link> <link=port>Port</link>", broken: "{name}"}.to_json)
      File.write(File.join(dir, "fr.json"), {routes: "\\<link=map>Carte <link=port> </link>", broken: "Bonjour"}.to_json)
      catalogs = Garnet::Editor::UILocales.new(project)
      issues = [] of Tuple(String, String)
      node = JSON.parse({id: "card/title", type: "rich_text", locale_key: "routes", style: {font_family: "Audit fleet"}}.to_json)
      catalogs.translate(node.clone, "fr", issues)
      issues.should eq([{"card/title", "fr · Missing link · map"}, {"card/title", "fr · Missing link · port"}])
      issues.clear
      catalogs.translate(node.clone, "en", issues)
      plain = JSON.parse({id: "plain", type: "label", text: "Port", locale_key: "routes"}.to_json)
      catalogs.translate(plain, "en", issues)
      issues.should be_empty
      node.as_h["text"] = JSON::Any.new("<link=map>Map</link> <link=port>Port</link>")
      catalogs.translate(node.clone, "en", issues)
      issues.should be_empty
      node.as_h.delete("text")
      node.as_h["locale_key"] = JSON::Any.new("broken")
      catalogs.translate(node, "fr", issues)
      node["markup"].should eq("Bonjour")
      issues.should be_empty
    end
  end

  it "translates expanded widget attributes without rewriting numeric bindings or source text" do
    builder_project do |_, session, mode|
      dir = File.join(session.project.root, "locales")
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "fr.json"), {
        "review.attributes.cost.format"            => "{value} pièces",
        "review.attributes.search.accessible_name" => "Chercher",
        "review.attributes.search.tooltip"         => "Recherche",
        "review.attributes.search.bind"            => "incorrect",
      }.to_json)
      Garnet::UI::Declarative::ModelSchema.register("review.attributes", {"price" => "number", "query" => "text"})
      screen = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","model":"review.attributes","root":{"id":"screen","type":"column","children":[
          {"id":"search","type":"text_field","bind":"query","accessible_name":"Search","tooltip":"Find","style":{"width":300,"height":48}},
          {"id":"cost","type":"label","bind":"price","format":"Coins {:.0f}"}]}}
        JSON
      before = screen.to_json
      mode.canvas.mount(screen, Garnet::UI::Theme.dark, mode.context, {"price" => "4.8"}, "desktop", Garnet::Editor::UILocales.new(session.project), "fr")
      frame = mode.canvas.frame || fail("Missing preview")
      frame.find(label: "5 pièces").size.should eq(1)
      frame.find(label: "Chercher").size.should eq(1)
      preview = mode.canvas.preview_data || fail("Missing model")
      preview.values.has_key?("incorrect").should be_false
      File.write(File.join(dir, "fr.json"), %({"review.attributes.cost.format":"Pièces"}))
      mode.canvas.mount(screen, Garnet::UI::Theme.dark, mode.context, {"price" => "4.8"}, "desktop", Garnet::Editor::UILocales.new(session.project), "fr")
      mode.canvas.issues.should contain({"cost", "fr · review.attributes.cost.format · Missing {value}"})
      fallback = mode.canvas.frame || fail("Missing fallback")
      fallback.find(label: "Coins 5").size.should eq(1)
      screen.to_json.should eq(before)
    end
  end

  it "localizes collection samples before repeating rows without changing their schema or numeric fields" do
    row = Garnet::UI::Declarative::Item.new("rope", {"name" => "Rope", "quantity" => "12", "origin" => "Tali"})
    bag = Garnet::UI::Declarative::CollectionSchema.new({"name" => "text", "quantity" => "number", "origin" => "text"}, [row])
    Garnet::UI::Declarative::ModelSchema.register("review.supplies", {} of String => String, collections: {"cargo" => bag})
    builder_project do |_, session, mode|
      project = session.project
      dir = File.join(project.root, "locales")
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "en.json"), %({"review.supplies.cargo.rope.name":"Line"}))
      File.write(File.join(dir, "fr.json"), %({"review.supplies.cargo.rope.name":"Corde","review.supplies.cargo.rope.quantity":"99"}))
      File.write(File.join(dir, "de.json"), %({"review.supplies.cargo.rope.name":"{missing}"}))
      File.write(File.join(dir, "es.json"), %({}))
      catalogs = Garnet::Editor::UILocales.new(project)
      screen = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","model":"review.supplies","root":{"id":"screen","type":"column","children":[
          {"id":"gear","type":"collection","bind":"cargo","style":{"height":230,"width":320},
           "children":[{"id":"cell","type":"label","bind":"item.name"}]}]}}
        JSON
      preview = ->(locale : String?, count : String) {
        mode.canvas.mount(screen, Garnet::UI::Theme.dark, mode.context, {"cargo" => count}, "desktop", catalogs, locale)
        data = mode.canvas.preview_data || fail("Missing localized collection")
        data.model.collections["cargo"].items.first
      }
      item = preview.call("fr", "1")
      item.id.should eq("rope")
      item.values.should eq({"name" => "Corde", "quantity" => "12", "origin" => "Tali"})
      preview.call("fr", "1000").values["name"].should eq("Corde 1")
      preview.call("es", "1").values["name"].should eq("Line")
      mode.canvas.issues.should contain({"gear", "es · Fallback for review.supplies.cargo.rope.name"})
      preview.call("de", "1").values["name"].should eq("Rope")
      mode.canvas.issues.any? { |id, warning| id == "gear" && warning.includes?("missing") }.should be_true
      preview.call(nil, "1").values["name"].should eq("Rope")
      bag.samples.first.values["name"].should eq("Rope")
    end
  end

  it "compares real catalogs on resolved instances with independent language, fallback and expansion" do
    design_screen do |driver, mode, doc|
      project = mode.context.session.try(&.project) || fail("Missing project")
      dir = File.join(project.root, "locales")
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "en.json"), %({"battle":{"attack":"Strike","guard":"Guard"}}))
      File.write(File.join(dir, "fr.po"), "msgid \"battle.attack\"\nmsgstr \"Frapper\"\n")
      File.write(File.join(dir, "fr_CA.json"), %({"battle":{"guard":"Défendre"}}))
      File.write(File.join(dir, "strings.meta.json"), %({"owner":"Designer"}))
      screen = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","components":{"action":{"root":{"id":"base","type":"column","children":[
          {"type":"label","id":"title","text":"Attack","locale_key":"battle.attack"},
          {"type":"button","id":"block","text":"Block","locale_key":"battle.guard"}]}}},
          "root":{"type":"column","id":"hud","children":[{"type":"instance","id":"card","component":"action"}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: screen}.to_json)])
      mode.context.commands.run("ui.reload_locales", "ui").should be_true
      mode.refresh
      driver.click(test_id: "ui-review")
      mode.refresh
      driver.click(test_id: "ui-compare")
      mode.refresh
      driver.click(test_id: "ui-locale")
      driver.click(test_id: "ui-locale:en")
      mode.refresh
      driver.click(test_id: "ui-compare-locale")
      driver.click(test_id: "ui-compare-locale:fr")
      mode.refresh
      caption = ->(canvas : Garnet::Editor::UICanvas, id : String) {
        frame = canvas.frame || fail("Missing language preview")
        frame.elements.find!(&.[1].==(id))[0][Garnet::UI::Caption].label.text
      }
      caption.call(mode.canvas, "card/title").should eq("Strike")
      caption.call(mode.comparison, "card/title").should eq("Frapper")
      caption.call(mode.comparison, "card/block").should eq("Guard")
      mode.comparison.issues.should contain({"card/block", "fr · Fallback for battle.guard"})
      driver.click(test_id: "ui-compare-locale")
      driver.click(test_id: "ui-compare-locale:fr-ca")
      mode.refresh
      caption.call(mode.comparison, "card/block").should eq("Défendre")
      caption.call(mode.comparison, "card/title").should eq("Frapper")
      driver.click(test_id: "ui-expand")
      mode.refresh
      caption.call(mode.comparison, "card/title").should eq(Garnet::Localization.pseudo("Frapper"))
      caption.call(mode.canvas, "card/title").should eq(Garnet::Localization.pseudo("Strike"))
      doc.tree.should eq(screen)
    end
  end

  it "preserves source text for broken messages and refreshes keys, glyphs and overflow after catalog edits" do
    design_screen do |driver, mode, doc|
      project = mode.context.session.try(&.project) || fail("Missing project")
      dir = File.join(project.asset_root, "locales")
      Dir.mkdir_p(dir)
      path = File.join(dir, "en.json")
      File.write(path, %({"title":"Hello {name}"}))
      File.write(File.join(dir, "fr.json"), "{")
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"type":"label","id":"label","locale_key":"title","text":"Source",
          "style":{"width":80,"height":24,"font_size":16}}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.context.commands.run("ui.reload_locales", "ui")
      mode.refresh
      driver.click(test_id: "ui-review")
      mode.refresh
      driver.click(test_id: "ui-locale")
      driver.click(test_id: "ui-locale:en")
      mode.refresh
      mode.canvas.issues.any? { |_, message| message.includes?("fr.json") }.should be_true
      mode.canvas.issues.any? { |_, message| message.includes?("title") }.should be_true
      frame = mode.canvas.frame || fail("Missing fallback preview")
      frame.elements.find!(&.[1].==("label"))[0][Garnet::UI::Caption].label.text.should eq("Source")
      File.write(path, {"title" => "This caption will overflow with a missing glyph \u{10FFFD}", "short" => "Yes"}.to_json)
      File.delete(File.join(dir, "fr.json"))
      driver.click(test_id: "ui-reload-locales")
      mode.refresh
      mode.canvas.issues.any? { |_, message| message.includes?("U+10FFFD") }.should be_true
      mode.canvas.issues.should contain({"label", "Text may overflow"})
      doc.tree.should eq(data)
      driver.click(test_id: "ui-section:Translations")
      mode.refresh
      driver.click(test_id: "ui-locale-key:short")
      mode.refresh
      doc.tree["root"]["locale_key"].as_s.should eq("short")
      mode.canvas.issues.any? { |_, message| message.includes?("glyph") }.should be_false
      mode.history(true)
      mode.refresh
      doc.tree.should eq(data)
    end
  end
end

describe "Workshop writing direction" do
  it "scales theme tokens, explicit and default text independently of viewport density" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"column","children":[
          {"id":"title","type":"label","text":"Settings","style":{"font_size":"lg"}},
          {"id":"hint","type":"rich_text","markup":"Select","style":{"font_size":12}},
          {"id":"next","type":"button","text":"Continue"}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review compare density density:200 text-size text-size].each { |key| click.call(key) }
      [mode.canvas, mode.comparison].each do |canvas|
        frame = canvas.frame || fail("No preview")
        frame.elements.find!(&.[1].==("title"))[0][Garnet::UI::Caption].label.size.should eq(30)
        frame.elements.find!(&.[1].==("hint"))[0][Garnet::UI::RichCaption].label.size.should eq(18)
        frame.elements.find!(&.[1].==("next"))[0][Garnet::UI::Caption].label.size.should eq(24)
      end
      mode.canvas.safe_bounds.width.should eq(480)
      mode.comparison.safe_bounds.width.should eq(390)
      %w[text-size text-size].each { |key| click.call(key) }
      (mode.canvas.frame || fail("No preview")).elements.find!(&.[1].==("title"))[0][Garnet::UI::Caption].label.size.should eq(20)
      doc.tree.should eq(data)
    end
  end

  it "keeps physical insets per device and rotates them with the matched preview" do
    design_screen do |driver, mode, doc|
      original = doc.tree.clone
      signature = mode.layout_signature
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      set = ->(side : String, value : String) {
        driver.click(test_id: "ui-inset:#{side}")
        driver.router.text_command(:select_all).should be_true
        driver.type(value).should be_true
      }
      %w[review safe insets compare].each { |key| click.call(key) }
      set.call("left", "10")
      set.call("right", "26")
      set.call("top", "41")
      set.call("bottom", "13")
      click.call("insets-apply")
      mode.layout_signature.should_not eq(signature)
      saved = mode.layout_state || fail("No workspace state")
      mode.canvas.safe_bounds.should eq(Garnet::Layout::Rect.new(10_f32, 41_f32, 924_f32, 486_f32))
      mode.comparison.safe_bounds.should eq(Garnet::Layout::Rect.new(0_f32, 47_f32, 390_f32, 763_f32))
      %w[rotate density density:200].each { |key| click.call(key) }
      expected = Garnet::Layout::Rect.new(6.5_f32, 5_f32, 243_f32, 462_f32)
      mode.canvas.safe_bounds.should eq(expected)
      mode.canvas.converted_size("screen", "width", true).should eq("100.0%")
      mode.canvas.converted_size("screen", "height", true).should eq("100.0%")
      (mode.canvas.frame || fail("Missing preview")).elements.find!(&.[1].==("screen"))[3].should eq(expected)
      mode.canvas.issues.should_not contain({"screen", "Outside safe bounds"})
      mode.context.commands.run("ui.compare_directions", "ui")
      mode.refresh
      mode.comparison.safe_bounds.should eq(expected)
      (mode.comparison.frame || fail("Missing comparison")).elements.find!(&.[1].==("screen"))[3].should eq(expected)
      set.call("left", "17")
      driver.press(:enter)
      mode.refresh
      mode.comparison.safe_bounds.x.should eq(8.5)
      click.call("rotate")
      mode.canvas.device_insets.bottom.should eq(8.5)
      click.call("insets-reset")
      mode.canvas.safe_bounds.x.should eq(20)
      mode.restore_layout_state(saved)
      mode.refresh
      mode.canvas.safe_bounds.x.should eq(5)
      click.call("safe")
      mode.canvas.safe_bounds.should eq(Garnet::Layout::Rect.new(0_f32, 0_f32, 480_f32, 270_f32))
      doc.tree.should eq(original)
    end
  end

  it "rejects malformed and oversized edge pairs without clipping the preview" do
    design_screen do |driver, mode, doc|
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[device:Phone review safe insets].each { |key| click.call(key) }
      original = mode.canvas.safe_bounds
      %w[-1 390 999999999999 x].each do |value|
        driver.click(test_id: "ui-inset:left")
        driver.router.text_command(:select_all)
        driver.type(value)
        click.call("insets-apply")
        mode.canvas.safe_bounds.should eq(original)
      end
      driver.click(test_id: "ui-inset:left")
      driver.router.text_command(:select_all)
      driver.type("387")
      %w[insets-apply density density:300].each { |key| click.call(key) }
      mode.canvas.safe_bounds.width.should eq(1)
      click.call("density")
      click.call("density:100")
      saved = mode.layout_state || fail("No workspace state")
      saved.as_h["device_insets"] = JSON.parse(%({"Phone":[20,0,370,0],"Desktop":[42,7,14,2],"Tablet":[1],"HD":[null,1,2,3]}))
      mode.restore_layout_state(saved)
      mode.refresh
      mode.canvas.safe_bounds.should eq(original)
      click.call("device:Desktop")
      mode.canvas.safe_bounds.x.should eq(42)
      data = JSON.parse(%({"schema":"garnet-ui-v1","root":{"id":"screen","type":"panel","style":{"width":905,"height":20}}}))
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      mode.canvas.issues.should contain({"screen", "Outside safe bounds"})
    end
  end

  it "mirrors only the selected language, including fallback and safe areas, without editing the document" do
    design_screen do |driver, mode, doc|
      project = mode.context.session.try(&.project) || fail("Missing project")
      dir = File.join(project.root, "locales")
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "en.json"), %({"start":"Start"}))
      File.write(File.join(dir, "ar.json"), %({"other":"Other"}))
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"column","style":{"width":300},"children":[
          {"id":"actions","type":"row","style":{"padding_start":15},"children":[
            {"id":"start","type":"button","locale_key":"start","text":"Go","style":{"width":70,"height":44}}]},
          {"id":"clock","type":"row","style":{"writing_direction":"ltr"},"children":[
            {"id":"tick","type":"panel","style":{"width":50,"height":20}}]}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.context.commands.run("ui.reload_locales", "ui")
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review compare safe locale locale:en compare-locale compare-locale:ar].each { |key| click.call(key) }
      x = ->(canvas : Garnet::Editor::UICanvas, id : String) {
        (canvas.frame || fail("Missing preview")).elements.find!(&.[1].==(id))[3].x
      }
      x.call(mode.canvas, "start").should eq(55)
      x.call(mode.comparison, "screen").should eq(90)
      x.call(mode.comparison, "start").should eq(305)
      x.call(mode.comparison, "tick").should eq(90)
      mode.comparison.issues.should contain({"start", "ar · Fallback for start"})
      %w[compare-locale compare-locale:direction:ltr].each { |key| click.call(key) }
      x.call(mode.comparison, "start").should eq(15)
      %w[compare-locale compare-locale:direction:auto].each { |key| click.call(key) }
      x.call(mode.comparison, "start").should eq(305)
      doc.tree.should eq(data)
    end
  end

  it "previews opposing directions at the same size without catalogs and persists only inspector edits" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"bar","type":"row","style":{"width":"100%"},"children":[
          {"id":"first","type":"panel","style":{"width":60,"height":24}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[review compare compare-locale compare-locale:direction:rtl compare-locale compare-locale:match].each { |key| click.call(key) }
      x = ->(canvas : Garnet::Editor::UICanvas) {
        (canvas.frame || fail("Missing preview")).elements.find!(&.[1].==("first"))[3].x
      }
      x.call(mode.canvas).should eq(0)
      x.call(mode.comparison).should eq(900)
      click.call("rotate")
      x.call(mode.comparison).should eq(480)
      doc.tree.should eq(data)
      click.call("writing_direction:ltr")
      doc.tree["root"]["style"]["writing_direction"].as_s.should eq("ltr")
      x.call(mode.comparison).should eq(0)
      mode.history(true)
      mode.refresh
      doc.tree.should eq(data)
      x.call(mode.comparison).should eq(480)
      %w[locale locale:direction:rtl].each { |key| click.call(key) }
      mode.context.commands.run("ui.compare_directions", "ui").should be_true
      mode.refresh
      x.call(mode.canvas).should eq(480)
      x.call(mode.comparison).should eq(0)
      doc.tree.should eq(data)
    end
  end

  it "uses resolved logical padding for overflow and unit conversion after localized style edits" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"column","style":{"width":400,"padding_start":40,"padding_end":20,"border":2},"children":[
          {"id":"caption","type":"label","text":"Unbroken","style":{"width":84,"height":25,"padding_start":78}},
          {"id":"half","type":"panel","style":{"width":"50%","height":22}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      mode.canvas.converted_size("half", "width", true).should eq("50.0%")
      mode.canvas.issues.should contain({"caption", "Text may overflow"})
      driver.click(test_id: "ui-node:caption")
      mode.refresh
      driver.click(test_id: "ui-section:Layout")
      mode.refresh
      driver.click(test_id: "ui-section:Constraints")
      mode.refresh
      driver.click(test_id: "ui-reset:padding_start")
      mode.refresh
      doc.tree["root"]["children"][0]["style"]["padding_start"]?.should be_nil
      mode.canvas.issues.should_not contain({"caption", "Text may overflow"})
    end
  end
end

describe "Workshop typography" do
  it "keeps multiline caption input enabled until its line breaks are removed" do
    design_screen do |driver, mode, doc|
      root = {id: "notes", type: "text_field", text: "Port\nPier", multiline: true}
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      driver.click(test_id: "ui-multiline")
      mode.refresh
      doc.tree["root"]["multiline"].as_bool.should be_true
      driver.click(test_id: "ui-field:text")
      driver.router.text_command(:select_all)
      driver.type("Port")
      driver.click(test_id: "ui-multiline")
      mode.refresh
      doc.tree["root"]["multiline"].as_bool.should be_false
      doc.tree["root"]["text"].should eq("Port")
    end
  end

  it "edits a multiline caption override without changing its component" do
    design_screen do |driver, mode, doc|
      caption = {id: "title", type: "label", text: "Departure\nPier 3"}
      screen = {schema: "garnet-ui-v1", components: {notice: {root: caption}},
                root: {id: "card", type: "instance", component: "notice"}}
      doc.apply_json([JSON.parse({op: "replace_document", value: screen}.to_json)])
      mode.refresh
      %w[section:Appearance section:Layout section:Component].each do |key|
        driver.click(test_id: "ui-#{key}")
        mode.refresh
      end
      driver.refresh.find(test_id: "ui-field:override:title").size.should eq(1)
      driver.click(test_id: "ui-field:override:title")
      driver.router.text_command(:select_all)
      driver.type("Arrival\nPier 4")
      driver.press(:enter)
      mode.refresh
      doc.tree["root"]["overrides"]["title"]["text"].should eq("Arrival\nPier 4")
      doc.tree["components"]["notice"]["root"]["text"].should eq(caption[:text])
    end
  end

  it "edits multiline caption markup with Shift+Enter and commits one undo step on Enter" do
    design_screen do |driver, mode, doc|
      source = "<b>Next sailing</b>"
      root = {id: "screen", type: "column", children: [
        {id: "routes", type: "rich_text", markup: source, style: {width: 240, height: 100}},
      ]}
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      driver.click(test_id: "ui-node:routes")
      mode.refresh
      revision = doc.revision
      driver.click(test_id: "ui-field:markup")
      driver.router.text_command(:document_end)
      driver.press(:enter, Garnet::Input::Modifiers::Shift)
      driver.type("<link=port>Port Solis</link>")
      doc.revision.should eq(revision)
      driver.press(:enter)
      mode.refresh
      doc.tree["root"]["children"][0]["markup"].should eq("#{source}\n<link=port>Port Solis</link>")
      mode.history(true)
      mode.refresh
      doc.tree["root"]["children"][0]["markup"].should eq(source)
    end
  end

  it "opens an existing multiline caption and commits pasted labels on blur" do
    design_screen do |driver, mode, doc|
      root = {id: "notice", type: "label", text: "Port Solis\nPier 3"}
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      driver.refresh.find(test_id: "ui-field:text").size.should eq(1)
      driver.click(test_id: "ui-field:text")
      driver.router.text_command(:select_all)
      driver.type("Baloa\nPier 4")
      driver.click(test_id: "ui-field:id")
      mode.refresh
      doc.tree["root"]["text"].should eq("Baloa\nPier 4")
    end
  end

  it "edits a caption's line policy and preserves it across text patches and undo" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"column","children":[
          {"id":"caption","type":"label","text":"Chart of the southern archipelago","style":{"width":126,"height":48,"padding_start":5}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[node:caption section:Layout section:Content section:Typography text_align:center text_direction:rtl text_wrap:break_word].each { |key| click.call(key) }
      driver.click(test_id: "ui-field:max_lines")
      driver.type("1")
      driver.press(:enter)
      mode.refresh
      style = doc.tree["root"]["children"][0]["style"]
      style["text_align"].should eq("center")
      style["text_direction"].should eq("rtl")
      style["text_wrap"].should eq("break_word")
      style["max_lines"].as_f.should eq(1)
      mode.canvas.issues.should contain({"caption", "Text shortened to fit the line limit"})
      lines = mode.canvas.text_guides("caption")
      lines.size.should eq(1)
      lines.first[0].should be >= 5
      lines.first[1].should be > 0
      lines.first[2].should be <= 121
      click.call("guides")
      driver.refresh
      doc.apply_json([JSON.parse({op: "update_node", id: "caption", values: {text: "Map"}}.to_json)])
      mode.refresh
      mode.canvas.issues.should_not contain({"caption", "Text shortened to fit the line limit"})
      mode.canvas.text_guides("caption").first[0].should be > 30
      click.call("reset:text_align")
      doc.tree["root"]["children"][0]["style"]["text_align"]?.should be_nil
      mode.history(true)
      mode.refresh
      doc.tree["root"]["children"][0]["style"]["text_align"].should eq("center")
    end
  end
end

describe "Caption guides" do
  it "reserves the leading switch indicator and follows the selected project face" do
    builder_project do |_, _, mode|
      family = mode.context.font
      Garnet::UI::Declarative::FontLibrary.register("Workshop headings", family)
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"controls","type":"column","children":[
          {"id":"start","type":"switch","text":"Map","style":{"width":240,"height":40,"font_family":"Workshop headings"}},
          {"id":"end","type":"switch","text":"Map","style":{"width":240,"height":40,"writing_direction":"rtl"}}]}}
        JSON
      mode.canvas.mount(data, Garnet::UI::Theme.dark, mode.context, {} of String => String, "Desktop")
      mode.canvas.text_guides("start").first[0].should be_close(34.8, 0.01)
      mode.canvas.text_guides("end").first[0].should eq(0)
    end
  end
end

describe "UI command inspector" do
  it "edits, resets, traces and reloads typed game commands" do
    buy = Garnet::UI::Declarative::CommandDefinition.new("Shop.buy", [
      Garnet::UI::Declarative::WidgetProperty.integer("quantity", 1, minimum: 1, maximum: 5),
      Garnet::UI::Declarative::WidgetProperty.choice("currency", "gold", %w[gold silver]),
      Garnet::UI::Declarative::WidgetProperty.boolean("gift", false),
    ])
    Garnet::UI::Declarative::ModelSchema.register("review.shop", {"caption" => "text"}, ["Leave"], definitions: {"Buy" => buy})
    design_screen do |driver, mode, doc|
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      data = JSON.parse(%({"schema":"garnet-ui-v1","model":"review.shop","root":{"id":"checkout","type":"button","text":"Buy","bind":"caption","style":{"width":180,"height":54}}}))
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      %w[section:Appearance section:Layout section:Content section:Bindings use:action:Buy].each { |id| click.call(id) }
      labels = driver.refresh.accessibility.map(&.label)
      labels.should contain("Handler · Shop.buy")
      labels.should_not contain("No compatible sources yet")
      set = ->(text : String) {
        driver.click(test_id: "ui-field:argument:quantity")
        driver.router.text_command(:select_all)
        driver.type(text)
        driver.press(:enter)
        mode.refresh
      }
      revision = doc.revision
      set.call("6")
      doc.revision.should eq(revision)
      set.call("3")
      click.call("argument:currency:silver")
      click.call("argument:gift")
      click.call("reset:argument:gift")
      doc.tree["root"]["arguments"]["gift"]?.should be_nil
      click.call("use:action:Leave")
      doc.tree["root"]["arguments"]?.should be_nil
      mode.history(true)
      mode.refresh
      doc.tree["root"]["arguments"]["quantity"].as_i.should eq(3)
      mode.save
      session = mode.context.session || fail("Missing session")
      file = session.document(mode.active_reference || fail("Missing screen"))
      saved = Garnet::UI::Declarative::Document.from_json(File.read(file.path))
      saved.validate_bindings!
      saved.root.attributes["arguments"]["currency"].as_s.should eq("silver")
      click.call("test")
      click.call("trace")
      click_preview_widget(driver, mode, "checkout")
      trace = mode.canvas.trace || fail("Expected command trace")
      actions = trace.samples.flat_map(&.actions)
      actions.size.should eq(1)
      actions.first.should contain("Shop.buy")
      actions.first.should contain(%("quantity":3))
      actions.first.should contain(%("gift":false))
      schema = Garnet::Editor::UIDocumentType.new("ui").document_schema(Garnet::SceneData::Registry.new)
      command = schema["x-models"]["review.shop"]["definitions"]["Buy"]
      command["destination"].as_s.should eq("Shop.buy")
      command["arguments"]["quantity"]["maximum"].as_f.should eq(5)
    end
  end

  it "keeps bad command arguments inspectable and blocks saving even without a model" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(%({"schema":"garnet-ui-v1","root":{"id":"bad","type":"button","text":"Go","action":"Go","arguments":{"count":2}}}))
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      mode.canvas.frame.should_not be_nil
      expect_raises(Garnet::SceneData::Error, /registered model/) { doc.validate }
      doc.metadata["binding_issues"][0]["id"].as_s.should eq("bad")
      mode.canvas.toggle_test
      mode.refresh
      click_preview_widget(driver, mode, "bad")
      mode.canvas.action.should be_nil
    end
  end
end

describe "Workshop progress warnings" do
  it "edits a percentage and color, rejects invalid thresholds and restores normal fill on reset" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(%({"schema":"garnet-ui-v1","root":{"id":"health","type":"progress","value":0.2,"style":{"width":240,"height":18,"foreground":"#00ff00"}}}))
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      fill = -> {
        driver.refresh
        frame = mode.canvas.frame || fail("Missing preview")
        frame.elements.find!(&.[1].==("health"))[0][Garnet::UI::Foreground].color
      }
      set = ->(key : String, text : String) {
        driver.click(test_id: "ui-field:#{key}")
        driver.router.text_command(:select_all)
        driver.type(text)
        driver.press(:enter)
        mode.refresh
      }
      fill.call.should eq(Garnet::Color.hex(0x00ff00))
      revision = doc.revision
      set.call("warning_below_percent", "150")
      doc.revision.should eq(revision)
      set.call("warning_below_percent", "25")
      doc.tree["root"]["warning_below_percent"].as_f.should eq(25)
      set.call("warning_color", "#ff0000")
      fill.call.should eq(Garnet::Color.hex(0xff0000))
      driver.click(test_id: "ui-swatch:warning_color")
      mode.refresh
      driver.click(test_id: "ui-token:warning_color:primary")
      mode.refresh
      doc.tree["root"]["warning_color"].as_s.should eq("primary")
      mode.history(true)
      mode.refresh
      fill.call.should eq(Garnet::Color.hex(0xff0000))
      driver.click(test_id: "ui-reset:warning_below_percent")
      mode.refresh
      fill.call.should eq(Garnet::Color.hex(0x00ff00))
    end
  end
end

describe "Workshop staged settings" do
  it "shows the selected scenario in Bindings and restores it when an override is reset" do
    form = Garnet::UI::Declarative::FormDefinition.new([
      Garnet::UI::Declarative::WidgetProperty.text("player", "Koa"),
    ])
    Garnet::UI::Declarative::ModelSchema.register("studio.profiles", {} of String => String,
      form: form, scenarios: {"Missing name" => {"player" => ""}, "Guest" => {"player" => "Nerea"}})
    design_screen do |driver, mode, doc|
      data = JSON.parse(%({"schema":"garnet-ui-v1","model":"studio.profiles","root":{"id":"name","type":"text_field","bind":"player","style":{"width":220,"height":40}}}))
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      revision = doc.revision
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[section:Appearance section:Layout section:Content section:Bindings review scenario].each { |key| click.call(key) }
      check = ->(expected : String, overridden : Bool) {
        preview = mode.canvas.preview_data || fail("Missing preview")
        preview.values["player"].read.should eq(expected)
        controls = driver.refresh.accessibility
        controls.find!(&.test_id.==("ui-field:data:bind")).value.should eq(expected)
        controls.find!(&.test_id.==("ui-reset:data:bind")).enabled.should eq(overridden)
      }
      check.call("", false)
      click.call("scenario")
      check.call("Nerea", false)
      driver.click(test_id: "ui-field:data:bind")
      driver.router.text_command(:select_all)
      driver.type("Mara")
      driver.press(:enter)
      mode.refresh
      check.call("Mara", true)
      click.call("reset:data:bind")
      check.call("Nerea", false)
      click.call("scenario")
      check.call("Koa", false)
      doc.revision.should eq(revision)
    end
  end

  it "traces Apply and Cancel on a private draft and resets it on leaving Test" do
    form = Garnet::UI::Declarative::FormDefinition.new([
      Garnet::UI::Declarative::WidgetProperty.boolean("audio", true),
      Garnet::UI::Declarative::WidgetProperty.text("profile", "Koa"),
      Garnet::UI::Declarative::WidgetProperty.choice("mode", "Window", %w[Window Full]),
    ]) { |values| "Choose a name" if values["profile"].as_s.blank? }
    Garnet::UI::Declarative::ModelSchema.register("studio.settings", {} of String => String, form: form)
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","model":"studio.settings","root":{"id":"screen","type":"column","style":{"width":320,"height":300},"children":[
          {"id":"audio","type":"checkbox","bind":"audio","text":"Music","style":{"height":40}},
          {"id":"apply","type":"button","text":"Apply","action":"Apply","bind_enabled":"form.can_apply","style":{"height":40}},
          {"id":"cancel","type":"button","text":"Cancel","action":"Cancel","style":{"height":40}},
          {"id":"error","type":"label","bind":"form.error","style":{"height":40}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      revision = doc.revision
      %w[test trace].each { |id| driver.click(test_id: "ui-#{id}"); mode.refresh }
      preview = mode.canvas.preview_data || fail("Missing form preview")
      flags = preview.model.flags
      flags["audio"].read.should be_true
      flags["form.can_apply"].read.should be_false
      click_preview_widget(driver, mode, "audio")
      flags["form.can_apply"].read.should be_true
      click_preview_widget(driver, mode, "cancel")
      flags["audio"].read.should be_true
      click_preview_widget(driver, mode, "audio")
      preview.values["profile"].write(" ")
      flags["form.can_apply"].read.should be_false
      preview.values["form.error"].read.should eq("Choose a name")
      preview.values["profile"].write("Bram")
      click_preview_widget(driver, mode, "apply")
      flags["form.dirty"].read.should be_false
      flags["audio"].read.should be_false
      trace = mode.canvas.trace || fail("Expected form trace")
      trace.samples.flat_map(&.actions).should eq(["Cancel", "Apply"])
      trace.samples.any?(&.changes.has_key?("audio")).should be_true
      trace.samples.to_s.should_not contain("Bram")
      driver.click(test_id: "ui-test")
      mode.refresh
      fresh = mode.canvas.preview_data || fail("Missing design preview")
      fresh.model.flags["audio"].read.should be_true
      doc.revision.should eq(revision)
      schema = Garnet::Editor::UIDocumentType.new("ui").document_schema(Garnet::SceneData::Registry.new)
      schema["x-models"]["studio.settings"]["form"]["mode"]["enum"].as_a.map(&.as_s).should eq(%w[Window Full])
    end
  end
end

private def create_component_screen(ws, mode, name)
  id = mode.create("ui", name) || fail "Could not create #{name}"
  deadline = Time.instant + 8.seconds
  until mode.active_reference == id || Time.instant > deadline
    ws.frame(1420_f32, 980_f32)
    sleep 10.milliseconds
  end
  mode.active_reference.should eq(id)
  id
end

describe "Project UI components" do
  it "reviews a link, preserves local text, then updates both screens in one reversible transaction" do
    builder_project do |ws, session, mode|
      driver = Garnet::UI::TestDriver.new(mode.view, 1420_f32, 980_f32)
      source = create_component_screen(ws, mode, "library")
      library = session.document(source)
      component = JSON.parse(%({"root":{"id":"label","type":"label","text":"Guest"}}))
      screen = library.document.tree
      screen.as_h["components"] = JSON::Any.new({"member" => component})
      library.document.apply_json([JSON.parse({op: "replace_document", value: screen}.to_json)])
      library.save
      targets = %w[party squad].map do |name|
        id = create_component_screen(ws, mode, name)
        file = session.document(id)
        if name == "party"
          %w[Appearance Layout Content Component].each do |part|
            driver.click(test_id: "ui-section:#{part}")
            mode.refresh
          end
        end
        driver.click(test_id: "ui-project-components")
        mode.refresh
        driver.click(test_id: "ui-link:#{source}:member")
        mode.refresh
        file.document.tree["components"]?.should be_nil
        driver.click(test_id: "ui-apply-links")
        mode.refresh
        driver.click(test_id: "ui-instance:member")
        mode.refresh
        file.document.tree["root"]["children"][0]["component"].should eq("member")
        file.save
        id
      end
      first = session.document(targets.first).document
      first.apply_json([JSON.parse(%({"op":"update_node","id":"member","values":{"overrides":{"label":{"text":"Nerea"}}}}))])
      mode.open_asset(source)
      mode.refresh
      library = session.document(source) # Importing the screens reopens the library.
      component["root"].as_h["text"] = JSON::Any.new("Adventurer")
      library.document.apply_json([JSON.parse({op: "replace_document", value: screen}.to_json)])
      library.save
      problems = ws.mode_context.asset_problems.select(&.code.==("stale_ui_component"))
      problems.compact_map(&.asset).sort!.should eq(targets.sort)
      mode.refresh
      driver.click(test_id: "ui-project-components")
      mode.refresh
      driver.click(test_id: "ui-update-consumers")
      mode.refresh
      driver.refresh.accessibility.map(&.label).should contain("member · label · text")
      driver.refresh.accessibility.map(&.label).should contain("Guest → Adventurer")
      driver.refresh.accessibility.map(&.label).should contain("ui.party · includes unsaved edits")
      driver.click(test_id: "ui-apply-links")
      mode.refresh
      targets.each do |id|
        session.document(id).document.tree["components"]["member"]["root"]["text"].should eq("Adventurer")
      end
      first.tree["root"]["children"][0]["overrides"]["label"]["text"].should eq("Nerea")
      driver.click(test_id: "ui-undo-links")
      mode.refresh
      targets.each do |id|
        session.document(id).document.tree["components"]["member"]["root"]["text"].should eq("Guest")
      end
      ws.redo_transaction.should_not be_nil
      session.save_all
      ws.mode_context.asset_problems.select(&.code.==("stale_ui_component")).should be_empty
      targets.each do |id|
        JSON.parse(File.read(session.document(id).path))["components"]["member"]["root"]["text"].should eq("Adventurer")
      end

      # An external tool rebuilt the layer without the original stable key.
      component["root"].as_h["id"] = JSON::Any.new("replacement")
      library.document.apply_json([JSON.parse({op: "replace_document", value: screen}.to_json)])
      library.save
      mode.refresh
      driver.click(test_id: "ui-project-components")
      mode.refresh
      driver.click(test_id: "ui-update-consumers")
      mode.refresh
      driver.refresh.accessibility.map(&.test_id).should_not contain("ui-apply-links")
      driver.click(test_id: "ui-retarget:member:label:replacement")
      mode.refresh
      first.tree["root"]["children"][0]["overrides"]["label"]["text"].should eq("Nerea")
      driver.click(test_id: "ui-apply-links")
      mode.refresh
      first.tree["root"]["children"][0]["overrides"]["replacement"]["text"].should eq("Nerea")
      driver.click(test_id: "ui-save-links")
      mode.refresh
      targets.each { |id| session.document(id).dirty?.should be_false }
      mode.open_asset(targets.first)
      mode.refresh
      driver.click(test_id: "ui-node:member")
      mode.refresh
      driver.click(test_id: "ui-edit-source")
      mode.refresh
      mode.active_reference.should eq(source)
      mode.selected.should eq("replacement")
    end
  end
end

describe "Component update review" do
  it "blocks an external edit before changing any of the reviewed screens" do
    builder_project do |ws, session, mode|
      source = create_component_screen(ws, mode, "shared")
      first = create_component_screen(ws, mode, "one")
      second = create_component_screen(ws, mode, "two")
      file = session.document(source)
      data = file.document.tree
      data.as_h["components"] = JSON.parse(%({"title":{"root":{"type":"label","id":"name","text":"Player"}}}))
      file.document.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      file.save
      review = Garnet::Editor::UIComponentReview.new(session, source)
      review.review(first, ["title"])
      review.review(second, ["title"])
      destination = session.document(second)
      File.write(destination.path, File.read(destination.path) + "\n")
      expect_raises(IO::Error, /changed on disk/) { review.apply(ws) }
      session.document(first).dirty?.should be_false
      destination.dirty?.should be_false
    end
  end
end

describe "Workshop coordinated motion" do
  it "scrubs the complete screen, reverses from the playhead and authors layout and fill curves" do
    design_screen do |driver, mode, doc|
      screen = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"page","type":"row","children":[
          {"id":"drawer","type":"panel","style":{"width":120,"height":40,"background":"surface"},
            "motion":{"tracks":{"x":[{"time":0,"value":30},{"time":2,"value":0}]}}},
          {"id":"next","type":"button","text":"More","style":{"width":80,"height":40},
            "motion":{"tracks":{"opacity":[{"time":0,"value":0},{"time":3,"value":1}]}}}
        ]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: screen}.to_json)])
      mode.refresh
      %w[node:drawer section:Appearance section:Layout motion motion-all motion-start].each do |key|
        driver.click(test_id: "ui-#{key}")
        mode.refresh
      end
      all = driver.refresh.accessibility.find!(&.test_id.==("ui-motion-all"))
      text = Garnet::UI::Label.new("All widgets", mode.context.font, 11_f32)
      all.bounds.width.should be_close(text.paragraph(1024_f32).width.ceil + 14, 0.01)
      frame = mode.canvas.frame || fail "No motion preview"
      players = frame.elements.compact_map { |entry| entry[0][Garnet::UI::Motion]?.try(&.player) }
      players.map(&.time).should eq([0.0, 0.0])
      driver.click(test_id: "ui-motion-end")
      mode.refresh
      players.map(&.time).should eq([2.0, 3.0])
      driver.click(test_id: "ui-motion-reverse")
      mode.refresh
      mode.refresh
      players.last.time.should be < 3.0
      driver.click(test_id: "ui-motion-play")
      mode.refresh
      players.last.time.should be > 2.0
      doc.tree.should eq(screen)
      driver.click(test_id: "ui-motion-start")
      mode.refresh
      driver.click(test_id: "ui-motion-layout")
      mode.refresh
      driver.click(test_id: "ui-motion-key:width")
      mode.refresh
      tracks = doc.tree["root"]["children"][0]["motion"]["tracks"]
      tracks["width"][1]["value"].as_f.should eq(120.0)
      tracks["width"][1]["time"].as_f.should eq(2.0)
      driver.click(test_id: "ui-motion-transform")
      mode.refresh
      driver.click(test_id: "ui-motion-key:fill")
      mode.refresh
      driver.click(test_id: "ui-swatch:fill_color")
      mode.refresh
      driver.click(test_id: "ui-token:fill_color:primary")
      mode.refresh
      doc.tree["root"]["children"][0]["motion"]["fill_color"].should eq("primary")
      mode.history(true)
      mode.refresh
      doc.tree["root"]["children"][0]["motion"]["fill_color"]?.should be_nil
    end
  end
end

describe "Workshop recovery" do
  it "restores an unsubmitted multiline caption without flattening its markup" do
    design_screen do |driver, mode, doc|
      session = mode.context.session || fail("No session")
      ref = mode.active_reference || fail("No screen")
      root = {id: "routes", type: "rich_text", markup: "Tickets"}
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      driver.click(test_id: "ui-field:markup")
      driver.router.text_command(:select_all)
      draft = "<b>Departure</b>\n<link=port>Port Solis</link>"
      driver.type(draft)
      mode.checkpoint
      doc.tree["root"]["markup"].should eq("Tickets")
      dir = session.project.root
      reopen_builder(dir, File.join(dir, "assets/main.scene.json")) do |_, next_session, reopened|
        fresh = Garnet::UI::TestDriver.new(reopened.view, 1420_f32, 980_f32)
        fresh.click(test_id: "ui-recover")
        reopened.refresh
        fresh.refresh.find(test_id: "ui-recovered-text").size.should eq(1)
        fresh.click(test_id: "ui-recover-field")
        reopened.refresh
        next_session.document(ref).document.tree["root"]["markup"].should eq(draft)
      end
    end
  end

  it "recovers an unsubmitted inspector edit after interruption without replacing a newer screen" do
    design_screen do |driver, mode, doc|
      session = mode.context.session || fail("No session")
      ref = mode.active_reference || fail("No screen")
      file = session.document(ref)
      driver.click(test_id: "ui-add:button")
      mode.refresh
      driver.click(test_id: "ui-field:width")
      driver.router.text_command(:select_all)
      driver.type("177")
      before = doc.tree
      mode.refresh
      sleep 1100.milliseconds
      mode.refresh
      doc.tree.should eq(before)
      external = JSON.parse(File.read(file.path))
      external["root"].as_h["id"] = JSON::Any.new("external")
      File.write(file.path, external.to_json)
      root = session.project.root
      reopen_builder(root, File.join(root, "assets/main.scene.json")) do |ws, next_session, reopened|
        fresh = Garnet::UI::TestDriver.new(reopened.view, 1420_f32, 980_f32)
        fresh.refresh.find(test_id: "ui-recover-copy").size.should eq(1)
        fresh.click(test_id: "ui-recover-copy")
        deadline = Time.instant + 8.seconds
        until reopened.active_reference != ref || Time.instant > deadline
          ws.frame(1420_f32, 980_f32)
          sleep 10.milliseconds
        end
        copy = next_session.document(reopened.active_reference || fail("Missing copy"))
        copy.path.should_not eq(file.path)
        fresh.click(test_id: "ui-recover-field")
        reopened.refresh
        copy.document.tree["root"]["children"][0]["style"]["width"].as_f.should eq(177)
        reopened.save
        File.read(file.path).should eq(external.to_json)
        JSON.parse(File.read(copy.path))["root"]["children"][0]["style"]["width"].as_f.should eq(177)
      end
    end
  end

  it "restores a draft in one undo and removes the checkpoint on save" do
    design_screen do |driver, mode, _|
      session = mode.context.session || fail("No session")
      ref = mode.active_reference || fail("No screen")
      driver.click(test_id: "ui-add:button")
      mode.refresh
      mode.deactivated
      root = session.project.root
      reopen_builder(root, File.join(root, "assets/main.scene.json")) do |_, next_session, reopened|
        fresh = Garnet::UI::TestDriver.new(reopened.view, 1420_f32, 980_f32)
        fresh.refresh.find(test_id: "ui-recover").size.should eq(1)
        fresh.click(test_id: "ui-recover")
        reopened.refresh
        file = next_session.document(ref)
        file.dirty?.should be_true
        reopened.history(true)
        file.dirty?.should be_false
        reopened.history(false)
        reopened.save
        file.dirty?.should be_false
        Dir.children(File.join(root, ".garnet", "recovery", "ui")).should be_empty
      end
    end
  end
end

describe "Workshop recovery cleanup" do
  it "does not reoffer a field committed by Save with keyboard focus still in the input" do
    design_screen do |driver, mode, _|
      session = mode.context.session || fail("No session")
      root = session.project.root
      driver.click(test_id: "ui-field:width")
      driver.router.text_command(:select_all)
      driver.type("320")
      mode.checkpoint
      dir = File.join(root, ".garnet", "recovery", "ui")
      Dir.children(dir).size.should eq(1)
      mode.save
      Dir.children(dir).should be_empty
      reopen_builder(root, File.join(root, "assets/main.scene.json")) do |_, _, reopened|
        fresh = Garnet::UI::TestDriver.new(reopened.view, 1420_f32, 980_f32)
        fresh.refresh.find(test_id: "ui-recover").should be_empty
      end
    end
  end

  it "preserves a damaged snapshot and continues protecting subsequent edits" do
    design_screen do |driver, mode, _|
      session = mode.context.session || fail("No session")
      root = session.project.root
      driver.click(test_id: "ui-add:button")
      mode.refresh
      mode.checkpoint
      dir = File.join(root, ".garnet", "recovery", "ui")
      broken = File.join(dir, Dir.children(dir).first)
      File.write(broken, "{")
      reopen_builder(root, File.join(root, "assets/main.scene.json")) do |_, _, reopened|
        fresh = Garnet::UI::TestDriver.new(reopened.view, 1420_f32, 980_f32)
        fresh.click(test_id: "ui-add:button")
        reopened.refresh
        reopened.checkpoint
        File.read(broken).should eq("{")
        Dir.children(dir).size.should eq(2)
      end
    end
  end
end

describe "Workshop recovery after other save paths" do
  it "skips drafts already saved through the session while another mode is active" do
    design_screen do |driver, mode, _|
      session = mode.context.session || fail("No session")
      driver.click(test_id: "ui-add:button")
      mode.refresh
      mode.deactivated
      session.save_all
      root = session.project.root
      reopen_builder(root, File.join(root, "assets/main.scene.json")) do |_, _, reopened|
        fresh = Garnet::UI::TestDriver.new(reopened.view, 1420_f32, 980_f32)
        fresh.refresh.find(test_id: "ui-recover-copy").should be_empty
        fresh.refresh.find(test_id: "ui-recover").should be_empty
      end
    end
  end

  it "checkpoints a refused save immediately and protects a newer draft from stale discard" do
    design_screen do |driver, mode, _|
      session = mode.context.session || fail("No session")
      root = session.project.root
      file = session.document(mode.active_reference || fail("No screen"))
      external = File.read(file.path) + "\n"
      File.write(file.path, external)
      driver.click(test_id: "ui-add:button")
      mode.refresh
      mode.save
      File.read(file.path).should eq(external)
      reopen_builder(root, File.join(root, "assets/main.scene.json")) do |_, _, reopened|
        fresh = Garnet::UI::TestDriver.new(reopened.view, 1420_f32, 980_f32)
        fresh.refresh.find(test_id: "ui-recover-copy").size.should eq(1)
        dir = File.join(root, ".garnet", "recovery", "ui")
        path = File.join(dir, Dir.children(dir).first)
        newer = File.read(path) + "\n"
        File.write(path, newer)
        fresh.click(test_id: "ui-discard-draft")
        reopened.refresh
        File.read(path).should eq(newer)
      end
    end
  end
end

private def image_screen(&)
  builder_project do |ws, session, mode|
    texture = Garnet::Graphics::Texture.new(Garnet::Graphics::Image.new(80, 60, Bytes.new(80*60*4, 255_u8)))
    ws.image_loader = ->(_path : String) : Garnet::Graphics::Texture? { texture }
    File.write(File.join(session.database.root, "atlas.png"), "fixture")
    session.add_asset("tex.atlas", "texture", "atlas.png")
    deadline = Time.instant + 8.seconds
    while session.refreshing? && Time.instant < deadline
      ws.frame(1420_f32, 980_f32)
      sleep 10.milliseconds
    end
    ref = create_component_screen(ws, mode, "picture")
    file = session.document(ref)
    data = JSON.parse(%({"schema":"garnet-ui-v1","root":{"type":"image","id":"frame","source":"tex.atlas","style":{"width":180,"height":120}}}))
    file.document.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
    mode.refresh
    driver = Garnet::UI::TestDriver.new(mode.view, 1420_f32, 980_f32)
    yield driver, mode, file
  end
end

describe "Workshop image editing" do
  it "drags to source pixels, applies asymmetric guides and restores history without changing the texture" do
    image_screen do |driver, mode, file|
      doc = file.document
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      box = driver.refresh.accessibility.find!(&.test_id.==("ui-image-source")).bounds
      scale = {(box.width - 20)/80, (box.height - 20)/60}.min
      x = box.x + box.width / 2 - 40 * scale
      y = box.y + box.height / 2 - 30 * scale
      revision = doc.revision
      driver.router.move(x, y)
      driver.router.down
      driver.router.move(x + 6*scale, y + 3*scale)
      driver.router.move(x + 12*scale, y + 8*scale)
      mode.refresh
      doc.revision.should eq(revision)
      driver.router.up
      mode.refresh
      doc.revision.should eq(revision + 1)
      crop = JSON.parse(%({"x":12,"y":8,"width":68,"height":52}))
      doc.tree["root"]["crop"].should eq(crop)
      click.call("image-slices")
      driver.refresh.accessibility.find!(&.test_id.==("ui-image-source")).bounds.should eq(box)
      driver.router.move(x + 12*scale, y + 34*scale)
      driver.router.down
      driver.router.move(x + 19*scale, y + 34*scale)
      driver.router.up
      mode.refresh
      doc.tree["root"]["slice"]["left"].as_i.should eq(7)
      driver.click(test_id: "ui-field:slice:top")
      driver.router.text_command(:select_all)
      driver.type("5")
      mode.save
      mode.refresh
      saved = JSON.parse(File.read(file.path))["root"]
      saved["slice"]["top"].as_i.should eq(5)
      saved["crop"].should eq(crop)
      click.call("image-reset")
      doc.tree["root"]["slice"]?.should be_nil
      doc.tree["root"]["crop"].should eq(crop)
      mode.history(true)
      mode.refresh
      doc.tree["root"].should eq(saved)
      File.read(File.join(File.dirname(File.dirname(file.path)), "atlas.png")).should eq("fixture")
    end
  end

  it "rejects invalid numeric input and bounds crop edits to the current texture" do
    image_screen do |driver, mode, file|
      doc = file.document
      revision = doc.revision
      driver.click(test_id: "ui-field:crop:width")
      driver.router.text_command(:select_all)
      driver.type("81")
      driver.press(:enter)
      mode.refresh
      doc.revision.should eq(revision)
      driver.click(test_id: "ui-field:crop:width")
      driver.router.text_command(:select_all)
      driver.type("32")
      driver.press(:enter)
      mode.refresh
      doc.tree["root"]["crop"]["width"].as_i.should eq(32)
      driver.click(test_id: "ui-reset:crop:width")
      mode.refresh
      doc.tree["root"]["crop"]["width"].as_i.should eq(80)
      driver.click(test_id: "ui-image-reset")
      mode.refresh
      doc.tree["root"]["crop"]?.should be_nil
    end
  end
end

describe "Workshop image editing gestures" do
  it "moves a crop inside the image, respects fixed borders, and cancels without an edit" do
    image_screen do |driver, mode, file|
      doc = file.document
      doc.apply_json([JSON.parse(%({"op":"update_node","id":"frame","values":{"crop":{"x":10,"y":10,"width":40,"height":30},"slice":5}}))])
      mode.refresh
      box = driver.refresh.accessibility.find!(&.test_id.==("ui-image-source")).bounds
      scale = {(box.width - 20)/80, (box.height - 20)/60}.min
      x = box.x + box.width / 2 - 40 * scale
      y = box.y + box.height / 2 - 30 * scale
      revision = doc.revision
      drag_crop = -> {
        driver.router.move(x + 30*scale, y + 25*scale)
        driver.router.down
        driver.router.move(x + 90*scale, y + 55*scale)
      }
      drag_crop.call
      driver.router.blur
      driver.refresh
      doc.revision.should eq(revision)
      drag_crop.call
      driver.router.up
      mode.refresh
      doc.tree["root"]["crop"].should eq(JSON.parse(%({"x":40,"y":30,"width":40,"height":30})))
      driver.refresh
      driver.router.move(x + 40*scale, y + 30*scale)
      driver.router.down
      driver.router.move(x + 79*scale, y + 59*scale)
      driver.router.up
      mode.refresh
      doc.tree["root"]["crop"].should eq(JSON.parse(%({"x":70,"y":50,"width":10,"height":10})))
      doc.tree["root"]["slice"].as_i.should eq(5)
    end
  end
end

describe "Workshop reading order" do
  it "pages large snapshots and shows only the active dialog after a Test transition" do
    design_screen do |driver, mode, doc|
      buttons = Array.new(12) do |index|
        {type: "button", id: "item#{index}", text: "Option #{index}", navigate: "dialog", initial_focus: index.zero?, style: {height: 32, width: 160}}
      end
      home = {type: "column", id: "home", children: buttons}
      dialog = {type: "column", id: "dialog", modal: true, children: [{type: "button", id: "cancel", text: "Cancel", navigate: "back", style: {height: 44, width: 160}}]}
      root = {type: "stack", id: "menu", children: [home, dialog]}
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      rows = -> { driver.refresh.accessibility.select(&.test_id.try(&.starts_with?("ui-reading-row:"))) }
      click.call("review")
      click.call("section:Reading order")
      click.call("reading-next")
      rows.call.last.label.to_s.should contain("Option 11")
      click.call("test")
      driver.refresh
      driver.press(:enter).should be_true
      mode.refresh
      rows.call.map(&.label).should eq(["1   dialog · Dialog", "2   Cancel · Button"])
    end
  end

  it "reviews the mounted names, edits order without moving layers and restores it on undo" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","children":[
          {"type":"button","id":"start","text":"Go","accessible_name":"Begin voyage","style":{"width":160,"height":48}},
          {"type":"button","id":"help","text":"Help","style":{"width":160,"height":48,"enabled":false}},
          {"type":"button","id":"off","text":"Hidden","style":{"visible":false}}]}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
      mode.refresh
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      rows = -> { driver.refresh.accessibility.select(&.test_id.try(&.starts_with?("ui-reading-row:"))) }
      click.call("review")
      click.call("section:Reading order")
      rows.call.map(&.test_id).should eq(%w[ui-reading-row:1 ui-reading-row:2])
      rows.call.first.label.to_s.should contain("Begin voyage")
      rows.call.last.label.to_s.should contain("Disabled")
      click.call("reading-row:2")
      mode.selected.should eq("help")
      click.call("field:reading_order")
      driver.router.text_command(:select_all)
      driver.type("-1")
      driver.press(:tab)
      mode.refresh
      rows.call.first.label.to_s.should contain("Help")
      doc.tree["root"]["children"][1]["reading_order"].as_i.should eq(-1)
      doc.undo.should be_true
      mode.refresh
      rows.call.first.label.to_s.should contain("Begin voyage")
      doc.tree["root"].should eq(root)
    end
  end
end

describe "Workshop rich link replay" do
  it "follows the recorded action when a translated caption reflows and stops when the link disappears" do
    design_screen do |driver, mode, doc|
      replace = ->(markup : String, width : Int32) {
        root = {type: "column", id: "page", children: [
          {type: "rich_text", id: "routes", test_id: "destinations", markup: markup, style: {width: width, height: 150, padding: 12, font_size: 18}},
        ]}
        doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)])
        mode.refresh
      }
      replace.call("<link=back>Cancel</link> or visit <link=port>Port Solis</link>", 400)
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
      frame = mode.canvas.frame || fail("Missing frame")
      entity = frame.find(test_id: "destinations").first
      label = entity[Garnet::UI::RichCaption].label
      _, x, y, w, h = label.paragraph(376_f32).link_regions.find!(&.[0].==("port"))
      scale = {(canvas.width - 32)/frame.width, (canvas.height - 32)/frame.height}.min
      driver.pointer_click(canvas.x + canvas.width/2 + (12 + x + w/2 - frame.width/2) * scale,
        canvas.y + canvas.height/2 + (12 + y + h/2 - frame.height/2) * scale)
      mode.refresh
      mode.canvas.action.should eq("port")
      %w[trace-save test].each { |key| click.call(key) }
      replace.call("Destination du jour · <link=port>Port Solis</link> ou <link=back>Retour</link>", 150)
      %w[device:Phone test trace trace-replay].each { |key| click.call(key) }
      mode.refresh
      trace = mode.canvas.trace || fail("Missing trace")
      trace.failure.should be_nil
      trace.passed?.should be_true
      mode.canvas.action.should eq("port")
      click.call("test")
      replace.call("<link=back>Retour</link>", 150)
      %w[test trace trace-replay].each { |key| click.call(key) }
      mode.refresh
      trace = mode.canvas.trace || fail("Missing trace")
      trace.failure.should eq("Link unavailable · port")
      trace.failed_id.should eq("routes")
      mode.canvas.action.should be_nil
      click.call("replay-show")
      mode.selected.should eq("routes")
    end
  end
end

describe "Workshop screen diagnostics" do
  it "profiles only the active size before any input and reveals the authored layer" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"type":"column","id":"menu","children":[
          {"type":"button","id":"equip","text":"Equip","sizes":{"phone":{"width":130},"desktop":{"width":200}}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      revision = doc.revision
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[device:Phone test trace trace-styles].each { |key| click.call(key) }
      driver.refresh.accessibility.any?(&.label.to_s.includes?("size · phone")).should be_true
      driver.refresh.accessibility.any?(&.label.to_s.includes?("size · desktop")).should be_false
      mode.canvas.trace.try(&.samples.empty?).should be_true
      click.call("trace-style:0")
      mode.selected.should eq("equip")
      mode.canvas.trace.should be_nil
      doc.revision.should eq(revision)
    end
  end

  it "rejects mismatched identities, legacy formats and mixed gestures in saved drops" do
    run = Garnet::Editor::UIPlaythrough.new("menu", nil)
    drop = {source: "gear.pearl", kind: "collection:loot", item: "pearl"}
    step = {id: "equip", actions: ["Equip:pearl"], changes: {} of String => String,
            pages: {} of String => String, clicked: false, at_ms: 50, drop: drop}
    data = {screen: "menu", version: 7, steps: [step]}
    run.load(data.to_json).steps.first.drop.try(&.item).should eq("pearl")
    expect_raises(ArgumentError, /collection drop/) { run.load(data.merge({version: 6}).to_json) }
    [step.merge({key: "Tab"}), step.merge({clicked: true}), step.merge({drop: drop.merge({item: "other"})}),
     step.merge({drop: drop.merge({kind: "files"})})].each do |bad|
      expect_raises(ArgumentError, /collection drop/) { run.load(data.merge({steps: [bad]}).to_json) }
    end
  end

  it "replays inventory drops by stable item after sorting and stops before a changed target" do
    design_screen do |driver, mode, doc|
      root = JSON.parse(<<-JSON)
        {"type":"column","id":"menu","children":[
          {"type":"collection","id":"bag","test_id":"bag.grid","bind":"loot","draggable":true,"style":{"width":260,"height":180},
           "children":[{"type":"label","id":"title","bind":"item.name"}]},
          {"type":"button","id":"target","test_id":"slot","action":"Equip","drop_collection":"loot","text":"Equip","style":{"height":50,"width":240}}]}
        JSON
      replace = -> { doc.apply_json([JSON.parse({op: "replace_document", value: {schema: "garnet-ui-v1", root: root}}.to_json)]); mode.refresh }
      replace.call
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[test trace trace-record].each { |key| click.call(key) }
      canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
      frame = mode.canvas.frame || fail("No preview")
      scale = {(canvas.width - 32)/frame.width, (canvas.height - 32)/frame.height}.min
      move = ->(key : String) {
        box = frame.accessibility.find!(&.test_id.==(key)).bounds
        driver.router.move(canvas.x + canvas.width/2 + (box.x + box.width/2 - frame.width/2) * scale,
          canvas.y + canvas.height/2 + (box.y + box.height/2 - frame.height/2) * scale)
      }
      move.call("bag.grid.pearl")
      driver.router.down
      move.call("bag.grid.compass")
      move.call("slot")
      driver.router.up
      mode.refresh
      mode.canvas.action.should eq("Equip:pearl")
      trace = mode.canvas.trace || fail("No trace")
      trace.failure.should be_nil
      trace.recording.try(&.steps.size).should eq(1)
      click.call("trace-save")
      click.call("test")
      root["children"][0].as_h["sort_by"] = JSON::Any.new("name")
      replace.call
      %w[device:Phone test trace trace-replay].each { |key| click.call(key) }
      mode.refresh
      replay = mode.canvas.trace || fail("No replay")
      replay.failure.should be_nil
      replay.passed?.should be_true
      mode.canvas.action.should eq("Equip:pearl")
      click.call("test")
      bag = root["children"][0].as_h
      bag["test_id"] = JSON::Any.new("inventory.changed")
      replace.call
      %w[test trace trace-replay].each { |key| click.call(key) }
      mode.refresh
      mode.canvas.trace.try(&.failure).should match(/Drop source/)
      click.call("replay-show")
      mode.selected.should eq("bag")
      bag["test_id"] = JSON::Any.new("bag.grid")
      bag.delete("draggable")
      replace.call
      %w[test trace trace-replay].each { |key| click.call(key) }
      mode.refresh
      mode.canvas.trace.try(&.failure).should match(/Drop source/)
      click.call("replay-show")
      mode.selected.should eq("bag")
      bag["draggable"] = JSON::Any.new(true)
      root["children"][1].as_h.delete("drop_collection")
      replace.call
      %w[test trace trace-replay].each { |key| click.call(key) }
      mode.refresh
      mode.canvas.trace.try(&.failure).should match(/Drop target/)
      mode.canvas.trace.try(&.completed).should eq(0)
      click.call("replay-show")
      mode.selected.should eq("target")
    end
  end
end

describe "Workshop spacing guides" do
  it "balances the nearest opposing gaps at different zoom levels and respects guide toggling" do
    design_screen do |driver, mode, doc|
      data = JSON.parse(<<-JSON)
        {"schema":"garnet-ui-v1","root":{"id":"screen","type":"panel","children":[
          {"type":"panel","id":"left","style":{"absolute":true,"x":375,"y":250,"width":35,"height":40}},
          {"type":"panel","id":"card","style":{"absolute":true,"x":430,"y":250,"width":90,"height":40}},
          {"type":"panel","id":"right","style":{"absolute":true,"x":567,"y":250,"width":50,"height":40}},
          {"type":"panel","id":"above","style":{"absolute":true,"x":563,"y":180,"width":50,"height":40}}]}}
        JSON
      doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
      mode.refresh
      driver.click(test_id: "ui-node:card")
      mode.refresh
      driver.click(test_id: "ui-guides")
      mode.refresh
      {1_f32, 2_f32, 1_f32}.each_with_index do |zoom, i|
        if i == 2
          driver.click(test_id: "ui-guides")
          mode.refresh
        end
        mode.canvas.fit
        mode.canvas.zoom(zoom)
        canvas = driver.refresh.accessibility.find!(&.test_id.==("ui-canvas")).bounds
        scale = {(canvas.width - 32)/960, (canvas.height - 32)/540}.min * zoom
        x, y = canvas.x + canvas.width/2, canvas.y + canvas.height/2
        driver.router.move(x + 40 * scale, y)
        driver.router.down
        driver.router.move(x + 69 * scale, y)
        driver.refresh
        driver.router.up
        mode.refresh
        doc.tree["root"]["children"][1]["style"]["width"].as_i.should eq(i == 2 ? 119 : 117)
        mode.history(true)
        mode.refresh
      end
    end
  end
end

describe "Workshop fractional device scales" do
  it "maps phone insets through fractional scaling, paired previews and rotation without changing the draft" do
    design_screen do |driver, mode, doc|
      original = doc.tree
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[device:Phone review safe density density:125].each { |key| click.call(key) }
      mode.context.commands.run("ui.compare_directions", "ui")
      mode.refresh
      {mode.canvas, mode.comparison}.each do |canvas|
        frame = canvas.frame || fail("No phone")
        frame.width.should eq(312)
        frame.height.should eq(675)
        canvas.safe_bounds.y.should be_close(37.6, 0.001)
        frame.elements.find!(&.[1].==("screen"))[3].y.should be_close(37.6, 0.001)
      end
      %w[rotate density density:150].each { |key| click.call(key) }
      mode.canvas.safe_bounds.x.should be_close(34 / 1.5, 0.001)
      mode.canvas.safe_bounds.should eq(mode.comparison.safe_bounds)
      %w[density density:175].each { |key| click.call(key) }
      mode.canvas.safe_bounds.x.should be_close(34 / 1.75, 0.001)
      doc.tree.should eq(original)
    end
  end
end

describe "Workshop device measurements" do
  it "reproduces the UIKit phone viewport from physical measurements, persists and resets it" do
    design_screen do |driver, mode, doc|
      original = doc.tree.clone
      click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
      %w[device:Phone review safe density density:300 insets].each { |key| click.call(key) }
      set = ->(side : String, value : String) {
        driver.click(test_id: "ui-inset:#{side}")
        driver.router.text_command(:select_all)
        driver.type(value).should be_true
      }
      set.call("width", "1206")
      set.call("height", "2622")
      set.call("top", "186")
      set.call("bottom", "102")
      click.call("insets-apply")
      expected = Garnet::Layout::Rect.new(0_f32, 62_f32, 402_f32, 778_f32)
      mode.canvas.safe_bounds.should eq(expected)
      saved = mode.layout_state || fail("Missing device profile")
      click.call("rotate")
      mode.canvas.safe_bounds.should eq(Garnet::Layout::Rect.new(34_f32, 0_f32, 778_f32, 402_f32))
      set.call("width", "2000000")
      click.call("insets-apply")
      mode.canvas.safe_bounds.width.should eq(778)
      click.call("insets-reset")
      click.call("rotate")
      mode.canvas.safe_bounds.width.should eq(130)
      mode.restore_layout_state(saved)
      mode.refresh
      mode.canvas.safe_bounds.should eq(expected)
      doc.tree.should eq(original)
    end
  end
end

it "keeps measured iPhone landscape safe areas independent of portrait through restore" do
  design_screen do |driver, mode, doc|
    original = doc.tree.clone
    click = ->(key : String) { driver.click(test_id: "ui-#{key}"); mode.refresh }
    %w[device:Phone review safe density density:300 insets].each { |key| click.call(key) }
    set = ->(side : String, value : String) {
      driver.click(test_id: "ui-inset:#{side}")
      driver.router.text_command(:select_all)
      driver.type(value).should be_true
    }
    set.call("width", "1290")
    set.call("height", "2796")
    set.call("top", "177")
    set.call("bottom", "102")
    click.call("insets-apply")
    portrait = Garnet::Layout::Rect.new(0_f32, 59_f32, 430_f32, 839_f32)
    mode.canvas.safe_bounds.should eq(portrait)
    click.call("rotate")
    set.call("left", "177")
    set.call("right", "177")
    set.call("bottom", "60")
    click.call("insets-rotated")
    landscape = Garnet::Layout::Rect.new(59_f32, 0_f32, 814_f32, 410_f32)
    mode.canvas.safe_bounds.should eq(landscape)
    saved = mode.layout_state || fail("Missing device profile")
    click.call("rotate")
    mode.canvas.safe_bounds.should eq(portrait)
    click.call("insets-reset")
    mode.restore_layout_state(saved)
    mode.refresh
    mode.canvas.safe_bounds.should eq(portrait)
    click.call("rotate")
    mode.canvas.safe_bounds.should eq(landscape)
    click.call("insets-link")
    mode.canvas.safe_bounds.should eq(Garnet::Layout::Rect.new(34_f32, 0_f32, 839_f32, 430_f32))
    doc.tree.should eq(original)
  end
end

it "fills the hierarchy below the palette and keeps the selected layer visible through resizes" do
  design_screen do |driver, mode, doc|
    data = doc.tree
    children = Array.new(150) { |i| {type: "button", id: "item#{i}", text: "Item", style: {absolute: true, width: 100, height: 44}} }
    data["root"].as_h["children"] = JSON.parse(children.to_json)
    doc.apply_json([JSON.parse({op: "replace_document", value: data}.to_json)])
    mode.refresh
    ref = mode.active_reference || fail("Missing screen")
    mode.reveal_reference([ref, "item140"]).should be_true
    mode.refresh
    [1180_f32, 770_f32, 1050_f32].each do |height|
      driver.root.layout(1280_f32, height)
      mode.refresh
      frame = driver.root.layout(1280_f32, height)
      list = frame.accessibility.find!(&.test_id.==("ui-layer-list")).bounds
      (height - list.y - list.height).should be_close(9_f32, 3_f32)
      selection = frame.accessibility.find!(&.test_id.==("ui-node:item140")).bounds
      selection.height.should eq(26)
      selection.y.should be >= list.y
      (selection.y + selection.height).should be <= list.y + list.height
    end
  end
end
