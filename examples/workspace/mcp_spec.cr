require "spec"
require "http/client"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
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
      names.should eq(%w[list_commands run_command get_state get_scene apply_operations select get_schema get_logs get_ui screenshot])
    end
  end

  it "runs any mode's commands without switching the user's mode" do
    with_mcp_editor do |editor, url|
      listed = MCPFixture.call(editor, url, "list_commands")["structuredContent"]["result"].as_a
      grid = listed.find! { |command| command["id"] == "scene.toggle_grid" }
      {grid["mode"], grid["keys"].as_a.map(&.as_s), grid["enabled"]}.should eq({"scenes", ["g"], true})
      code_only = MCPFixture.call(editor, url, "list_commands", {"mode" => JSON::Any.new("code")})["structuredContent"]["result"].as_a
      code_only.map(&.["mode"]).uniq!.should eq([JSON::Any.new(nil)])

      editor.set_mode("code")
      before = editor.viewport.show_grid?
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("scene.toggle_grid")})["isError"].as_bool.should be_false
      editor.viewport.show_grid?.should eq(!before)
      editor.mode.should eq("code")
      attention = editor.view.attention
      attention.notified?(Garnet::Editor::Workspace.mode_tab_element("scenes")).should be_true
      attention.pending?(Garnet::Editor::Workspace.command_element("scene.toggle_grid")).should be_true

      # A command that would switch modes leaves the user where they are.
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("scene.preview")})
      editor.mode.should eq("code")

      # Workspace-wide commands act in the mode asked for.
      rename = JSON.parse(Garnet::SceneData::Operation.rename("rotor", "Agent rotor").to_json)
      MCPFixture.call(editor, url, "apply_operations", {"operations" => JSON::Any.new([rename])})
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("workspace.undo"), "mode" => JSON::Any.new("scenes")})
      editor.document.nodes.find! { |node| node.id == "rotor" }.name.should_not eq("Agent rotor")
      editor.mode.should eq("code")

      # Switching is still possible on purpose.
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("workspace.mode.scenes")})
      editor.mode.should eq("scenes")
      editor.frame(1260_f32, 820_f32)
      attention.notified?(Garnet::Editor::Workspace.mode_tab_element("scenes")).should be_false
      attention.notified?(Garnet::Editor::Workspace.mode_tab_element("code")).should be_false
      MCPFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("no.such")})["isError"].as_bool.should be_true
    end
  end

  it "highlights what an agent changed once the user can see it" do
    with_mcp_editor do |editor, url|
      attention = editor.view.attention
      row = Garnet::Editor::Workspace.node_element("rotor")
      field = Garnet::Editor::Workspace.field_element("rotor", Garnet::Editor::Transform::TYPE, "x")
      editor.select_node(nil)
      editor.frame(1260_f32, 820_f32)
      set = JSON.parse(Garnet::SceneData::Operation.set("rotor", Garnet::Editor::Transform::TYPE, "x", JSON::Any.new(3.0)).to_json)
      MCPFixture.call(editor, url, "apply_operations", {"operations" => JSON::Any.new([set])})["isError"].as_bool.should be_false
      attention.pending?(field).should be_true
      editor.frame(1260_f32, 820_f32)
      # The hierarchy row is on screen; the inspector field waits for a selection.
      attention.glowing?(row).should be_true
      attention.pending?(field).should be_true
      editor.select_node("rotor")
      editor.frame(1260_f32, 820_f32)
      editor.frame(1260_f32, 820_f32)
      attention.pending?(field).should be_false
      attention.glowing?(field).should be_true
      editor.view.needs_frame?.should be_true
    end
  end

  it "maps scene operations to the elements they change" do
    with_mcp_editor do |editor, _url|
      w = Garnet::Editor::Workspace
      op = Garnet::SceneData::Operation
      attention = editor.view.attention
      editor.attend([op.rename("rotor", "Spinner"), op.remove_node("gone"), op.duplicate("rotor", "rotor_copy"),
                     op.add_component("rotor", "garnet.light3d", {} of String => JSON::Any),
                     op.set_override("instance", "door", "garnet.light3d", "intensity", JSON::Any.new(2))],
        {"gone" => "parent_of_gone"} of String => String?)
      [w.node_element("rotor"), w.entity_element("rotor"), w.node_element("parent_of_gone"), w.node_element("rotor_copy"),
       w.component_element("rotor", "garnet.light3d"), w.node_element("instance"),
       w.field_element("instance/door", "garnet.light3d", "intensity")].each do |element|
        attention.pending?(element).should be_true
      end
      attention.notified?(Garnet::UI::DockLayout.tab_anchor(:inspector)).should be_true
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
      editor.selection.get.should eq("rotor")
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
end
