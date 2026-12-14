require "./mcp_fixture"

# Exercise the built-in asset browser with the Workshop project, real
# pointer input, and the same MCP calls an editor client would make.
module AssetsFixture
  # Tall enough that the crate's inspector shows its material component.
  WIDTH  = 1260_f32
  HEIGHT = 1400_f32

  # Runs editor frames and clicks elements by test ID.
  class Driver
    getter editor : WorkshopEditor
    getter router = Garnet::UI::Router.new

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

  # A copy of the Workshop project with materials `workshop.paint` and
  # `workshop.rust`, open in an editor with its MCP server started.
  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-assets-#{Random::Secure.hex(6)}")
    source = File.expand_path(".", __DIR__)
    Dir.mkdir_p(File.join(root, "scenes"))
    {"garnet.project.json", "game.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
    Dir.each_child(File.join(source, "scenes")) { |name| File.copy(File.join(source, "scenes", name), File.join(root, "scenes", name)) }
    font = MCPFixture.font
    factory = ->(_project : Garnet::Editor::Project) { WorkshopProject.registry(font, embedded_assets: false) }
    session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(File.join(root, "garnet.project.json")), factory)
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
    driver = Driver.new(editor)
    editor.drag_session = -> { driver.drag_session }
    driver.frame
    url = editor.start_mcp
    {"paint", "rust"}.each do |name|
      created = MCPFixture.call(editor, url, "create_data", {"id"     => JSON::Any.new("workshop.#{name}"),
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

  def self.mode(driver : Driver) : Garnet::Editor::AssetsMode
    driver.editor.plugins.mode("assets").mode.as(Garnet::Editor::AssetsMode)
  end
end

describe "the Assets mode in the Workshop editor" do
  it "keeps asset actions clickable in a narrow scene Inspector beside the workbench sidebar" do
    AssetsFixture.with_project do |driver, _url, _session, _root|
      editor = driver.editor
      7.times { |index| editor.registry.asset("extra.#{index}", "material") }
      editor.document.apply([Garnet::SceneData::Operation.add_component("crate", "garnet.material3d",
        {"material" => JSON::Any.new("workshop.paint")})])
      editor.select_node("crate")
      layout = editor.docks.snapshot.as(Garnet::UI::DockSplitState)
      main = layout.second.as(Garnet::UI::DockSplitState)
      editor.docks.restore(Garnet::UI::DockSplitState.new(layout.first,
        Garnet::UI::DockSplitState.new(main.first, main.second, 0.78_f32), 0.12_f32))
      editor.install_sidebar(Garnet::UI::Widgets.panel, poll: -> { nil }, close: -> { nil })
      editor.show_sidebar(true)
      frame = editor.frame(1260_f32, 1800_f32)
      browse = frame.find(test_id: "browse:garnet.material3d:material").first
      controls = browse.parent || fail("Missing asset field")
      actions = controls.children.select { |item| item[Garnet::UI::Semantics]?.try(&.role.button?) }.to_a
      actions.size.should be >= 3
      actions.each do |button|
        node = frame.accessibility.find { |item| item.entity == button } || fail("Missing asset action")
        node.bounds.width.should be_close(frame.box(button).width, 0.1)
      end
    end
  end

  it "follows scene references and filters the browser to the relevant materials" do
    AssetsFixture.with_project do |driver, _url, session, _root|
      driver.editor.run_command("workspace.mode.assets").should be_true
      mode = AssetsFixture.mode(driver)
      driver.click("assets-item:workshop.beacon")
      driver.test_ids.should contain("assets-usedby:workshop.main")
      driver.click("assets-usedby:workshop.main")
      driver.test_ids.should contain("assets-ref:workshop.beacon")
      mode.kind_filter = "material"
      driver.frame
      driver.test_ids.select(&.starts_with?("assets-item:")).sort!.should eq(%w[assets-item:workshop.paint assets-item:workshop.rust])
      session.database.entry("workshop.rust").kind.should eq "material"
    end
  end

  it "renames a material and picks it for a node's material field from the inspector" do
    AssetsFixture.with_project do |driver, url, session, root|
      editor = driver.editor
      editor.run_command("workspace.mode.assets").should be_true
      mode = AssetsFixture.mode(driver)
      driver.click("assets-item:workshop.rust")
      mode.begin_rename
      mode.commit_rename("rusty.material").should be_true
      File.exists?(File.join(root, "scenes", "materials", "rusty.material")).should be_true
      driver.until("the refresh") { !session.refreshing? }
      session.database.entry("workshop.rust").path.should eq("materials/rusty.material")

      # The Scenes inspector's Browse asks Assets for a material.
      MCPFixture.call(editor, url, "apply_operations", {"operations" => JSON.parse(
        %([{"op": "add_component", "node": "crate", "component": "garnet.material3d", "value": {"material": "workshop.paint"}}]))})
      editor.run_command("workspace.mode.scenes").should be_true
      editor.select_node("crate")
      driver.frame
      driver.click("browse:garnet.material3d:material")
      editor.mode.should eq("assets")
      driver.test_ids.should contain("assets-pick-cancel")
      driver.test_ids.should_not contain("assets-item:workshop.beacon")
      driver.click("assets-item:workshop.rust")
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
      original_guid = session.database.entry("workshop.paint").guid
      last_good = File.read(session.artifact(original_guid).path)
      File.write(path, "{not json")
      session.refresh
      driver.until("the rescan") { !session.refreshing? }
      session.import_failures.size.should eq(1)
      session.database.entry("workshop.paint").guid.should eq(original_guid)
      File.read(session.artifact(original_guid).path).should eq(last_good)

      editor.run_command("workspace.mode.assets").should be_true
      mode = AssetsFixture.mode(driver)
      mode.search = "is:failed"
      driver.frame
      driver.test_ids.select(&.starts_with?("assets-item:")).should eq(["assets-item:workshop.paint"])
      driver.click("assets-item:workshop.paint")
      found = MCPFixture.call(editor, url, "find_assets", {"query" => JSON::Any.new("is:failed")})["structuredContent"]
      found["assets"].as_a.map(&.["id"].as_s).should eq(["workshop.paint"])

      File.write(path, good)
      session.refresh
      driver.until("the rescan") { !session.refreshing? }
      mode.search = ""
      mode.select_asset(original_guid)
      editor.run_command("assets.reimport").should be_true
      driver.until("the reimport") { !editor.jobs_pending? && !session.refreshing? }
      session.import_failures.should be_empty
      session.database.entry("workshop.paint").kind.should eq("material")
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
      x, y = driver.center("assets-item:workshop.beacon")
      driver.drag("assets-item:workshop.beacon", {x + 40_f32, y}, "mode:scenes")
      editor.mode.should eq("scenes")
      panel = editor.viewport.scene_panel[Garnet::UI::Bounds].rect || raise "The viewport has no bounds"
      editor.run_command("workspace.mode.assets").should be_true
      driver.frame
      driver.drag("assets-item:workshop.beacon", {x + 40_f32, y}, "mode:scenes", {panel.x + panel.width / 2, panel.y + panel.height / 2})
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
      driver.drag("assets-item:workshop.beacon", {x + 40_f32, y}, "mode:scenes", row.test_id)
      child = editor.selection || raise "Nothing placed"
      editor.document.nodes.find(&.id.==(child)).try(&.parent).should eq("crate")

      # Onto a material field: only a material is taken, and it is an
      # ordinary property edit.
      MCPFixture.call(editor, url, "apply_operations", {"operations" => JSON.parse(
        %([{"op": "add_component", "node": "crate", "component": "garnet.material3d", "value": {"material": "workshop.paint"}}]))})
      editor.select_node("crate")
      editor.run_command("workspace.mode.assets").should be_true
      driver.frame
      driver.drag("assets-item:workshop.rust", {x + 40_f32, y}, "mode:scenes", "browse:garnet.material3d:material")
      driver.frame
      editor.document.property?("crate", "garnet.material3d", "material").should eq(JSON::Any.new("workshop.rust"))
      editor.run_command("workspace.mode.assets").should be_true
      driver.frame
      driver.drag("assets-item:workshop.beacon", {x + 40_f32, y}, "mode:scenes", "browse:garnet.material3d:material")
      editor.document.property?("crate", "garnet.material3d", "material").should eq(JSON::Any.new("workshop.rust"))
      session.database.entry?("workshop.rust").should_not be_nil
    end
  end

  it "labels a drag beside the pointer and adds files the OS drops outside any panel to the asset root" do
    AssetsFixture.with_project do |driver, _url, session, root|
      editor = driver.editor
      editor.run_command("workspace.mode.assets").should be_true
      driver.frame
      x, y = driver.center("assets-item:workshop.beacon")
      router = driver.router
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
