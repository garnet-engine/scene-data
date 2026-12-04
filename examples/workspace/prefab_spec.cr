require "spec"
require "http/client"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "file_utils"
require "./workspace"

module PrefabFixture
  MESH = "workshop.mesh"

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.call(editor : Garnet::Editor::Workspace, url : String, tool : String, arguments = {} of String => JSON::Any) : JSON::Any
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
        editor.frame(1260_f32, 820_f32)
        Fiber.yield
      end
    end
  end

  def self.wait_for_import(editor : Garnet::Editor::Workspace, count : Int32) : Nil
    deadline = Time.instant + 10.seconds
    until editor.log_buffer.entries.count(&.message.includes?("Refreshed project assets")) >= count
      raise "The import did not finish" if Time.instant > deadline
      editor.frame(1260_f32, 820_f32)
      sleep 5.milliseconds
    end
  end

  def self.click(editor : Garnet::Editor::Workspace, router : Garnet::UI::Router, test_id : String) : Garnet::UI::Frame
    frame = editor.frame(1260_f32, 820_f32)
    router.present(frame)
    found = frame.find(test_id: test_id)
    raise "No #{test_id} in the editor" if found.empty?
    router.activate(found.first).should be_true
    editor.frame(1260_f32, 820_f32)
  end

  def self.beacon(root : String) : JSON::Any
    JSON.parse(File.read(File.join(root, "scenes", "beacon.json")))
  end
end

# The workshop project copied into a temporary directory and opened in the editor.
private def with_prefab_project(&)
  root = File.join(Dir.tempdir, "garnet-prefab-#{Random::Secure.hex(6)}")
  source = File.expand_path(".", __DIR__)
  Dir.mkdir_p(File.join(root, "scenes"))
  {"garnet.project.json", "game.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
  Dir.each_child(File.join(source, "scenes")) { |name| File.copy(File.join(source, "scenes", name), File.join(root, "scenes", name)) }
  font = PrefabFixture.font
  factory = ->(_project : Garnet::Editor::Project) { WorkshopProject.registry(font, embedded_assets: false) }
  session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(File.join(root, "garnet.project.json")), factory)
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
  editor.frame(1260_f32, 820_f32)
  yield editor, editor.start_mcp, root, session
ensure
  editor.try &.close
  FileUtils.rm_rf(root) if root
end

describe "placed scenes in the editor" do
  it "removes, restores and applies overrides from the inspector, with indicators" do
    with_prefab_project do |editor, _url, root, _session|
      router = Garnet::UI::Router.new
      editor.select_node("signal/lamp")
      frame = editor.frame(1260_f32, 820_f32)
      frame.find(label: "From workshop.beacon").should_not be_empty

      PrefabFixture.click(editor, router, "remove:#{PrefabFixture::MESH}")
      editor.document.removed_components("signal/lamp").should eq([PrefabFixture::MESH])
      frame = editor.frame(1260_f32, 820_f32)
      frame.find(label: "Lamp *").should_not be_empty
      frame.find(label: "From workshop.beacon (overridden)").should_not be_empty

      PrefabFixture.click(editor, router, "restore:#{PrefabFixture::MESH}")
      editor.document.removed_components("signal/lamp").should be_empty
      editor.document.modified?("signal/lamp").should be_false

      editor.document.apply(Garnet::SceneData::Operation.set("signal/lamp", PrefabFixture::MESH, "r", JSON::Any.new(0.1)))
      PrefabFixture.click(editor, router, "apply:#{PrefabFixture::MESH}")
      editor.document.overridden?("signal/lamp", PrefabFixture::MESH, "r").should be_false
      editor.document.property?("signal/lamp", PrefabFixture::MESH, "r").should eq(JSON::Any.new(0.1))
      lamp = PrefabFixture.beacon(root)["root"]["children"].as_a.find!(&.["id"].==("lamp"))
      lamp["components"].as_a.find!(&.["type"].==(PrefabFixture::MESH))["values"]["r"].should eq(0.1)
      router.close
    end
  end

  it "adds a node to an instance, applies it through MCP and creates a variant" do
    with_prefab_project do |editor, url, root, session|
      operations = JSON.parse(<<-JSON)
        [{"op": "add_node", "parent": "signal/stand", "node": "bolt"},
         {"op": "add_component", "node": "signal/bolt", "component": "garnet.transform3d", "value": {"y": 2}}]
        JSON
      PrefabFixture.call(editor, url, "apply_operations", {"operations" => operations})["isError"].as_bool.should be_false
      editor.document.added?("signal/bolt").should be_true
      editor.select_node("signal/bolt")
      editor.frame(1260_f32, 820_f32)
      editor.frame(1260_f32, 820_f32).find(test_id: "node:signal/bolt").map(&.[Garnet::UI::Semantics].label).should eq(["+ signal/bolt"])

      overrides = PrefabFixture.call(editor, url, "get_overrides", {"node" => JSON::Any.new("signal")})["structuredContent"]
      overrides["source"].should eq("workshop.beacon")
      overrides["overrides"]["added_nodes"]["stand"][0]["id"].should eq("bolt")
      overrides["apply_operations"].as_a.map(&.["op"].as_s).should contain("insert_node")

      variant = PrefabFixture.call(editor, url, "create_variant", {"id"        => JSON::Any.new("workshop.tall_beacon"),
                                                                   "path"      => JSON::Any.new("props/tall_beacon.json"),
                                                                   "base"      => JSON::Any.new("workshop.beacon"),
                                                                   "placement" => JSON::Any.new("signal")})
      variant["isError"].as_bool.should be_true
      variant["content"][0]["text"].as_s.should contain("Save")
      PrefabFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("workspace.save_all")})["isError"].as_bool.should be_false
      variant = PrefabFixture.call(editor, url, "create_variant", {"id"        => JSON::Any.new("workshop.tall_beacon"),
                                                                   "path"      => JSON::Any.new("props/tall_beacon.json"),
                                                                   "base"      => JSON::Any.new("workshop.beacon"),
                                                                   "placement" => JSON::Any.new("signal")})
      variant["isError"].as_bool.should be_false
      PrefabFixture.wait_for_import(editor, 1)
      saved = JSON.parse(File.read(File.join(session.database.root, "props", "tall_beacon.json")))
      saved["root"]["instance"].should eq("workshop.beacon")
      saved["root"]["added_nodes"]["stand"][0]["id"].should eq("bolt")

      # The source knows every scene that places it: the placement lists
      # the others, the asset inspector all of them, and MCP says too.
      session.scenes_placing("workshop.beacon").should eq(%w[workshop.main workshop.tall_beacon])
      overrides = PrefabFixture.call(editor, url, "get_overrides", {"node" => JSON::Any.new("signal")})["structuredContent"]
      overrides["placed_in"].as_a.map(&.as_s).should eq(%w[workshop.main workshop.tall_beacon])
      editor.select_node("signal")
      shown = editor.frame(1260_f32, 2400_f32)
      shown.find(test_id: "placed-in:workshop.tall_beacon").size.should eq(1)
      shown.find(test_id: "placed-in:workshop.main").should be_empty
      editor.inspect_asset("workshop.beacon")
      shown = editor.frame(1260_f32, 2400_f32)
      shown.find(test_id: "placed-in:workshop.main").size.should eq(1)
      shown.find(test_id: "placed-in:workshop.tall_beacon").size.should eq(1)

      applied = PrefabFixture.call(editor, url, "apply_to_source", {"node" => JSON::Any.new("signal")})
      applied["isError"].as_bool.should be_false
      applied["structuredContent"]["source"].should eq("workshop.beacon")
      editor.document.added?("signal/bolt").should be_false
      editor.document.nodes.find!(&.id.==("signal/bolt")).parent.should eq("signal/stand")
      stand = PrefabFixture.beacon(root)["root"]["children"].as_a.find!(&.["id"].==("stand"))
      stand["children"][0]["id"].should eq("bolt")
      editor.document.instance_overrides("signal").try(&.as_h.empty?).should be_true
    end
  end

  it "edits a source scene in the context of the scene placing it" do
    with_prefab_project do |editor, _url, _root, session|
      router = Garnet::UI::Router.new
      editor.select_node("signal/lamp")
      PrefabFixture.click(editor, router, "edit-in-context")
      session.active_id.should eq("workshop.beacon")
      editor.editing_context.should eq({"workshop.main", "signal"})
      backdrop = editor.viewport.backdrop || fail "No backdrop"
      backdrop.placement.should eq("signal")
      shown = editor.frame(1260_f32, 820_f32)
      shown.find(test_id: "exit-context").size.should eq(1)
      # The backdrop leaves the placement out only while it draws.
      backdrop.instance["signal"][Garnet::Scene::Components::Visibility]?.should be_nil
      # Picking sees only the edited scene's nodes.
      view = editor.viewport.scene_view || fail "No scene drawn"
      view.draws.map(&.[0]).uniq!.each { |id| editor.document.preview[id]?.should_not be_nil }

      # Edits land in the source and show in the placing scene.
      editor.document.apply(Garnet::SceneData::Operation.set("lamp", PrefabFixture::MESH, "g", JSON::Any.new(0.8)))
      PrefabFixture.click(editor, router, "exit-context")
      session.active_id.should eq("workshop.main")
      editor.selection.should eq("signal")
      editor.editing_context.should be_nil
      editor.viewport.backdrop.should be_nil
      editor.document.property?("signal/lamp", PrefabFixture::MESH, "g").should eq(JSON::Any.new(0.8))

      # Switching to another scene leaves the context too.
      editor.run_command("scene.edit_in_context").should be_true
      editor.editing_context.should_not be_nil
      editor.open_scene("workshop.main")
      editor.frame(1260_f32, 820_f32)
      editor.editing_context.should be_nil
      router.close
    end
  end

  it "shows edits of a source scene in the scenes that place it" do
    with_prefab_project do |editor, _url, _root, session|
      editor.open_scene("workshop.beacon")
      editor.document.apply(Garnet::SceneData::Operation.set("lamp", PrefabFixture::MESH, "g", JSON::Any.new(0.9)))
      editor.open_scene("workshop.main")
      editor.document.property?("signal/lamp", PrefabFixture::MESH, "g").should eq(JSON::Any.new(0.9))
      session["workshop.beacon"].dirty?.should be_true
    end
  end
  it "makes a reusable scene from the selection and replaces it with a placement once imported" do
    with_prefab_project do |editor, url, root, session|
      positions = %w[crate floor].to_h { |id| {id, Garnet::Scene.new.world_position_3d(editor.document.preview[id])} }
      editor.select_nodes(%w[floor crate])
      editor.document.apply(Garnet::SceneData::Operation.rename("crate", "Moved crate"))
      result = PrefabFixture.call(editor, url, "create_prefab", {"id" => JSON::Any.new("workshop.yard")})
      result["isError"].as_bool.should be_true
      result["content"][0]["text"].as_s.should contain("Save")
      editor.run_command("workspace.save_all").should be_true

      PrefabFixture.call(editor, url, "create_prefab", {"id" => JSON::Any.new("workshop.yard")})["isError"].as_bool.should be_false
      PrefabFixture.wait_for_import(editor, 1)
      saved = JSON.parse(File.read(File.join(root, "scenes", "yard.json")))
      saved["root"]["children"].as_a.map(&.["id"].as_s).should eq(%w[floor crate])
      # scene.create_prefab names the scene after the current node, numbered when taken.
      editor.unused_asset_id("yard").should eq("workshop.yard_2")

      ids = editor.document.nodes.map(&.id)
      ids.should_not contain("crate")
      ids.should contain("yard/crate")
      editor.document.instance_asset("yard").should eq("workshop.yard")
      editor.selection.should eq("yard")
      # The placement keeps every node where it was.
      %w[crate floor].each do |id|
        moved = Garnet::Scene.new.world_position_3d(editor.document.preview["yard/#{id}"]) - positions[id]
        moved.length.should be < 0.0001
      end
      editor.document.undo.should be_true
      editor.document.nodes.map(&.id).should contain("crate")
      editor.document.redo.should be_true

      # Each override is listed and applied or reverted on its own.
      editor.document.apply([
        Garnet::SceneData::Operation.set("yard/crate", "garnet.transform3d", "y", JSON::Any.new(3.0)),
        Garnet::SceneData::Operation.set("yard/floor", "garnet.transform3d", "y", JSON::Any.new(-1.0)),
      ])
      overrides = PrefabFixture.call(editor, url, "get_overrides", {"node" => JSON::Any.new("yard")})["structuredContent"]
      overrides["changes"].as_a.map { |change| {change["node"].as_s, change["key"].as_s} }.should eq([{"yard/crate", "y"}, {"yard/floor", "y"}])
      router = Garnet::UI::Router.new
      editor.select_node("yard")
      PrefabFixture.click(editor, router, "revert-change:yard/floor:garnet.transform3d:y")
      editor.document.overridden?("yard/floor", "garnet.transform3d", "y").should be_false
      editor.document.overridden?("yard/crate", "garnet.transform3d", "y").should be_true
      PrefabFixture.click(editor, router, "apply-change:yard/crate:garnet.transform3d:y")
      editor.document.overridden?("yard/crate", "garnet.transform3d", "y").should be_false
      yard = JSON.parse(File.read(File.join(root, "scenes", "yard.json")))
      crate = yard["root"]["children"].as_a.find!(&.["id"].==("crate"))
      crate["components"].as_a.find!(&.["type"].==("garnet.transform3d"))["values"]["y"].should eq(3.0)
      session.scene("workshop.yard").dirty?.should be_false
      router.close
    end
  end
end
