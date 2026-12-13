require "spec"
require "http/client"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "file_utils"
require "./workspace"

module MCPFixture
  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  # Sends *body* from another fiber and pumps editor frames until it answers,
  # as the editor's own loop does.
  def self.post(editor : Garnet::Editor::Workspace, url : String, body : String, *,
                token : String? = editor.mcp.try(&.token), headers = HTTP::Headers.new) : HTTP::Client::Response
    headers["Content-Type"] = "application/json"
    headers["Authorization"] = "Bearer #{token}" if token
    done = Channel(HTTP::Client::Response).new(1)
    spawn { done.send(HTTP::Client.post(url, headers: headers, body: body)) }
    deadline = Time.instant + 5.seconds
    loop do
      select
      when response = done.receive
        return response
      else
        raise "The MCP server did not answer" if Time.instant > deadline
        editor.frame(1260_f32, 820_f32)
        Fiber.yield
      end
    end
  end

  def self.rpc(editor, url, method : String, params = {} of String => JSON::Any, id = 1) : JSON::Any
    response = post(editor, url, {"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}.to_json)
    response.status_code.should eq(200)
    JSON.parse(response.body)
  end

  def self.call(editor, url, tool : String, arguments = {} of String => JSON::Any) : JSON::Any
    rpc(editor, url, "tools/call", {"name" => JSON::Any.new(tool), "arguments" => JSON::Any.new(arguments)})["result"]
  end
end

# A linked `.memo` format with one import setting.
Garnet::Content::Importer.register(Garnet::Content::LoaderImporter(String).new("memo", [".memo"],
  settings_fields: [Garnet::Content::SettingField.new("upper", :boolean, JSON::Any.new(false))]) do |source, _settings|
  source.open(&.gets_to_end)
end)

# The workshop project copied with a memo asset, opened in an editor with MCP.
private def with_mcp_project(&)
  root = File.join(Dir.tempdir, "garnet-mcp-assets-#{Random::Secure.hex(6)}")
  source = File.expand_path(".", __DIR__)
  Dir.mkdir_p(File.join(root, "scenes"))
  {"garnet.project.json", "game.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
  Dir.each_child(File.join(source, "scenes")) { |name| File.copy(File.join(source, "scenes", name), File.join(root, "scenes", name)) }
  File.write(File.join(root, "scenes", "todo.memo"), "buy rope")
  font = MCPFixture.font
  factory = ->(_project : Garnet::Editor::Project) { WorkshopProject.registry(font, embedded_assets: false) }
  session = Garnet::Editor::ProjectSession.new(
    Garnet::Editor::Project.open(File.join(root, "garnet.project.json")),
    factory,
    documents: Garnet::Editor::PluginSet.discover.document_registry,
  )
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
  editor.frame(1260_f32, 820_f32)
  yield editor, editor.start_mcp, root
ensure
  editor.try &.close
  FileUtils.rm_rf(root) if root
end

private def with_mcp_editor(&)
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, MCPFixture.font, "workshop-unused.json")
  editor.frame(1260_f32, 820_f32)
  url = editor.start_mcp
  yield editor, url
ensure
  editor.try &.close
end

describe "the editor's MCP server" do
  it "requires its token and a local origin, and answers the MCP handshake" do
    with_mcp_editor do |editor, url|
      url.should match(%r{\Ahttp://127\.0\.0\.1:\d+/mcp\z})
      init = {"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => {"protocolVersion" => "2025-06-18"}}.to_json
      MCPFixture.post(editor, url, init, token: "wrong").status_code.should eq(401)
      foreign = HTTP::Headers{"Origin" => "https://evil.example"}
      MCPFixture.post(editor, url, init, headers: foreign).status_code.should eq(403)
      MCPFixture.post(editor, url, %({"jsonrpc":"2.0","method":"notifications/initialized"})).status_code.should eq(202)
      MCPFixture.post(editor, url, "{nope").body.should contain("-32700")

      response = MCPFixture.post(editor, url, init, headers: HTTP::Headers{"Origin" => "http://localhost:3000"})
      response.headers["Mcp-Session-Id"]?.should_not be_nil
      result = JSON.parse(response.body)["result"]
      result["protocolVersion"].should eq("2025-06-18")
      result["capabilities"]["tools"].as_h.should_not be_nil
      result["instructions"].as_s.should contain("run_command")
      MCPFixture.rpc(editor, url, "initialize", {"protocolVersion" => JSON::Any.new("1999-01-01")})["result"]["protocolVersion"].should eq("2025-06-18")
      MCPFixture.rpc(editor, url, "frobnicate")["error"]["code"].should eq(-32601)

      names = MCPFixture.rpc(editor, url, "tools/list")["result"]["tools"].as_a.map(&.["name"].as_s)
      names.should eq(%w[list_commands run_command get_state get_scene apply_operations select find_nodes get_schema get_overrides apply_to_source extract_materials create_variant create_prefab start_preview stop_preview get_preview set_system keep_runtime_values list_assets set_import_settings reimport_asset find_assets get_asset plan_asset_operations apply_asset_operations undo_asset_operations redo_asset_operations list_trashed_assets validate_assets get_asset_library data_schemas get_data create_data import_csv export_csv list_documents get_document apply_document_operations undo_document redo_document save_document create_document get_document_schema apply_transaction undo_transaction redo_transaction list_transactions list_jobs get_job cancel_job get_logs get_ui get_frame_dump screenshot list_profile_sessions open_profile_session get_profile_summary get_profile_frames get_profile_call_tree get_profile_gpu get_profile_timeline find_hitches get_frame_capture compare_profile_sessions export_profile_trace record_player_profile pull_profile_sessions list_build_profiles create_build_profile check_build_profile build_profile run_build run_build_with_profiling cancel_build list_builds get_build])
    end
  end

  it "runs any mode's commands without switching the user's mode" do
    with_mcp_editor do |editor, url|
      w = Garnet::Editor::Workspace
      listed = MCPFixture.call(editor, url, "list_commands")["structuredContent"]["result"].as_a
      grid = listed.find! { |command| command["id"] == "scene.toggle_grid" }
      {grid["mode"], grid["keys"].as_a.map(&.as_s), grid["enabled"]}.should eq({"scenes", ["g"], true})
      code_only = MCPFixture.call(editor, url, "list_commands", {"mode" => JSON::Any.new("code")})["structuredContent"]["result"].as_a
      code_only.map(&.["mode"]).uniq!.sort_by!(&.to_s).should eq([JSON::Any.new(nil), JSON::Any.new("code")].sort_by!(&.to_s))
      code_only.map(&.["id"].as_s).should contain("code.go_to_definition")

      attention = editor.view.attention
      editor.set_mode("code")
      editor.frame(1260_f32, 820_f32)
      attention.dot?(w.mode_element("scenes")).should be_false
      before = editor.viewport.show_grid?
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("scene.toggle_grid")})["isError"].as_bool.should be_false
      editor.viewport.show_grid?.should eq(!before)
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("scene.view_mode.wireframe")})["isError"].as_bool.should be_false
      editor.viewport.debug_view.wireframe?.should be_true
      editor.mode.should eq("code")
      # What changed in Scenes since the user left it shows on its tab.
      editor.frame(1260_f32, 820_f32)
      attention.dot?(w.mode_element("scenes")).should be_true

      # A command that would switch modes leaves the user where they are.
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("scene.preview")})
      editor.mode.should eq("code")
      editor.viewport.game.should_not be_nil

      # Workspace-wide commands act in the mode asked for.
      rename = JSON.parse(Garnet::SceneData::Operation.rename("rotor", "Agent rotor").to_json)
      MCPFixture.call(editor, url, "apply_operations", {"operations" => JSON::Any.new([rename])})
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("workspace.undo"), "mode" => JSON::Any.new("scenes")})
      editor.document.nodes.find! { |node| node.id == "rotor" }.name.should_not eq("Agent rotor")
      editor.mode.should eq("code")

      # Switching is still possible on purpose, and seeing Scenes clears its dot.
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("workspace.mode.scenes")})
      editor.mode.should eq("scenes")
      editor.frame(1260_f32, 820_f32)
      attention.dot?(w.mode_element("scenes")).should be_false
      attention.dot?(w.mode_element("code")).should be_false
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("no.such")})["isError"].as_bool.should be_true
    end
  end

  it "highlights what changed since the user last saw it" do
    with_mcp_editor do |editor, url|
      w = Garnet::Editor::Workspace
      attention = editor.view.attention
      row = w.node_element("rotor")
      field = w.field_element("rotor", Garnet::Editor::Transform::TYPE, "x")
      editor.select_node("rotor")
      editor.frame(1260_f32, 820_f32)
      editor.frame(1260_f32, 820_f32)
      attention.seen(field).should_not be_nil
      editor.select_node(nil)
      editor.frame(1260_f32, 820_f32)

      operations = [Garnet::SceneData::Operation.rename("rotor", "Spinner"),
                    Garnet::SceneData::Operation.set("rotor", Garnet::Editor::Transform::TYPE, "x", JSON::Any.new(3.0))]
      MCPFixture.call(editor, url, "apply_operations", {"operations" => JSON.parse(operations.to_json)})["isError"].as_bool.should be_false
      editor.frame(1260_f32, 820_f32)
      # The renamed row is on screen; the field isn't, so it waits.
      attention.changed?(row).should be_true
      attention.changed?(field).should be_false
      editor.select_node("rotor")
      editor.frame(1260_f32, 820_f32)
      editor.frame(1260_f32, 820_f32)
      attention.changed?(field).should be_true
      attention.changed?(w.entity_element("rotor")).should be_true
      attention.changed?(w.component_element("rotor", Garnet::Editor::Transform::TYPE)).should be_true
      editor.view.needs_frame?.should be_true

      # The inspector's tab gets a dot when the selected entity changed while it was hidden.
      editor.docks.collapse(:inspector, true)
      editor.frame(1260_f32, 820_f32)
      again = Garnet::SceneData::Operation.set("rotor", Garnet::Editor::Transform::TYPE, "x", JSON::Any.new(4.0))
      MCPFixture.call(editor, url, "apply_operations", {"operations" => JSON.parse([again].to_json)})
      editor.frame(1260_f32, 820_f32)
      attention.dot?(Garnet::UI::DockLayout.panel_anchor(:inspector)).should be_true
    end
  end

  it "keeps inspector fields and the scene running in Preview in step, both ways" do
    with_mcp_editor do |editor, _url|
      w = Garnet::Editor::Workspace
      type = Garnet::Editor::Transform::TYPE
      attention = editor.view.attention
      editor.select_node("rotor")
      editor.frame(1260_f32, 820_f32)
      editor.play
      editor.frame(1260_f32, 820_f32)
      editor.frame(1260_f32, 820_f32)
      game = editor.viewport.game || raise "Preview isn't running"
      rotor = game["rotor"]

      # Game code moves the rotor: the inspector shows it, and it glows.
      authored_y = editor.document.property?("rotor", type, "y")
      (rotor.world || raise "The rotor isn't running").query(Garnet::Mut(Garnet::Scene::Components::Transform3D)) do |entity, live|
        live.value = Garnet::SceneData::Transform3D.new(Garnet::Math::Vec3.new(7, 0, 0)).component if entity.same?(rotor)
      end
      frame = editor.frame(1260_f32, 820_f32)
      shown = frame.accessibility.find! { |node| node.test_id == "field:#{type}:x" }
      shown.value.should eq("7.0")
      attention.changed?(w.field_element("rotor", type, "x")).should be_true
      editor.document.property?("rotor", type, "y").should eq(authored_y) # the authored scene is untouched

      # The inspector writes: the running rotor and the authored scene both take it.
      column = frame.find(test_id: "field:#{type}:x").first.parent || raise "The x field has no column"
      column[Garnet::UI::Bind].bindings.first.as(Garnet::UI::ValueBinding(JSON::Any?)).write(JSON::Any.new(2.5))
      Garnet::SceneData::Transform3D.from(rotor[Garnet::Scene::Components::Transform3D]).position.x.should eq(2.5_f32)
      editor.document.property?("rotor", type, "x").should eq(JSON::Any.new(2.5))
      frame = editor.frame(1260_f32, 820_f32)
      frame.accessibility.find! { |node| node.test_id == "field:#{type}:x" }.value.should eq("2.5")

      # Stopping Preview shows the authored values again.
      editor.stop
      frame = editor.frame(1260_f32, 820_f32)
      frame.accessibility.find! { |node| node.test_id == "field:#{type}:x" }.value.should eq("2.5")
    end
  end

  it "edits the open scene through undoable operations, with structured errors" do
    with_mcp_editor do |editor, url|
      revision = editor.document.revision
      rename = JSON.parse(Garnet::SceneData::Operation.rename("rotor", "Agent rotor").to_json)
      result = MCPFixture.call(editor, url, "apply_operations", {"operations" => JSON::Any.new([rename])})
      result["isError"].as_bool.should be_false
      editor.document.nodes.find! { |node| node.id == "rotor" }.name.should eq("Agent rotor")
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("workspace.undo")})
      editor.document.nodes.find! { |node| node.id == "rotor" }.name.should_not eq("Agent rotor")

      ghost = JSON.parse(Garnet::SceneData::Operation.rename("ghost", "Boo").to_json)
      failed = MCPFixture.call(editor, url, "apply_operations", {"operations" => JSON::Any.new([ghost])})
      failed["isError"].as_bool.should be_true
      {failed["structuredContent"]["code"], failed["structuredContent"]["path"]}.should eq({"unknown_entity", "ghost"})
      stale = MCPFixture.call(editor, url, "apply_operations", {"operations" => JSON::Any.new([rename]), "revision" => JSON::Any.new(revision.to_i64 + 100)})
      stale["structuredContent"]["code"].should eq("revision_conflict")

      scene = MCPFixture.call(editor, url, "get_scene")["structuredContent"]
      scene["document"]["version"].should eq(1)
      MCPFixture.call(editor, url, "select", {"ids" => JSON::Any.new([JSON::Any.new("rotor")])})
      editor.selection.should eq("rotor")
      MCPFixture.call(editor, url, "select", {"ids" => JSON::Any.new([JSON::Any.new("ghost")])})["structuredContent"]["code"].should eq("unknown_entity")
      state = MCPFixture.call(editor, url, "get_state")["structuredContent"]
      {state["mode"], state["selection"].as_a.map(&.as_s), state["can_redo"].as_bool}.should eq({"scenes", ["rotor"], true})
    end
  end

  it "serves schemas, logs, the UI tree and screenshots" do
    with_mcp_editor do |editor, url|
      schema = MCPFixture.call(editor, url, "get_schema", {"kind" => JSON::Any.new("scene")})["structuredContent"]
      schema["title"].should eq("Garnet scene document")
      MCPFixture.call(editor, url, "get_schema", {"kind" => JSON::Any.new("operations")})["structuredContent"]["type"].should eq("array")

      logs = MCPFixture.call(editor, url, "get_logs")["structuredContent"]
      logs["entries"].as_a.map(&.["message"].as_s).should contain("Agents can connect to #{url}")
      latest = logs["latest"].as_i64
      MCPFixture.call(editor, url, "get_logs", {"after" => JSON::Any.new(latest)})["structuredContent"]["entries"].as_a.should be_empty

      ui = MCPFixture.call(editor, url, "get_ui")["structuredContent"]["nodes"].as_a
      ui.map(&.["test_id"]?.try(&.as_s)).should contain("mode:scenes")

      MCPFixture.call(editor, url, "screenshot")["isError"].as_bool.should be_true
      waiting = [] of Proc(Bytes, Nil)
      editor.screenshot_provider = ->(deliver : Proc(Bytes, Nil)) { waiting << deliver; nil }
      done = Channel(JSON::Any).new(1)
      body = {"jsonrpc" => "2.0", "id" => 9, "method" => "tools/call", "params" => {"name" => "screenshot", "arguments" => {} of String => String}}.to_json
      token = editor.mcp.try(&.token)
      spawn do
        response = HTTP::Client.post(url, headers: HTTP::Headers{"Content-Type" => "application/json", "Authorization" => "Bearer #{token}"}, body: body)
        done.send(JSON.parse(response.body))
      end
      until waiting.size == 1
        editor.frame(1260_f32, 820_f32)
        Fiber.yield
      end
      # The host answers after a later frame.
      editor.frame(1260_f32, 820_f32)
      waiting.first.call(Bytes[0x89, 0x50, 0x4E, 0x47])
      image = done.receive["result"]["content"].as_a.first
      {image["type"], image["mimeType"], image["data"]}.should eq({"image", "image/png", Base64.strict_encode(Bytes[0x89, 0x50, 0x4E, 0x47])})
    end
  end

  it "lists assets, changes import settings and reimports them" do
    with_mcp_project do |editor, url, root|
      listed = MCPFixture.call(editor, url, "list_assets", {"kind" => JSON::Any.new("memo")})["structuredContent"]["result"].as_a
      listed.size.should eq(1)
      memo = listed.first
      # Sidecars keep only values that differ from the importer's defaults.
      memo["settings"].should eq(JSON.parse(%({})))
      memo["effective_settings"].should eq(JSON.parse(%({"upper":false})))
      memo["fields"].as_a.first["key"].should eq("upper")
      id = memo["id"]

      result = MCPFixture.call(editor, url, "set_import_settings", {"id" => id, "settings" => JSON.parse(%({"upper":true}))})
      result["isError"].as_bool.should be_false
      sidecar = JSON.parse(File.read(File.join(root, "scenes", "todo.memo#{Garnet::Content::AssetDatabase::SIDECAR}")))
      sidecar["settings"]["upper"].as_bool.should be_true
      deadline = Time.instant + 10.seconds
      until editor.log_buffer.entries.any?(&.message.includes?("Refreshed project assets"))
        raise "The reimport did not finish" if Time.instant > deadline
        editor.frame(1260_f32, 820_f32)
        sleep 5.milliseconds
      end

      bad = MCPFixture.call(editor, url, "set_import_settings", {"id" => id, "settings" => JSON.parse(%({"upper":"yes"}))})
      bad["isError"].as_bool.should be_true

      reimported = MCPFixture.call(editor, url, "reimport_asset", {"id" => id})["structuredContent"]
      File.exists?(reimported["artifact"].as_s).should be_true
    end
  end

  it "reports that asset tools need an open project" do
    with_mcp_editor do |editor, url|
      MCPFixture.call(editor, url, "list_assets")["isError"].as_bool.should be_true
      MCPFixture.call(editor, url, "list_documents")["isError"].as_bool.should be_true
    end
  end

  it "lists, reads and cancels background jobs" do
    with_mcp_editor do |editor, url|
      job = editor.job_runner.submit("Agent bake") do |progress|
        progress.report(0.3, "texels")
        until progress.cancelled?
          sleep 1.millisecond
        end
        progress.check!
      end
      until job.message == "texels"
        editor.frame(1260_f32, 820_f32)
        sleep 1.millisecond
      end
      listed = MCPFixture.call(editor, url, "list_jobs", {"active" => JSON::Any.new(true)})["structuredContent"]
      listed["active"].as_bool.should be_true
      listed["jobs"].as_a.map { |entry| {entry["title"], entry["state"], entry["message"]} }.should eq([{"Agent bake", "running", "texels"}])
      id = JSON::Any.new(job.id.to_i64)
      MCPFixture.call(editor, url, "get_job", {"id" => id})["structuredContent"]["progress"].should eq(0.3)
      MCPFixture.call(editor, url, "cancel_job", {"id" => id})["structuredContent"]["cancel_requested"].as_bool.should be_true
      until job.finished?
        editor.frame(1260_f32, 820_f32)
        sleep 1.millisecond
      end
      MCPFixture.call(editor, url, "get_job", {"id" => id})["structuredContent"]["state"].should eq("cancelled")
      MCPFixture.call(editor, url, "get_job", {"id" => JSON::Any.new(999_i64)})["isError"].as_bool.should be_true
    end
  end

  it "applies, lists, undoes and redoes multi-document transactions" do
    with_mcp_project do |editor, url, _root|
      rename = ->(node : String, label : String) { JSON.parse(Garnet::SceneData::Operation.rename(node, label).to_json) }
      documents = JSON.parse([
        {"document" => "workshop.main", "operations" => [rename.call("crate", "Agent crate")]},
        {"document" => "workshop.beacon", "operations" => [rename.call("lamp", "Agent lamp")]},
      ].to_json)
      preview = MCPFixture.call(editor, url, "apply_transaction", {"documents" => documents, "dry_run" => JSON::Any.new(true)})["structuredContent"]
      preview["documents"].as_a.map(&.["document"].as_s).should eq(%w[workshop.main workshop.beacon])
      editor.session.try(&.transactions.last_undo).should be_nil

      applied = MCPFixture.call(editor, url, "apply_transaction", {"label" => JSON::Any.new("Rename props"), "documents" => documents})
      applied["isError"].as_bool.should be_false
      applied["structuredContent"]["label"].should eq("Rename props")
      MCPFixture.call(editor, url, "get_state")["structuredContent"]["transaction_undo"].should eq("Rename props")
      listed = MCPFixture.call(editor, url, "list_transactions")["structuredContent"]
      {listed["undo"].as_a.size, listed["can_undo"].as_bool}.should eq({1, true})

      session = editor.session || fail "no session"
      lamp = -> { session.scene("workshop.beacon").document.nodes.find!(&.id.==("lamp")).name }
      MCPFixture.call(editor, url, "undo_transaction")["isError"].as_bool.should be_false
      lamp.call.should_not eq("Agent lamp")
      MCPFixture.call(editor, url, "redo_transaction")["isError"].as_bool.should be_false
      lamp.call.should eq("Agent lamp")

      bad = JSON.parse([{"document" => "workshop.main", "operations" => [rename.call("ghost", "Boo")]}].to_json)
      failed = MCPFixture.call(editor, url, "apply_transaction", {"documents" => bad})["structuredContent"]
      {failed["code"], failed["path"]}.should eq({"unknown_entity", "workshop.main:ghost"})
    end
  end

  it "lists, creates, edits, undoes, redoes, saves and exports schemas for generalized asset documents" do
    with_mcp_project do |editor, url, root|
      listed = MCPFixture.call(editor, url, "list_documents")["structuredContent"]
      listed["kinds"].as_a.map(&.as_s).should contain("mcp_note")
      listed["kinds"].as_a.map(&.as_s).should contain("data")

      schema = MCPFixture.call(editor, url, "get_document_schema", {"kind" => JSON::Any.new("mcp_note")})["structuredContent"]
      schema["title"].should eq("MCP note document")
      op_schema = MCPFixture.call(editor, url, "get_document_schema",
        {"kind" => JSON::Any.new("mcp_note"), "operations" => JSON::Any.new(true)})["structuredContent"]
      op_schema["title"].should eq("MCP note operations")

      created = MCPFixture.call(editor, url, "create_document", {
        "id"      => JSON::Any.new("welcome_note"),
        "kind"    => JSON::Any.new("mcp_note"),
        "path"    => JSON::Any.new("welcome.mcpnote.json"),
        "options" => JSON::Any.new({"title" => JSON::Any.new("Welcome")}),
      })
      created["isError"].as_bool.should be_false
      deadline = Time.instant + 10.seconds
      until editor.log_buffer.entries.any?(&.message.includes?("Refreshed project assets"))
        raise "The create_document import did not finish" if Time.instant > deadline
        editor.frame(1260_f32, 820_f32)
        sleep 5.milliseconds
      end

      doc = MCPFixture.call(editor, url, "get_document", {"document" => JSON::Any.new("welcome_note")})["structuredContent"]
      doc["kind"].should eq("mcp_note")
      doc["revision"].should eq(0)
      doc["value"]["title"].should eq("Welcome")

      edited = MCPFixture.call(editor, url, "apply_document_operations", {
        "document"   => JSON::Any.new("welcome_note"),
        "operations" => JSON::Any.new([JSON.parse(%({"op":"set_title","title":"Updated"}))]),
        "revision"   => JSON::Any.new(0_i64),
      })["structuredContent"]
      edited["revision"].should eq(1)
      edited["dirty"].as_bool.should be_true
      edited["can_undo"].as_bool.should be_true

      # apply_operations with `document` routes to any registered document kind too.
      edited2 = MCPFixture.call(editor, url, "apply_operations", {
        "document"   => JSON::Any.new("welcome_note"),
        "operations" => JSON::Any.new([JSON.parse(%({"op":"set_title","title":"Final"}))]),
        "revision"   => JSON::Any.new(1_i64),
      })["structuredContent"]
      edited2["revision"].should eq(2)

      # Stale revision fails with revision_conflict.
      stale = MCPFixture.call(editor, url, "apply_document_operations", {
        "document"   => JSON::Any.new("welcome_note"),
        "operations" => JSON::Any.new([JSON.parse(%({"op":"set_title","title":"Nope"}))]),
        "revision"   => JSON::Any.new(0_i64),
      })
      stale["isError"].as_bool.should be_true
      stale["structuredContent"]["code"].should eq("revision_conflict")

      undone = MCPFixture.call(editor, url, "undo_document", {"document" => JSON::Any.new("welcome_note")})["structuredContent"]
      undone["undid"].as_bool.should be_true
      MCPFixture.call(editor, url, "get_document", {"document" => JSON::Any.new("welcome_note")})["structuredContent"]["value"]["title"].should eq("Updated")

      redone = MCPFixture.call(editor, url, "redo_document", {"document" => JSON::Any.new("welcome_note")})["structuredContent"]
      redone["redid"].as_bool.should be_true

      saved = MCPFixture.call(editor, url, "save_document", {"document" => JSON::Any.new("welcome_note")})["structuredContent"]
      saved["dirty"].as_bool.should be_false
      File.read(File.join(root, "scenes", "welcome.mcpnote.json")).should contain("Final")

      bad_kind = MCPFixture.call(editor, url, "get_document_schema", {"kind" => JSON::Any.new("missing_kind")})
      bad_kind["isError"].as_bool.should be_true
      bad_kind["structuredContent"]["code"].should eq("unknown_kind")
    end
  end
end

class MCPNoteDocument < Garnet::SceneData::AssetDocument
  getter revision : UInt64 = 0_u64
  @title : String
  @undo = [] of String
  @redo = [] of String

  def initialize(source : String | JSON::Any)
    obj = (source.is_a?(String) ? JSON.parse(source) : source).as_h
    @title = obj["title"].as_s
  end

  def kind : String
    "mcp_note"
  end

  def tree : JSON::Any
    JSON::Any.new({"title" => JSON::Any.new(@title)})
  end

  def to_json : String
    tree.to_pretty_json + "\n"
  end

  def validate : Nil
    raise Garnet::SceneData::Error.new("title cannot be empty", code: "invalid_value", path: "title") if @title.empty?
  end

  def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
    if expected_revision && expected_revision != @revision
      raise Garnet::SceneData::Error.new("Revision conflict", code: "revision_conflict",
        expected: expected_revision.to_s, actual: @revision.to_s)
    end
    before = @title
    next_title = @title
    operations.each do |item|
      obj = item.as_h
      raise Garnet::SceneData::Error.new("Unknown op", code: "invalid_value", path: "op") unless obj["op"]?.try(&.as_s?) == "set_title"
      next_title = obj["title"].as_s
    end
    raise Garnet::SceneData::Error.new("title cannot be empty", code: "invalid_value", path: "title") if next_title.empty?
    @undo << @title
    @redo.clear
    @title = next_title
    @revision += 1
    [JSON::Any.new({"op" => JSON::Any.new("set_title"), "title" => JSON::Any.new(before)})]
  end

  def undo : Bool
    return false if @undo.empty?
    @redo << @title
    @title = @undo.pop
    @revision += 1
    true
  end

  def redo : Bool
    return false if @redo.empty?
    @undo << @title
    @title = @redo.pop
    @revision += 1
    true
  end

  def can_undo? : Bool
    !@undo.empty?
  end

  def can_redo? : Bool
    !@redo.empty?
  end
end

class MCPNoteDocumentType < Garnet::SceneData::DocumentType
  def kind : String
    "mcp_note"
  end

  def open(registry : Garnet::SceneData::Registry, source : String | JSON::Any) : Garnet::SceneData::AssetDocument
    MCPNoteDocument.new(source)
  end

  def document_schema(registry : Garnet::SceneData::Registry, subschema : String? = nil) : JSON::Any
    JSON.parse(%({"title":"MCP note document","type":"object","required":["title"],"properties":{"title":{"type":"string"}}}))
  end

  def operations_schema(registry : Garnet::SceneData::Registry) : JSON::Any
    JSON.parse(%({"title":"MCP note operations","type":"array","items":{"type":"object","required":["op","title"]}}))
  end

  def create_blank(registry : Garnet::SceneData::Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : Garnet::SceneData::AssetDocument
    MCPNoteDocument.new(JSON::Any.new({"title" => JSON::Any.new(options["title"]?.try(&.as_s?) || "Note")}))
  end

  def importer(registry : Garnet::SceneData::Registry) : Garnet::Content::Importer?
    Garnet::Content::LoaderImporter(String).new("mcp_note", [".mcpnote.json"]) { |source, _| source.open(&.gets_to_end) }
  end
end

@[Garnet::Editor::Plugin(id: "spec.mcp_notes")]
class MCPNoteDocumentPlugin < Garnet::Editor::DocumentPlugin
  def register(documents : Garnet::SceneData::DocumentRegistry) : Nil
    documents.register(MCPNoteDocumentType.new)
  end
end
