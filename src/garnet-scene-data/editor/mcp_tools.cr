require "./mcp"
require "./headless"
require "./workspace"

class Garnet::Editor::Workspace
  # Instructions agents get when they connect.
  MCP_INSTRUCTIONS = <<-TEXT
    This server is a running Garnet editor. Work through it the way a user would:
    list_commands and run_command use the command palette (saving, tools,
    building, playing). Commands run in any mode without switching what the
    user sees; workspace.mode.* commands switch it. get_scene and
    apply_operations read and edit the open scene with the same undoable
    operations as the editor UI (see get_schema for their JSON Schemas);
    list_assets, set_import_settings and reimport_asset manage the
    project's assets; get_logs reads the console; get_ui and screenshot show what is on screen.
    Your changes appear in the editor immediately (values that changed glow
    when the user next sees them) and can be undone with the workspace.undo
    command.
    TEXT

  @mcp : MCP::Server?
  @last_frame : Garnet::UI::Frame?
  @pending_screenshots = [] of Proc(Bytes, Nil)

  # Supplies screenshots of the editor window: the editor host sets it, and
  # it calls back with PNG bytes after the next frame.
  property screenshot_provider : Proc(Proc(Bytes, Nil), Nil)?

  # The running MCP server, if any.
  def mcp : MCP::Server?
    @mcp
  end

  # Starts the editor's MCP server on `127.0.0.1:port` and returns its URL.
  def start_mcp(port : Int32 = 0, token : String = Random::Secure.hex(24)) : String
    raise "The editor's MCP server is already running" if @mcp
    server = MCP::Server.new(mcp_tools, token, instructions: MCP_INSTRUCTIONS)
    url = server.start(port)
    @mcp = server
    log("Agents can connect to #{url}")
    url
  end

  # Runs queued MCP calls; called every frame.
  protected def process_mcp : Nil
    @mcp.try &.process
  end

  # Remembers the frame for `get_ui`.
  protected def remember_frame(frame : Garnet::UI::Frame) : Nil
    @last_frame = frame
  end

  protected def stop_mcp : Nil
    @mcp.try &.close
    @mcp = nil
  end

  # The tools the editor's MCP server offers.
  def mcp_tools : Array(MCP::Tool)
    command_tools + scene_tools + asset_tools + inspection_tools
  end

  private def asset_tools : Array(MCP::Tool)
    [
      tool("list_assets", "The open project's assets: id, GUID, kind, path, revision, import settings and the importer's setting fields.",
        {"kind" => {"type" => "string", "description" => "Only assets of this kind, such as texture or model"}}) do |args, reply|
        session = asset_session
        entries = session.database.entries(args["kind"]?.try(&.as_s?))
        reply.call(MCP::Reply.json(JSON::Any.new(entries.map { |entry| Headless.asset_json(session.database, entry) })))
      end,
      tool("set_import_settings", "Changes import settings of an asset (checked against its importer's fields) and reimports it " \
                                  "in the background, as editing them in the inspector does.",
        {"id"       => {"type" => "string", "description" => "An asset id from list_assets"},
         "settings" => {"type" => "object", "description" => "Settings to change, such as {\"mipmaps\": true}"}}, ["id", "settings"]) do |args, reply|
        session = asset_session
        id = args["id"].as_s
        settings = session.database.settings(id).as_h.dup
        args["settings"].as_h.each { |key, value| settings[key] = value }
        session.update_asset_settings(id, JSON::Any.new(settings))
        log("An agent changed the import settings of #{id}")
        reply.call(MCP::Reply.json(Headless.asset_json(session.database, session.database.entry(id))))
      end,
      tool("reimport_asset", "Imports an asset again, replacing its cached artifact.",
        {"id" => {"type" => "string", "description" => "An asset id from list_assets"}}, ["id"]) do |args, reply|
        session = asset_session
        id = args["id"].as_s
        artifact = session.database.reimport(id)
        log("An agent reimported #{id}")
        reply.call(MCP::Reply.json(Headless.asset_json(session.database, session.database.entry(id), artifact)))
      end,
    ]
  end

  private def asset_session : E::ProjectSession
    @project_session || raise ArgumentError.new("Asset tools need an open project")
  end

  private def command_tools : Array(MCP::Tool)
    [
      tool("list_commands", "Lists the editor's commands (the command palette): id, title, category, the mode it belongs to " \
                            "(null for workspace-wide ones), shortcuts and whether it is enabled now.",
        {"mode" => {"type" => "string", "description" => "Only commands of this mode and workspace-wide ones"}}) do |args, reply|
        list = @commands.to_a
        if wanted = args["mode"]?.try(&.as_s?)
          list = list.select { |command| command.mode.nil? || command.mode == wanted }
        end
        reply.call(MCP::Reply.json(JSON.parse(list.map { |command| command_json(command) }.to_json)))
      end,
      tool("run_command", "Runs an editor command by id, in any mode, without switching the mode the user sees " \
                          "(workspace.mode.* commands do switch it). Workspace-wide commands such as workspace.undo act in " \
                          "`mode` if given, else the user's mode. Fails if the command is disabled.",
        {"id"   => {"type" => "string", "description" => "A command id from list_commands, such as scene.toggle_grid"},
         "mode" => {"type" => "string", "description" => "The mode a workspace-wide command acts in, such as scenes or code"}}, ["id"]) do |args, reply|
        id = args["id"].as_s
        entry = @commands[id]
        unless entry.enabled?
          next reply.call(MCP::Reply.failure("#{id} can't run right now", JSON::Any.new({"code" => JSON::Any.new("disabled"), "path" => JSON::Any.new(id)})))
        end
        run_remote_command(id, args["mode"]?.try(&.as_s?))
        reply.call(MCP::Reply.json(JSON::Any.new({"ran" => JSON::Any.new(id), "mode" => JSON::Any.new(mode)})))
      end,
    ]
  end

  private def scene_tools : Array(MCP::Tool)
    [
      tool("get_state", "The editor's state: project, active mode and the available modes, open scenes, the active scene's revision and history, and the selection.") do |_args, reply|
        reply.call(MCP::Reply.json(editor_state))
      end,
      tool("get_scene", "The open scene's authored document (version 1 JSON) and its revision.") do |_args, reply|
        reply.call(MCP::Reply.json(JSON::Any.new({"scene" => JSON::Any.new(active_scene_id), "revision" => JSON::Any.new(document.revision.to_i64),
                                                  "document" => JSON.parse(document.to_json)})))
      end,
      tool("apply_operations", "Applies scene operations to the open scene as one undoable edit (see get_schema operations). " \
                               "Errors report a code, the path of the offending value and what was expected.",
        {"operations" => {"type" => "array", "items" => {"type" => "object"}, "description" => "Operations such as {\"op\":\"rename\",\"node\":\"gate\",\"name\":\"Front gate\"}"},
         "revision"   => {"type" => "integer", "description" => "Fail unless the scene is still at this revision"}}, ["operations"]) do |args, reply|
        operations = args["operations"].as_a.map { |item| SceneData::Operation.parse(item) }
        if expected = args["revision"]?.try(&.as_i64?)
          operations = operations.map(&.at(expected.to_u64))
        end
        document.apply(operations)
        log("An agent applied #{operations.size} scene operation#{operations.size == 1 ? "" : "s"}")
        reply.call(MCP::Reply.json(JSON::Any.new({"scene" => JSON::Any.new(active_scene_id), "revision" => JSON::Any.new(document.revision.to_i64)})))
      end,
      tool("select", "Selects scene nodes by id (an empty list clears the selection).",
        {"ids" => {"type" => "array", "items" => {"type" => "string"}}}, ["ids"]) do |args, reply|
        ids = args["ids"].as_a.map(&.as_s)
        missing = ids.reject { |id| document.preview[id]? }
        unless missing.empty?
          next reply.call(MCP::Reply.failure("Unknown nodes #{missing.join(", ")}", JSON::Any.new({"code" => JSON::Any.new("unknown_entity"), "path" => JSON::Any.new(missing.first)})))
        end
        select_nodes(ids)
        reply.call(MCP::Reply.json(JSON::Any.new({"selection" => JSON.parse(@selected.get.to_json)})))
      end,
      tool("get_schema", "JSON Schema of this project's scene documents (scene) or of scene operations (operations).",
        {"kind" => {"enum" => ["scene", "operations"]}}, ["kind"]) do |args, reply|
        schema = args["kind"].as_s == "scene" ? SceneData::JSONSchema.document(@registry) : SceneData::JSONSchema.operations
        reply.call(MCP::Reply.json(schema))
      end,
    ]
  end

  private def inspection_tools : Array(MCP::Tool)
    [
      tool("get_logs", "Console entries newer than a sequence number, oldest first, with any structured error.",
        {"after"   => {"type" => "integer", "description" => "Only entries after this sequence (default 0)"},
         "minimum" => {"enum" => ["debug", "info", "notice", "warn", "error", "fatal"], "description" => "Lowest severity (default info)"}}) do |args, reply|
        after = args["after"]?.try(&.as_i64?).try(&.to_u64) || 0_u64
        minimum = ::Log::Severity.parse?(args["minimum"]?.try(&.as_s?) || "info") || ::Log::Severity::Info
        entries = @log_buffer.entries(after, minimum)
        reply.call(MCP::Reply.json(JSON::Any.new({"latest" => JSON::Any.new(@log_buffer.sequence.to_i64), "entries" => JSON.parse(entries.to_json)})))
      end,
      tool("get_ui", "The editor UI's accessibility tree from the last frame: role, label, value, test id, bounds and state of each visible element.") do |_args, reply|
        frame = @last_frame || raise ArgumentError.new("The editor hasn't drawn a frame yet")
        nodes = frame.accessibility.map do |node|
          bounds = node.bounds
          values = {"role" => JSON::Any.new(node.role.to_s.underscore), "enabled" => JSON::Any.new(node.enabled),
                    "bounds" => JSON::Any.new([bounds.x, bounds.y, bounds.width, bounds.height].map { |edge| JSON::Any.new(edge.round(1).to_f64) })}
          node.label.try { |text| values["label"] = JSON::Any.new(text) }
          node.value.try { |text| values["value"] = JSON::Any.new(text) }
          node.test_id.try { |id| values["test_id"] = JSON::Any.new(id) }
          values["focused"] = JSON::Any.new(true) if node.focused
          JSON::Any.new(values)
        end
        reply.call(MCP::Reply.json(JSON::Any.new({"mode" => JSON::Any.new(mode), "nodes" => JSON::Any.new(nodes)})))
      end,
      tool("screenshot", "A PNG of the editor window, taken after the next frame.") do |_args, reply|
        provider = screenshot_provider || raise ArgumentError.new("Screenshots need the editor window; this editor has none")
        provider.call(->(png : Bytes) { reply.call(MCP::Reply.png(png, "The Garnet editor in the #{mode} mode")); nil })
      end,
    ]
  end

  private def tool(name : String, description : String, &run : Hash(String, JSON::Any), Proc(MCP::Reply, Nil) -> Nil) : MCP::Tool
    MCP::Tool.new(name, description, JSON.parse(%({"type":"object","properties":{},"additionalProperties":false})), run)
  end

  # *properties* is any JSON-serializable map of argument name to schema.
  private def tool(name : String, description : String, properties : P, required = [] of String,
                   &run : Hash(String, JSON::Any), Proc(MCP::Reply, Nil) -> Nil) : MCP::Tool forall P
    schema = JSON.parse({"type" => JSON.parse(%("object")), "properties" => JSON.parse(properties.to_json),
                         "required" => JSON.parse(required.to_json), "additionalProperties" => JSON::Any.new(false)}.to_json)
    MCP::Tool.new(name, description, schema, run)
  end

  private def command_json(command : E::Command) : Hash(String, JSON::Any)
    {"id" => JSON::Any.new(command.id), "title" => JSON::Any.new(command.title), "category" => JSON::Any.new(command.category),
     "mode" => JSON::Any.new(command.mode), "keys" => JSON.parse(@keymap.keys(command.id).to_json),
     "enabled" => JSON::Any.new(command.enabled?)}
  end

  private def active_scene_id : String?
    @project_session.try(&.active_id)
  end

  private def editor_state : JSON::Any
    session = @project_session
    state = {
      "mode"      => JSON::Any.new(mode),
      "modes"     => JSON.parse(@plugins.modes.map { |info| {"id" => info.id, "title" => info.title} }.to_json),
      "scene"     => JSON::Any.new(active_scene_id),
      "revision"  => JSON::Any.new(document.revision.to_i64),
      "can_undo"  => JSON::Any.new(document.can_undo?),
      "can_redo"  => JSON::Any.new(document.can_redo?),
      "selection" => JSON.parse(@selected.get.to_json),
    }
    if session
      state["project"] = JSON::Any.new(session.project.name)
      state["open_scenes"] = JSON.parse(session.scene_ids.to_json)
      state["dirty"] = JSON::Any.new(session.active.dirty?)
    end
    JSON::Any.new(state)
  end
end
