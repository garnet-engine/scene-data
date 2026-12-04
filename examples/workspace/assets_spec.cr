require "spec"
require "http/client"
require "file_utils"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-editor-assets"
require "./workspace"

# The Assets mode (`garnet-editor-assets`) compiled into the Workshop's
# editor, driven the way a user and an agent would: clicks on the editor's
# UI, the command palette and MCP.
module AssetsFixture
  # Tall enough that the crate's inspector shows its material component.
  WIDTH  = 1260_f32
  HEIGHT = 1400_f32

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  # Runs editor frames and clicks elements by test ID.
  class Driver
    getter editor : WorkshopEditor
    @router = Garnet::UI::Router.new

    def initialize(@editor : WorkshopEditor)
    end

    def frame : Garnet::UI::Frame
      frame = @editor.frame(WIDTH, HEIGHT)
      @router.present(frame)
      frame
    end

    def test_ids : Array(String)
      frame.accessibility.compact_map(&.test_id)
    end

    def click(test_id : String) : Nil
      found = frame.accessibility.select(&.test_id.==(test_id))
      raise "Expected one #{test_id}, found #{found.size}: #{test_ids.select(&.starts_with?(test_id.split(':').first))}" unless found.size == 1
      box = found.first.bounds
      @router.move(box.x + box.width / 2, box.y + box.height / 2)
      @router.down
      @router.up
      frame
      frame
    end

    # The center of the one element with *test_id*.
    def center(test_id : String) : Tuple(Float32, Float32)
      found = frame.accessibility.select(&.test_id.==(test_id))
      raise "Expected one #{test_id}, found #{found.size}" unless found.size == 1
      box = found.first.bounds
      {box.x + box.width / 2, box.y + box.height / 2}
    end

    # Presses *from* and drags through *via* (each a test ID or a window
    # point) in small steps, then releases on the last.
    def drag(from : String, *via : String | Tuple(Float32, Float32)) : Nil
      x, y = center(from)
      @router.move(x, y)
      @router.down
      via.each do |stop|
        tx, ty = stop.is_a?(String) ? center(stop) : stop
        1.upto(8) { |step| @router.move(x + (tx - x) * step / 8, y + (ty - y) * step / 8) }
        x, y = tx, ty
        frame
      end
      @router.up
      frame
      frame
    end

    # The router's drag in progress, for the host's drag label.
    def drag_session : Garnet::UI::DragSession?
      @router.drag
    end

    def text(test_id : String) : String
      node = frame.accessibility.find { |item| item.test_id == test_id } || raise "No #{test_id} on screen"
      node.entity[Garnet::UI::Caption].label.text
    end

    def until(what : String, & : -> Bool) : Nil
      deadline = Time.instant + 10.seconds
      until yield
        raise "Timed out waiting for #{what}" if Time.instant > deadline
        frame
        sleep 2.milliseconds
      end
    end

    def close : Nil
      @router.close
    end
  end

  def self.call(driver : Driver, url : String, tool : String, arguments = {} of String => JSON::Any) : JSON::Any
    editor = driver.editor
    headers = HTTP::Headers{"Content-Type" => "application/json", "Authorization" => "Bearer #{editor.mcp.try(&.token)}"}
    body = {"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => {"name" => tool, "arguments" => arguments}}.to_json
    done = Channel(HTTP::Client::Response).new(1)
    spawn { done.send(HTTP::Client.post(url, headers: headers, body: body)) }
    deadline = Time.instant + 5.seconds
    loop do
      select
      when response = done.receive
        return JSON.parse(response.body)["result"]
      else
        raise "The MCP server did not answer" if Time.instant > deadline
        driver.frame
        Fiber.yield
      end
    end
  end

  # A copy of the Workshop project with materials `workshop.paint` and
  # `workshop.rust`, open in an editor with its MCP server started.
  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-assets-#{Random::Secure.hex(6)}")
    source = File.expand_path(".", __DIR__)
    Dir.mkdir_p(File.join(root, "scenes"))
    {"garnet.project.json", "game.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
    Dir.each_child(File.join(source, "scenes")) { |name| File.copy(File.join(source, "scenes", name), File.join(root, "scenes", name)) }
    font = self.font
    factory = ->(_project : Garnet::Editor::Project) { WorkshopProject.registry(font, embedded_assets: false) }
    session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(File.join(root, "garnet.project.json")), factory)
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
    driver = Driver.new(editor)
    editor.drag_session = -> { driver.drag_session }
    driver.frame
    url = editor.start_mcp
    {"paint", "rust"}.each do |name|
      created = call(driver, url, "create_data", {"id"     => JSON::Any.new("workshop.#{name}"),
                                                  "path"   => JSON::Any.new("materials/#{name}.material"),
                                                  "schema" => JSON::Any.new("garnet.material_asset")})
      raise "create_data failed: #{created.to_json}" if created["isError"].as_bool
      driver.until("the #{name} import") { !session.refreshing? && !session.database.entry?("workshop.#{name}").nil? }
    end
    yield driver, url, session, root
  ensure
    driver.try &.close
    editor.try &.close
    FileUtils.rm_rf(root) if root
  end

  def self.mode(driver : Driver) : Garnet::EditorAssets::AssetsMode
    driver.editor.plugins.mode("assets").mode.as(Garnet::EditorAssets::AssetsMode)
  end
end

describe "the Assets mode in the Workshop editor" do
  it "browses the project's scenes and materials, with references between them" do
    AssetsFixture.with_project do |driver, _url, _session, _root|
      driver.editor.run_command("workspace.mode.assets").should be_true
      mode = AssetsFixture.mode(driver)
      driver.frame
      paths = mode.visible.map(&.path)
      {"workshop.json", "beacon.json", "materials/paint.material", "materials/rust.material"}.each do |path|
        paths.should contain(path)
      end
      driver.click("assets-kind:material")
      mode.visible.map(&.path).sort!.should eq(["materials/paint.material", "materials/rust.material"])

      # The workshop scene places the beacon: the beacon lists it under Used by.
      driver.click("assets-kind:All kinds")
      driver.click("assets-tile:beacon.json")
      driver.test_ids.should contain("assets-used-by:workshop.json")
      driver.click("assets-used-by:workshop.json")
      driver.text("assets-inspected").should eq("workshop.json")
      driver.test_ids.should contain("assets-uses:beacon.json")
      driver.text("assets-status").should eq("Imported")

      # A material opens in the Materials mode.
      driver.click("assets-tile:materials/paint.material")
      driver.click("assets-open:Materials")
      driver.editor.mode.should eq("materials")
      driver.editor.plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode).open_reference.should eq("workshop.paint")
    end
  end

  it "renames a material after confirming, then picks it for a node's material field from the inspector" do
    AssetsFixture.with_project do |driver, url, session, root|
      editor = driver.editor
      editor.run_command("workspace.mode.assets").should be_true
      mode = AssetsFixture.mode(driver)
      driver.click("assets-tile:materials/rust.material")
      mode.request_rename("rusty.material")
      driver.frame
      driver.text("assets-confirmation").should eq("Rename materials/rust.material to rusty.material")
      driver.click("assets-confirm")
      File.exists?(File.join(root, "scenes", "materials", "rusty.material")).should be_true
      driver.until("the refresh") { !session.refreshing? }
      session.database.entry("workshop.rust").path.should eq("materials/rusty.material")

      # The Scenes inspector's Browse asks Assets for a material.
      AssetsFixture.call(driver, url, "apply_operations", {"operations" => JSON.parse(
        %([{"op": "add_component", "node": "crate", "component": "garnet.material3d", "value": {"material": "workshop.paint"}}]))})
      editor.run_command("workspace.mode.scenes").should be_true
      editor.select_node("crate")
      driver.frame
      driver.click("browse:garnet.material3d:material")
      editor.mode.should eq("assets")
      driver.text("assets-pick-request").should eq("Choose an asset for Material of crate (material)")
      mode.visible.map(&.kind).uniq!.should eq(["material"])

      driver.click("assets-tile:materials/rusty.material")
      driver.click("assets-use")
      editor.mode.should eq("scenes")
      driver.frame
      editor.document.property?("crate", "garnet.material3d", "material").should eq(JSON::Any.new("workshop.rust"))

      # The pick was an ordinary undoable scene edit.
      editor.run_command("workspace.undo").should be_true
      driver.frame
      editor.document.property?("crate", "garnet.material3d", "material").should eq(JSON::Any.new("workshop.paint"))
    end
  end

  it "shows a failed import, keeps the last good artifact and reimports from the mode and MCP" do
    AssetsFixture.with_project do |driver, url, session, root|
      editor = driver.editor
      path = File.join(root, "scenes", "materials", "paint.material")
      good = File.read(path)
      File.write(path, "{not json")
      session.refresh
      driver.until("the rescan") { !session.refreshing? }
      session.import_failures.size.should eq(1)

      editor.run_command("workspace.mode.assets").should be_true
      mode = AssetsFixture.mode(driver)
      AssetsFixture.call(driver, url, "run_command", {"id" => JSON::Any.new("assets.show_failed")})
      mode.visible.map(&.path).should eq(["materials/paint.material"])
      driver.click("assets-tile:materials/paint.material")
      driver.text("assets-status").should start_with("Failed: ")
      driver.text("assets-status").should end_with("the last good import stays in use")
      found = AssetsFixture.call(driver, url, "find_assets", {"query" => JSON::Any.new("is:failed")})["structuredContent"]
      found["assets"].as_a.map(&.["id"].as_s).should eq(["workshop.paint"])

      File.write(path, good)
      session.refresh
      driver.until("the rescan") { !session.refreshing? }
      driver.click("assets-reimport")
      driver.until("the reimport") { !editor.jobs_pending? && !session.refreshing? }
      driver.text("assets-status").should eq("Imported")
      (mode.status_summary || "").should_not contain("failed")
    end
  end

  it "drags assets from the Assets mode across the Scenes tab into the viewport, the hierarchy and a reference field" do
    AssetsFixture.with_project do |driver, url, session, _root|
      editor = driver.editor
      editor.run_command("workspace.mode.assets").should be_true
      driver.frame
      before = editor.document.nodes.size

      # A scene tile dragged over the Scenes tab opens the Scenes mode
      # (spring-loaded) and lands in the viewport, labelled while it moves.
      x, y = driver.center("assets-tile:beacon.json")
      driver.drag("assets-tile:beacon.json", {x + 40_f32, y}, "mode:scenes")
      editor.mode.should eq("scenes")
      panel = editor.viewport.scene_panel[Garnet::UI::Bounds].rect || raise "The viewport has no bounds"
      editor.run_command("workspace.mode.assets").should be_true
      driver.frame
      driver.drag("assets-tile:beacon.json", {x + 40_f32, y}, "mode:scenes", {panel.x + panel.width / 2, panel.y + panel.height / 2})
      editor.mode.should eq("scenes")
      editor.document.nodes.size.should be > before
      placed = editor.selection || raise "Nothing placed"
      placed.should start_with("beacon")
      editor.document.nodes.find(&.id.==(placed)).try(&.parent).should eq(editor.document.nodes.first.id)
      editor.run_command("workspace.undo").should be_true
      driver.frame
      editor.document.nodes.any?(&.id.==(placed)).should be_false

      # Onto a hierarchy row: placed under that node.
      editor.run_command("workspace.mode.assets").should be_true
      driver.frame
      row = editor.tree_rows.find { |item| item.key == "crate" } || raise "No crate row"
      driver.drag("assets-tile:beacon.json", {x + 40_f32, y}, "mode:scenes", row.test_id)
      child = editor.selection || raise "Nothing placed"
      editor.document.nodes.find(&.id.==(child)).try(&.parent).should eq("crate")

      # Onto a material field: only a material is taken, and it is an
      # ordinary property edit.
      AssetsFixture.call(driver, url, "apply_operations", {"operations" => JSON.parse(
        %([{"op": "add_component", "node": "crate", "component": "garnet.material3d", "value": {"material": "workshop.paint"}}]))})
      editor.select_node("crate")
      editor.run_command("workspace.mode.assets").should be_true
      driver.frame
      driver.drag("assets-tile:materials/rust.material", {x + 40_f32, y}, "mode:scenes", "browse:garnet.material3d:material")
      driver.frame
      editor.document.property?("crate", "garnet.material3d", "material").should eq(JSON::Any.new("workshop.rust"))
      editor.run_command("workspace.mode.assets").should be_true
      driver.frame
      driver.drag("assets-tile:beacon.json", {x + 40_f32, y}, "mode:scenes", "browse:garnet.material3d:material")
      editor.document.property?("crate", "garnet.material3d", "material").should eq(JSON::Any.new("workshop.rust"))
      session.database.entry?("workshop.rust").should_not be_nil
    end
  end

  it "labels a drag beside the pointer and adds files the OS drops outside any panel to the asset root" do
    AssetsFixture.with_project do |driver, _url, session, root|
      editor = driver.editor
      editor.run_command("workspace.mode.assets").should be_true
      driver.frame
      x, y = driver.center("assets-tile:beacon.json")
      router = driver.@router
      router.move(x, y)
      router.down
      1.upto(8) { |step| router.move(x + step * 6, y + step * 2) }
      driver.text("drag-label").should eq("beacon.json")
      router.up
      driver.frame
      driver.test_ids.should_not contain("drag-label")

      source = File.join(root, "dropped.txt")
      File.write(source, "hello")
      editor.drop_files([source]).should eq(["dropped.txt"])
      File.exists?(File.join(root, "scenes", "dropped.txt")).should be_true
      driver.until("the rescan") { !session.refreshing? }
      editor.run_command("workspace.undo").should be_true
      File.exists?(File.join(root, "scenes", "dropped.txt")).should be_false
    end
  end
end
