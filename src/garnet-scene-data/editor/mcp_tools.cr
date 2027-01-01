require "./mcp"
require "./headless"
require "./workspace"
require "./profile_sessions"
require "./release_tools"

class Garnet::Editor::Workspace
  # Instructions agents get when they connect.
  MCP_INSTRUCTIONS = <<-TEXT
    This server is a running Garnet editor. Work through it the way a user would:
    Use get_mode_context to inspect the visible tab's live selection and
    document. The selection at the top of get_state belongs to Scenes.
    Use reveal_reference with a returned target to focus an item.
    list_commands and run_command use the command palette (saving, tools,
    building, playing). Commands run in any mode without switching what the
    user sees; workspace.mode.* commands switch it. get_scene and
    apply_operations read and edit the open scene with the same undoable
    operations as the editor UI (see get_schema for their JSON Schemas);
    list_assets, set_import_settings and reimport_asset manage the
    project's assets; find_assets, get_asset, plan_asset_operations,
    apply_asset_operations, undo_asset_operations, redo_asset_operations and
    list_trashed_assets search the library and move, rename, trash, restore
    and reimport assets as undoable steps that keep references; list_documents, get_document, apply_document_operations,
    undo_document, redo_document, save_document, create_document and
    get_document_schema edit any registered text asset document kind (data
    tables, materials, and plugin kinds such as sprite sheets or animation
    graphs) with revision-checked undoable operations; apply_transaction
    edits several documents and scenes as one all-or-nothing step (renames,
    reference fix-ups) that undo_transaction and redo_transaction revert
    together; list_jobs, get_job and cancel_job follow background jobs
    (bakes, simulations, batch work); data_schemas, get_data,
    create_data, import_csv and apply_operations with a document id also work
    for data assets; start_preview, stop_preview, get_preview, set_system and
    keep_runtime_values run, inspect and steer the scene in Preview (pass
    profile: true to start_preview to record a live profile);
    list_profile_sessions, open_profile_session, get_profile_summary,
    get_profile_frames, find_hitches, get_profile_call_tree, get_profile_gpu, get_profile_span_source
    and get_profile_timeline explore recorded player .gprof sessions and live
    Preview profiles (CPU call trees, caller stacks, GPU passes, VRAM, GC and
    timing breakdowns), and pull_profile_sessions copies them off an Android
    or iOS device or simulator; list_build_profiles, create_build_profile,
    check_build_profile, build_profile, list_builds, get_build, run_build,
    run_build_with_profiling and cancel_build drive saved build profiles
    (edit them as documents with get_document and apply_document_operations)
    and the build history; get_logs reads the console;
    get_ui and screenshot show what is on screen.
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
    command_tools + scene_tools + instance_tools + preview_tools + animation_tools + asset_tools + library_tools + data_tools + document_tools +
      transaction_tools + job_tools + inspection_tools + profile_tools + profile_capture_tools + release_tools + material_tools + sound_tools
  end

  private def sound_tools : Array(MCP::Tool)
    tools = [] of MCP::Tool
    {% if Garnet.has_constant?(:Audio) %}
      if sound = @plugins.mode?("sound").try(&.mode.as?(E::SoundMode))
        tools << tool("set_sound_solos", "Isolate routes through the named buses on the open mixer. Pass an empty list to restore all paths. Keeps mute, playback and automation. Returns solos and the routing role of each bus.",
          {"document" => {"type" => "string", "description" => "Open mixer from get_mode_context"},
           "buses"    => {"type" => "array", "uniqueItems" => true, "items" => {"type" => "string"}}}, %w[document buses]) do |args, reply|
          state = sound.set_sound_solos(args["document"].as_s, args["buses"].as_a.map(&.as_s))
          reply.call(MCP::Reply.json(JSON.parse(state.to_json)))
        end
        tools << tool("preview_sound_blend", "Preview relative snapshot weights on the open mixer without editing or starting playback. Use a positive total. Returns the blend target and normalized shares. Use sound.reset_mix to restore the authored mix.",
          {"document" => {"type" => "string", "description" => "Open mixer from get_mode_context"},
           "weights"  => {"type" => "object", "minProperties" => 1, "additionalProperties" => {"type" => "number", "minimum" => 0, "maximum" => 1}}}, %w[document weights]) do |args, reply|
          blend = sound.preview_sound_blend(args["document"].as_s, E::MixWeights.parse(args["weights"]))
          reply.call(MCP::Reply.json(JSON.parse(blend.to_json)))
        end
        tools << tool("edit_sound_patch_events", "Edit draft hits and automation keys in the selected passage. Copy and move require the destination start frame. Quantize uses the current grid. Clear removes events only in the passage. Defaults to audition.patch_view.event_lanes.",
          {"document"    => {"type" => "string", "description" => "Open Sound patch document"},
           "action"      => {"type" => "string", "enum" => %w[copy move quantize clear]},
           "lanes"       => {"type" => "array", "items" => {"type" => "string"}, "minItems" => 1, "uniqueItems" => true, "description" => "Optional live lane IDs for this call only, from audition.patch_graph.lanes"},
           "destination" => {"type" => "integer", "minimum" => 0}}, %w[document action]) do |args, reply|
          lanes = args["lanes"]?.try(&.as_a.map(&.as_s))
          view = sound.edit_patch_events(args["document"].as_s, args["action"].as_s, args["destination"]?.try(&.as_i64), lanes)
          reply.call(MCP::Reply.json(JSON.parse(view.to_json)))
        end
        tools << tool("select_sound_patch_probe", "Pin Scope to an active signal without changing the graph selection or starting playback. Choose a node and port from audition.patch_graph.scope_ports in get_mode_context. Use sound.patch_scope_pin to follow selection again.",
          {"document" => {"type" => "string", "description" => "Open patch document from get_mode_context"},
           "id"       => {"type" => "string", "description" => "Node id, qualified by instance for internal nodes"},
           "port"     => {"type" => "string", "description" => "Output port, defaults to out"}}, %w[document id]) do |args, reply|
          scope = sound.select_patch_probe(args["document"].as_s, args["id"].as_s, args["port"]?.try(&.as_s) || "out")
          reply.call(MCP::Reply.json(JSON.parse(scope.to_json)))
        end
        tools << tool("select_sound_patch_lane", "Open a live parameter or trigger lane in the Sound patch timeline. Choose an id from audition.patch_graph.lanes in get_mode_context. Keeps the grid, passage and performance.",
          {"document" => {"type" => "string", "description" => "Open patch document from get_mode_context"},
           "id"       => {"type" => "string", "description" => "Live parameter or trigger node id"}}, %w[document id]) do |args, reply|
          view = sound.select_patch_lane(args["document"].as_s, args["id"].as_s)
          reply.call(MCP::Reply.json(JSON.parse(view.to_json)))
        end
        tools << tool("set_sound_patch_grid", "Set the open Sound patch editor grid without moving events. Use sound.snap_patch_view to expand a passage or sound.quantize_patch_lane to move visible events on the active lane.",
          {"document" => {"type" => "string", "description" => "Sound document from get_mode_context"},
           "bpm"      => {"type" => "integer", "minimum" => 30, "maximum" => 300},
           "division" => {"type" => "integer", "minimum" => 0, "maximum" => 4, "description" => "0 for Free or 1–4 subdivisions per beat"}}, %w[document bpm division]) do |args, reply|
          view = sound.set_patch_grid(args["document"].as_s, args["bpm"].as_i64, args["division"].as_i64)
          reply.call(MCP::Reply.json(JSON.parse(view.to_json)))
        end
        tools << tool("set_sound_patch_view", "Set the open Sound patch timeline range in 48 kHz frames. Opens render options without starting playback. Returns first, inclusive last and total. Use run_command with sound.play_patch_view or sound.loop_patch_view to listen.",
          {"document" => {"type" => "string", "description" => "Sound document from get_mode_context"},
           "first"    => {"type" => "integer", "minimum" => 0, "description" => "First frame, inclusive"},
           "limit"    => {"type" => "integer", "minimum" => 1, "description" => "Out frame, exclusive"}}, %w[document first limit]) do |args, reply|
          view = sound.set_patch_view(args["document"].as_s, args["first"].as_i64, args["limit"].as_i64)
          reply.call(MCP::Reply.json(JSON.parse(view.to_json)))
        end
      end
    {% end %}
    tools
  end

  private def material_tools : Array(MCP::Tool)
    [
      tool("compile_material", "Compiles a material graph (.matgraph.json), shader (.slang), or material (.material.json) " \
                               "and returns per-backend status (SPIR-V, MSL, GLSL, HLSL), diagnostics, shader stats " \
                               "(ALU, texture samples, uniform bytes, variants), compiled SPIR-V counts per stage and family, reflected parameters, and generated Slang.",
        {"asset" => {"type" => "string", "description" => "Asset id, GUID, or path of the material, graph, or shader"}}, ["asset"]) do |args, reply|
        compiled = compile_material_asset(args["asset"].as_s)
        reply.call(MCP::Reply.json(JSON.parse(compiled.to_json)))
      end,
      tool("render_material_preview", "Use source=viewport to capture the open material, graph or compiled Slang shader through the editor renderer. " \
                                      "Pass only asset, source and optional size for viewport. Otherwise render a software preview PNG of a material or material graph on a chosen shape " \
                                      "(sphere, cube, plane, quad, cylinder) with a lighting rig (studio, outdoor_sun, dusk, unlit) " \
                                      "and debug view (lit, albedo, normals, roughness, metallic, uvs, occlusion, emission, complexity).",
        {"asset"      => {"type" => "string", "description" => "Asset id, GUID, or path"},
         "source"     => {"type" => "string", "enum" => ["software", "viewport"]},
         "shape"      => {"type" => "string", "enum" => ["sphere", "cube", "plane", "quad", "cylinder"]},
         "lighting"   => {"type" => "string", "enum" => ["studio", "outdoor_sun", "dusk", "unlit"]},
         "debug_view" => {"type" => "string", "enum" => D::MaterialAssets::DEBUG_VIEWS.to_a.map(&.to_s)},
         "size"       => {"type" => "integer", "minimum" => 16, "maximum" => 1024}}, ["asset"]) do |args, reply|
        asset = args["asset"].as_s
        source = args["source"]?.try(&.as_s) || "software"
        if source == "viewport"
          capture_material_viewport(args, reply)
          next
        end
        raise ArgumentError.new("Unknown material preview source") unless source == "software"
        shape = parse_preview_symbol(args["shape"]?.try(&.as_s?), D::MaterialAssets::PREVIEW_SHAPES, :sphere)
        lighting = parse_preview_symbol(args["lighting"]?.try(&.as_s?), D::MaterialAssets::LIGHTING_RIGS, :studio)
        debug_view = parse_preview_symbol(args["debug_view"]?.try(&.as_s?), D::MaterialAssets::DEBUG_VIEWS, :lit)
        size = args["size"]?.try(&.as_i?) || 160
        png, width, height = render_material_preview_asset(asset, shape: shape, lighting: lighting, debug_view: debug_view, size: size)
        note = "Material preview of #{asset} (#{width}x#{height}, shape=#{shape}, lighting=#{lighting}, view=#{debug_view})"
        meta = JSON::Any.new({
          "asset"      => JSON::Any.new(asset),
          "source"     => JSON::Any.new(source),
          "shape"      => JSON::Any.new(shape.to_s),
          "lighting"   => JSON::Any.new(lighting.to_s),
          "debug_view" => JSON::Any.new(debug_view.to_s),
          "width"      => JSON::Any.new(width.to_i64),
          "height"     => JSON::Any.new(height.to_i64),
          "byte_size"  => JSON::Any.new(png.size.to_i64),
        })
        reply.call(MCP::Reply.new([
          JSON::Any.new({"type" => JSON::Any.new("image"), "data" => JSON::Any.new(Base64.strict_encode(png)), "mimeType" => JSON::Any.new("image/png")}),
          JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new(note)}),
        ], meta))
      end,
    ]
  end

  private def capture_material_viewport(args, reply)
    %w[shape lighting debug_view].each do |option|
      raise ArgumentError.new("Viewport capture uses the current #{option}. Omit that option.") if args.has_key?(option)
    end
    mode = @mode_context && visible_mode.as?(E::MaterialsMode)
    raise ArgumentError.new("Switch to Materials first") unless mode
    reference = asset_session.database.entry(args["asset"].as_s).reference
    size = args["size"]?.try(&.as_i) || 512
    mode.capture_preview(reference, size) do |result, meta|
      if result.is_a?(String)
        reply.call(MCP::Reply.failure(result))
      else
        meta.as_h["byte_size"] = JSON::Any.new(result.size.to_i64)
        note = "Viewport preview of #{reference} (#{size}x#{size})"
        reply.call(MCP::Reply.new(MCP::Reply.png(result, note).content, meta))
      end
    end
  end

  private def parse_preview_symbol(raw : String?, allowed, default : Symbol) : Symbol
    return default unless raw
    allowed.find { |sym| sym.to_s == raw } || default
  end

  private ANIMATION_PANELS = {
    "animations" => :animations,
    "parameters" => :parameters,
    "stage"      => :stage,
    "timeline"   => :timeline,
    "inspector"  => :inspector,
    "events"     => :events,
  }

  private def animation_tools : Array(MCP::Tool)
    [
      tool("control_animation", "Controls the Animation mode: opens a clip or state machine, sets the preview 3D model, " \
                                "switches Dopesheet/Curves or dock panels, scrubs/plays/pauses, selects a keyframe, or drives live graph parameters.",
        {"preview_node"   => {"type" => "string", "description" => "Inspect a running Scenes Preview animator by node id instead of the sandbox"},
         "trace_capacity" => {"type" => "integer", "description" => "With preview_node, record up to 600 updates, 0 to stop"},
         "reference"      => {"type" => "string", "description" => "Animation clip or graph asset id/path to open"},
         "direction"      => {"type" => "string", "description" => "Named sprite direction"},
         "trace_frame"    => {"type" => "integer", "description" => "Inspect retained graph sample by zero-based index, or -1 for live"},
         "model"          => {"type" => "string", "description" => "3D model asset path for the sandbox preview (empty string resets to default box)"},
         "sub_view"       => {"enum" => ["dopesheet", "curves"], "description" => "Clip editor sub-view"},
         "panel"          => {"enum" => ["animations", "parameters", "stage", "timeline", "inspector", "events"], "description" => "Dock panel tab to select"},
         "playing"        => {"type" => "boolean", "description" => "Play or pause preview playback"},
         "time"           => {"type" => "number", "description" => "Scrub clip playhead to this time in seconds"},
         "select_key"     => {"type" => "object", "properties" => {"path" => {"type" => "string"}, "time" => {"type" => "number"}},
                          "description" => "Select a keyframe in the active clip"},
         "parameters" => {"type" => "object", "description" => "Map of state-machine parameter name => value to drive live"}}) do |args, reply|
        if node = args["preview_node"]?.try(&.as_s)
          next reply.call(MCP::Reply.json(inspect_animator(node, args["trace_capacity"]?.try(&.as_i), args["trace_frame"]?.try(&.as_i))))
        end
        anim = animation_mode?
        next reply.call(MCP::Reply.failure("Animation mode is not registered")) unless anim
        apply_animation_control(anim, args)
        reply.call(MCP::Reply.json(anim.preview_state_json))
      end,
    ]
  end

  private def animation_mode? : E::AnimationMode?
    return unless @plugins.mode?("animation")
    @plugins.mode("animation").mode.as?(E::AnimationMode)
  end

  private def apply_animation_control(anim : E::AnimationMode, args : Hash(String, JSON::Any)) : Nil
    set_mode("animation", switch: true) if @mode_id != "animation"
    if ref = args["reference"]?.try(&.as_s?)
      raise ArgumentError.new("Could not open animation asset #{ref}") unless anim.open_asset(ref)
    end
    if model_val = args["model"]?.try(&.as_s?)
      anim.preview_model = model_val.empty? ? nil : model_val
    end
    if sub_view = args["sub_view"]?.try(&.as_s?)
      anim.clip_sub_view = sub_view == "curves" ? E::AnimationMode::ClipSubView::Curves : E::AnimationMode::ClipSubView::Dopesheet
    end
    if panel_sym = args["panel"]?.try(&.as_s?).try { |name| ANIMATION_PANELS[name]? }
      anim.select_panel(panel_sym)
    end
    apply_animation_playback(anim, args)
    args["direction"]?.try(&.as_s?).try { |direction| anim.preview.direction = direction }
    if index = args["trace_frame"]?.try(&.as_i?)
      anim.preview.review(index == -1 ? nil : index)
    end
    anim.refresh
  end

  private def apply_animation_playback(anim : E::AnimationMode, args : Hash(String, JSON::Any)) : Nil
    if time_val = args["time"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) }
      anim.playhead.time = time_val
    end
    if !(playing = args["playing"]?.try(&.as_bool?)).nil?
      playing ? anim.preview.play : anim.preview.pause
    end
    if sel = args["select_key"]?.try(&.as_h?)
      if (path = sel["path"]?.try(&.as_s?)) && (time = sel["time"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) })
        anim.refresh
        anim.select_key(path, time)
      end
    end
    if params = args["parameters"]?.try(&.as_h?)
      params.each { |pname, pval| anim.set_parameter(pname, pval) }
    end
  end

  private def profile_tools : Array(MCP::Tool)
    [
      tool("list_profile_sessions", "Profiling session files (.gprof) recorded by player builds (garnet run --profiling) " \
                                    "in the project, newest first.") do |_args, reply|
        files = profile_session_files.map { |file| JSON::Any.new(file) }
        reply.call(MCP::Reply.json(JSON::Any.new({"sessions" => JSON::Any.new(files), "open" => JSON::Any.new(profile_session_path)})))
      end,
      tool("open_profile_session", "Opens a .gprof session in the Profiler (as its Open Profile Session… command does) and returns its summary.",
        {"path" => {"type" => "string", "description" => "Session file, absolute or relative to the project root"}}, ["path"]) do |args, reply|
        path = args["path"]?.try(&.as_s?) || raise ArgumentError.new("path is required")
        profile_errors { open_profile_session(path) }
        reply.call(MCP::Reply.json(profile_summary_json))
      end,
      tool("get_profile_summary", "Statistics of a recorded or live profiling session: frame-time percentiles and histogram, hitches, " \
                                  "CPU execution contexts, per-system and per-phase times, GPU pass/draw summary, audio mixer statistics and peak frames, GC pauses, heap, " \
                                  "VRAM usage, allocation, jobs, markers, counters, stack count, and budget violations. Defaults to " \
                                  "the open session or live Preview buffer.",
        {"path"       => {"type" => "string", "description" => "Session file; defaults to the open session or live buffer"},
         "from_frame" => {"type" => "integer", "minimum" => 0, "description" => "First frame index to include"},
         "to_frame"   => {"type" => "integer", "minimum" => 0, "description" => "Last frame index to include"},
         "range"      => {"type" => "object", "properties" => {
           "start_frame" => {"type" => "integer", "minimum" => 0},
           "end_frame"   => {"type" => "integer", "minimum" => 0},
         }},
         "platform" => {"type" => "string", "enum" => ["desktop", "ios", "android", "web", "*"],
                        "description" => "Platform budget target to evaluate against"},
         "hitch_ms" => {"type" => "number", "exclusiveMinimum" => 0, "description" => "Frames slower than this are hitches"}}) do |args, reply|
        range = args["range"]?.try(&.as_h?)
        from_frame = args["from_frame"]?.try(&.as_i?) || range.try(&.["start_frame"]?).try(&.as_i?)
        to_frame = args["to_frame"]?.try(&.as_i?) || range.try(&.["end_frame"]?).try(&.as_i?)
        summary = profile_errors do
          profile_summary_json(args["path"]?.try(&.as_s?), from_frame, to_frame,
            optional_float_arg(args, "hitch_ms"), args["platform"]?.try(&.as_s?))
        end
        reply.call(MCP::Reply.json(summary))
      end,
      tool("get_profile_frames", "Per-frame timing and resource table for a recorded or live profiling session: interval_ms, " \
                                 "cpu_work_ms, gpu_ms, unaccounted_ms, gc_pause_ms, heap_mb, allocated_kb, vram_mb, draws, " \
                                 "triangles, and jobs. Filter by frame range and sort by interval, cpu, gpu, gc, alloc, vram, or index.",
        {"path"       => {"type" => "string", "description" => "Session file; defaults to the open session or live buffer"},
         "from_frame" => {"type" => "integer", "minimum" => 0, "description" => "First frame index to include"},
         "to_frame"   => {"type" => "integer", "minimum" => 0, "description" => "Last frame index to include"},
         "sort_by"    => {"type" => "string", "enum" => ["index", "interval", "cpu", "gpu", "gc", "alloc", "vram"],
                       "description" => "Metric to sort frames by (default index)"},
         "descending" => {"type" => "boolean", "description" => "Sort descending (defaults to false for index, true for metrics)"},
         "limit"      => {"type" => "integer", "minimum" => 1, "maximum" => 500, "description" => "Max frames to return (default 50)"}}) do |args, reply|
        result = profile_errors do
          profile_frames_json(args["path"]?.try(&.as_s?), args["from_frame"]?.try(&.as_i?), args["to_frame"]?.try(&.as_i?),
            sort_by: args["sort_by"]?.try(&.as_s?) || "index", descending: args["descending"]?.try(&.as_bool?),
            limit: args["limit"]?.try(&.as_i?) || 50)
        end
        reply.call(MCP::Reply.json(result))
      end,
      tool("get_profile_call_tree", "Hierarchical CPU call tree (Execution Context -> Phase -> System -> Nested Profile.measure -> " \
                                    "Callers) with total_ms, self_ms, share_pct, and calls. Inspect a single frame, a frame range, " \
                                    "or the full profile.",
        {"path"       => {"type" => "string", "description" => "Session file; defaults to the open session or live buffer"},
         "frame"      => {"type" => "integer", "minimum" => 0, "description" => "Inspect one specific frame"},
         "from_frame" => {"type" => "integer", "minimum" => 0, "description" => "First frame index (when frame is omitted)"},
         "to_frame"   => {"type" => "integer", "minimum" => 0, "description" => "Last frame index (when frame is omitted)"},
         "max_depth"  => {"type" => "integer", "minimum" => 1, "maximum" => 32, "description" => "Maximum tree depth (default 8)"},
         "min_ms"     => {"type" => "number", "minimum" => 0, "description" => "Prune leaf nodes faster than this in ms (default 0.01)"}}) do |args, reply|
        result = profile_errors do
          profile_call_tree_json(args["path"]?.try(&.as_s?), args["frame"]?.try(&.as_i?),
            args["from_frame"]?.try(&.as_i?), args["to_frame"]?.try(&.as_i?),
            max_depth: args["max_depth"]?.try(&.as_i?) || 8, min_ms: optional_float_arg(args, "min_ms") || 0.01)
        end
        reply.call(MCP::Reply.json(result))
      end,
      tool("get_profile_gpu", "GPU pass execution queue and VRAM breakdown for a frame, frame range, or full profile: pass order, " \
                              "GPU ms, CPU submit ms, share %, draws, instances, triangles, target size/MSAA/format, vertex vs " \
                              "fragment GPU time, overdraw, and shader/material buckets.",
        {"path"       => {"type" => "string", "description" => "Session file; defaults to the open session or live buffer"},
         "frame"      => {"type" => "integer", "minimum" => 0, "description" => "Inspect one specific frame"},
         "from_frame" => {"type" => "integer", "minimum" => 0, "description" => "First frame index (when frame is omitted)"},
         "to_frame"   => {"type" => "integer", "minimum" => 0, "description" => "Last frame index (when frame is omitted)"}}) do |args, reply|
        result = profile_errors do
          profile_gpu_json(args["path"]?.try(&.as_s?), args["frame"]?.try(&.as_i?),
            args["from_frame"]?.try(&.as_i?), args["to_frame"]?.try(&.as_i?))
        end
        reply.call(MCP::Reply.json(result))
      end,
      tool("get_profile_timeline", "One frame of a recorded or live profiling session laid out in time: timing breakdown " \
                                   "(interval, CPU, GPU, GC, unaccounted, bottleneck), memory/VRAM/jobs, audio mixer counters and individual voice states with historical emitter IDs, thread lanes with every " \
                                   "system, Profile.measure span, caller stack, GC pauses, markers, and GPU passes. Defaults to the slowest frame.",
        {"frame" => {"type" => "integer", "minimum" => 0, "description" => "Frame index; defaults to the slowest frame"},
         "path"  => {"type" => "string", "description" => "Session file; defaults to the open session or live buffer"}}) do |args, reply|
        timeline = profile_errors { profile_timeline_json(args["frame"]?.try(&.as_i?), args["path"]?.try(&.as_s?)) }
        reply.call(MCP::Reply.json(timeline))
      end,
      tool("get_profile_span_source", "With no arguments, inspect the visible Profiler selection in the open recording. " \
                                      "Or supply a name from get_profile_timeline for the open recording or live Preview. " \
                                      "Returns timing, percentiles, current project and Garnet source locations and possible implementations.",
        {"name"       => {"type" => "string", "description" => "Exact recorded span, marker or pass name"},
         "frame"      => {"type" => "integer", "minimum" => 0, "description" => "Frame index. Defaults to the slowest frame containing this name"},
         "lane_id"    => {"type" => "string", "description" => "CPU lane number as a string, gpu, or markers"},
         "start_ms"   => {"type" => "number", "description" => "Start time to distinguish repeated CPU spans within a frame"},
         "pass_index" => {"type" => "integer", "minimum" => 0, "description" => "Zero-based GPU pass index within this frame"}}) do |args, reply|
        if args.empty?
          profiler = visible_mode.as?(E::ProfilerMode) || raise ArgumentError.new("Select a span in the Profiler or specify a recorded name")
          next reply.call(MCP::Reply.json(JSON.parse(profiler.selected_span_context.to_json)))
        end
        name = args["name"]?.try(&.as_s?) || raise ArgumentError.new("Specify a name when filtering the recording")
        result = profile_span_source_json(name, args["frame"]?.try(&.as_i?), args["lane_id"]?.try(&.as_s?),
          optional_float_arg(args, "start_ms"), args["pass_index"]?.try(&.as_i?))
        reply.call(MCP::Reply.json(result))
      end,
      tool("find_hitches", "Ranked frame hitches exceeding threshold_ms with interval/CPU/GPU/GC/unaccounted breakdown, heap/alloc/VRAM, " \
                           "top contributing CPU spans (with lane & caller stack), top GPU passes, markers, and root cause.",
        {"threshold_ms" => {"type" => "number", "exclusiveMinimum" => 0, "description" => "Frames slower than this are hitches"},
         "limit"        => {"type" => "integer", "minimum" => 1, "description" => "Maximum number of hitches to return"},
         "path"         => {"type" => "string", "description" => "Session file; defaults to the open session or live buffer"},
         "from_frame"   => {"type" => "integer", "minimum" => 0, "description" => "First frame index to include"},
         "to_frame"     => {"type" => "integer", "minimum" => 0, "description" => "Last frame index to include"}}) do |args, reply|
        limit = args["limit"]?.try(&.as_i?) || 20
        result = profile_errors do
          find_hitches_json(optional_float_arg(args, "threshold_ms"), limit, args["path"]?.try(&.as_s?),
            args["from_frame"]?.try(&.as_i?), args["to_frame"]?.try(&.as_i?))
        end
        reply.call(MCP::Reply.json(result))
      end,
    ]
  end

  private def profile_capture_tools : Array(MCP::Tool)
    [
      tool("get_frame_capture", "Returns the Frame Debugger capture (.gframe model): ordered draw submission list, passes, " \
                                "pipelines, shaders, bound textures, uniforms, and vertex/triangle counts for a frame.",
        {"frame" => {"type" => "integer", "minimum" => 0, "description" => "Optional frame number to capture or inspect"}}) do |args, reply|
        reply.call(MCP::Reply.json(frame_capture_json(args["frame"]?.try(&.as_i?))))
      end,
      tool("compare_profile_sessions", "Compares a baseline .gprof session against the open session (or another path) with deltas.",
        {"baseline_path" => {"type" => "string", "description" => "Baseline .gprof file; defaults to loaded baseline"},
         "current_path"  => {"type" => "string", "description" => "Current .gprof file; defaults to open session or live buffer"}}) do |args, reply|
        result = profile_errors do
          compare_profile_sessions_json(args["baseline_path"]?.try(&.as_s?), args["current_path"]?.try(&.as_s?))
        end
        reply.call(MCP::Reply.json(result))
      end,
      tool("export_profile_trace", "Exports the open or live profiling session (plus latest frame dump) to Chrome/Perfetto JSON.",
        {"path" => {"type" => "string", "description" => "Destination file path; defaults to .garnet/profile-trace.perfetto.json"}}) do |args, reply|
        written = profile_errors { export_perfetto(args["path"]?.try(&.as_s?)) }
        reply.call(MCP::Reply.json(JSON::Any.new({"path" => JSON::Any.new(written)})))
      end,
      tool("record_player_profile", "Builds and runs the project with -Dgarnet_profile (garnet run --profiling) and opens the recorded " \
                                    ".gprof session when the player exits. Uses a saved build profile if available or the default target.",
        {"profile" => {"type" => "string", "description" => "Optional saved build profile id"}}) do |args, reply|
        record_player_profile(args["profile"]?.try(&.as_s?)) do |result|
          reply_profile_job(reply, result, "Recording player profile failed")
        end
      end,
      tool("pull_profile_sessions", "Copies the profiling sessions a profiling build (garnet build --profiling) recorded on a " \
                                    "device into .garnet/profiles, as garnet profile pull does, and opens the newest in the " \
                                    "Profiler. Uses adb (Android), devicectl (iOS devices) or simctl (simulators); runs as a job.",
        {"platform" => {"type" => "string", "enum" => ["android", "ios", "ios-simulator"],
                        "description" => "Defaults to the one platform with a connected device or booted simulator"},
         "device" => {"type" => "string", "description" => "adb serial, device UDID or simulator UDID"},
         "latest" => {"type" => "boolean", "description" => "Copy only the newest session"}}) do |args, reply|
        pull_profile_sessions(args["platform"]?.try(&.as_s?), args["device"]?.try(&.as_s?),
          latest: args["latest"]?.try(&.as_bool?) || false) do |result|
          reply_profile_job(reply, result, "Pulling profile sessions failed")
        end
      end,
    ]
  end

  private def optional_float_arg(args : Hash(String, JSON::Any), key : String) : Float64?
    args[key]?.try { |value| value.as_f? || value.as_i?.try(&.to_f64) }
  end

  private def reply_profile_job(reply : Proc(MCP::Reply, Nil), result : JSON::Any | Exception, fallback : String) : Nil
    case result
    in JSON::Any then reply.call(MCP::Reply.json(result))
    in Exception then reply.call(MCP::Reply.failure(result.message || fallback))
    end
  end

  # Reports unreadable session files to the agent as tool errors.
  private def profile_errors(&)
    yield
  rescue error : Garnet::Profile::FormatError
    raise ArgumentError.new("#{error.message}")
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

  private def library_tools : Array(MCP::Tool)
    operations_schema = {"type" => "array", "items" => {"type" => "object"},
                         "description" => "Asset operations: set_settings, set_platform_override, replace_settings, move, " \
                                          "rename, trash, restore, reimport, move_folder, rename_folder, set_labels, " \
                                          "replace_labels, apply_preset, compact_settings, add_files, remove_files " \
                                          "(see Garnet::Editor::AssetOperations)"}
    [
      tool("find_assets", "Searches the project's assets: bare words match the path or logical ID; kind:, ext:, in: (folder), " \
                          "id:, uses:, usedby: and is:used|named|failed|stale|missing filter, and a leading - negates a term.",
        {"query" => {"type" => "string", "description" => "Such as `kind:texture in:ui -is:used`"},
         "limit" => {"type" => "integer", "description" => "At most this many results (default 200)"}}, ["query"]) do |args, reply|
        library = mode_context.asset_operations
        limit = args["limit"]?.try(&.as_i?) || 200
        found = asset_session.database.find(args["query"].as_s)
        results = found.first(limit).map do |entry|
          item = library.summary(entry).as_h
          item["status"] = library.status(entry)
          JSON::Any.new(item)
        end
        reply.call(MCP::Reply.json(JSON::Any.new({"total" => JSON::Any.new(found.size), "assets" => JSON::Any.new(results)})))
      end,
      tool("get_asset", "An asset's GUID, kind, path, import settings (and their sidecar document id for apply_document_operations), " \
                        "import status, what it uses and what uses it.",
        {"asset" => {"type" => "string", "description" => "A logical ID, GUID or asset path"},
         "depth" => {"type" => "integer", "description" => "How many levels of uses/used_by to follow (default 1)"}}, ["asset"]) do |args, reply|
        session = asset_session
        entry = session.database.entry?(args["asset"].as_s) ||
                raise D::Error.new("Unknown asset #{args["asset"].as_s}", code: "invalid_value", path: "asset",
                  domain: E::AssetOperations::DOMAIN, domain_code: "unknown_asset")
        details = mode_context.asset_operations.details(entry, args["depth"]?.try(&.as_i?) || 1).as_h
        details["settings_schema"] = session.database.importer?(entry.kind).try(&.settings_schema) || JSON::Any.new(nil)
        reply.call(MCP::Reply.json(JSON::Any.new(details)))
      end,
      tool("plan_asset_operations", "What asset operations would change, without changing anything: a move or rename's references " \
                                    "to rewrite (and ones it can't), the assets a trash would break, the settings each asset would get.",
        {"operations" => operations_schema}, ["operations"]) do |args, reply|
        plan = mode_context.asset_operations.plan(args["operations"].as_a)
        reply.call(MCP::Reply.json(JSON::Any.new({"plan" => JSON::Any.new(plan)})))
      end,
      tool("apply_asset_operations", "Applies asset operations as one undoable step, all or nothing: import settings, platform " \
                                     "overrides, moves and renames that keep references, trash (refused while assets depend on it " \
                                     "unless force), restore from trash and reimport. Errors carry a domain code (domain assets).",
        {"operations" => operations_schema,
         "label"      => {"type" => "string", "description" => "The undo step's name"},
         "revision"   => {"type" => "integer", "description" => "Fail unless the asset library is still at this revision"}},
        ["operations"]) do |args, reply|
        library = mode_context.asset_operations
        revision = args["revision"]?.try(&.as_i64?).try(&.to_u64)
        results = library.apply(args["operations"].as_a, label: args["label"]?.try(&.as_s?), revision: revision)
        log("An agent applied #{library.undo_label}")
        reply.call(MCP::Reply.json(JSON::Any.new({"revision" => JSON::Any.new(library.revision.to_i64), "results" => JSON::Any.new(results)})))
      end,
      tool("undo_asset_operations", "Reverts the newest batch of asset operations.") do |_args, reply|
        library = mode_context.asset_operations
        undone = library.undo
        reply.call(MCP::Reply.json(JSON::Any.new({"undone" => JSON::Any.new(undone), "revision" => JSON::Any.new(library.revision.to_i64)})))
      end,
      tool("redo_asset_operations", "Applies the newest undone batch of asset operations again.") do |_args, reply|
        library = mode_context.asset_operations
        redone = library.redo
        reply.call(MCP::Reply.json(JSON::Any.new({"redone" => JSON::Any.new(redone), "revision" => JSON::Any.new(library.revision.to_i64)})))
      end,
      tool("list_trashed_assets", "Assets in the project's trash (restore them with the restore operation).") do |_args, reply|
        library = mode_context.asset_operations
        trashed = JSON.parse(asset_session.database.trashed(library.trash_directory).to_json)
        reply.call(MCP::Reply.json(JSON::Any.new({"trashed" => trashed})))
      end,
      tool("validate_assets", "Problems the project's validators find in its assets (unresolved references, failed imports, " \
                              "sidecars repeating defaults or without an asset, and plugin rules), errors first. Each has a " \
                              "domain and code and may carry fixes: asset operations to pass to apply_asset_operations.",
        {"query" => {"type" => "string", "description" => "Words to match, and severity:error|warning|note, code: or validator: fields"},
         "limit" => {"type" => "integer", "description" => "At most this many problems (default 200)"}}) do |args, reply|
        asset_session
        problems = mode_context.asset_problems
        problems = E::AssetValidation.filter(problems, args["query"]?.try(&.as_s?) || "")
        limit = args["limit"]?.try(&.as_i?) || 200
        reply.call(MCP::Reply.json(JSON.parse({total: problems.size, problems: problems.first(limit)}.to_json)))
      end,
      tool("get_asset_library", "The project's import presets (settings to apply to assets of one kind with the apply_preset " \
                                "operation) and saved searches (collections). Change them with apply_document_operations on " \
                                "document #{E::AssetLibraryDocument::FILE} (ops set_preset, remove_preset, set_collection, remove_collection).") do |_args, reply|
        document = asset_session.asset_library.document
        sections = {"presets", "collections"}.to_h { |key| {key, document.tree[key]? || JSON::Any.new({} of String => JSON::Any)} }
        reply.call(MCP::Reply.json(JSON::Any.new({"document" => JSON::Any.new(E::AssetLibraryDocument::FILE),
                                                  "revision" => JSON::Any.new(document.revision.to_i64),
                                                  "library"  => JSON::Any.new(sections)})))
      end,
    ]
  end

  private def preview_tools : Array(MCP::Tool)
    [
      tool("start_preview", "Starts the in-editor Preview of the open scene. Pass profile: true to capture a live profile into the " \
                            "Profiler buffer (automatically switching to the Profiler tab when stopped).",
        {"profile" => {"type" => "boolean", "description" => "Record a live profile during Preview (default false)"}}) do |args, reply|
        profile = args["profile"]?.try(&.as_bool?) || false
        profile ? play_with_profile : play
        reply.call(MCP::Reply.json(JSON::Any.new({
          "running"   => JSON::Any.new(!viewport.game.nil?),
          "profiling" => JSON::Any.new(profile),
          "mode"      => JSON::Any.new(mode),
        })))
      end,
      tool("stop_preview", "Stops the running in-editor Preview. If started with profile: true, freezes the captured live profile " \
                           "and opens it in the Profiler tab.") do |_args, reply|
        stop
        reply.call(MCP::Reply.json(JSON::Any.new({
          "running"         => JSON::Any.new(!viewport.game.nil?),
          "mode"            => JSON::Any.new(mode),
          "captured_frames" => JSON::Any.new(@live_profiler.size.to_i64),
        })))
      end,
      tool("get_preview", "The scene running in Preview: whether it runs and is paused, its systems in dispatch order " \
                          "(name, phase, enabled, last run time) and its entities (scene node id, label, depth, components).") do |_args, reply|
        reply.call(MCP::Reply.json(preview_state))
      end,
      tool("set_system", "Enables or disables the Preview world's systems with a name, without stopping Preview.",
        {"name"    => {"type" => "string", "description" => "A system name from get_preview"},
         "enabled" => {"type" => "boolean"}}, ["name", "enabled"]) do |args, reply|
        set_preview_system(args["name"].as_s, args["enabled"].as_bool)
        reply.call(MCP::Reply.json(preview_state))
      end,
      tool("keep_runtime_values", "Copies values the running Preview holds into the authored scene as one undoable edit: " \
                                  "a node's live fields, or one component's, or one field.",
        {"node" => {"type" => "string", "description" => "A scene node id (default: the selection)"},
         "component" => {"type" => "string"}, "key" => {"type" => "string"}}) do |args, reply|
        count = keep_runtime_values(args["node"]?.try(&.as_s?) || selection, args["component"]?.try(&.as_s?), args["key"]?.try(&.as_s?))
        reply.call(MCP::Reply.json(JSON::Any.new({"kept" => JSON::Any.new(count.to_i64), "revision" => JSON::Any.new(document.revision.to_i64)})))
      end,
    ]
  end

  # Placed scene instances: their overrides, applying them to the source
  # scene, and variants. Structural overrides and `revert` are ordinary
  # scene operations (apply_operations).
  private def instance_tools : Array(MCP::Tool)
    scope = {"node"      => {"type" => "string", "description" => "A node of a placed scene, or the placement itself for all of its overrides"},
             "component" => {"type" => "string", "description" => "Only this component's overrides"},
             "key"       => {"type" => "string", "description" => "Only this field (needs component)"}}
    [
      tool("get_overrides", "How a placed scene instance differs from its source: the placement's stored overrides " \
                            "(field overrides, removed and added nodes and components), and the scene operations that " \
                            "apply_to_source would make to the source scene, and the scenes that place the same source (placed_in).", scope, ["node"]) do |args, reply|
        reply.call(MCP::Reply.json(overrides_json(args["node"].as_s, args["component"]?.try(&.as_s?), args["key"]?.try(&.as_s?))))
      end,
      tool("apply_to_source", "Applies a placed instance's overrides to its source scene (saving it) and reverts them in the " \
                              "open scene so the instance inherits them, as one undoable edit of each scene.", scope, ["node"]) do |args, reply|
        node = args["node"].as_s
        asset = apply_to_source(node, args["component"]?.try(&.as_s?), args["key"]?.try(&.as_s?))
        reply.call(MCP::Reply.json(JSON::Any.new({"source" => JSON::Any.new(asset), "scene" => JSON::Any.new(active_scene_id),
                                                  "revision" => JSON::Any.new(document.revision.to_i64)})))
      end,
      tool("extract_materials", "Turns the distinct materials of a node's loaded meshes into material assets (kind material, " \
                                "edited like data assets) and gives the node a garnet.material3d using them once they are imported. " \
                                "Saves the open scenes first. Edits to a material show live in every node that uses it.",
        {"node"   => {"type" => "string", "description" => "A node with loaded meshes, such as a placed model"},
         "folder" => {"type" => "string", "description" => "Folder under the asset root (default materials)"}}, ["node"]) do |args, reply|
        created = extract_materials(args["node"].as_s, args["folder"]?.try(&.as_s?) || "materials")
        reply.call(MCP::Reply.json(JSON::Any.new({"materials" => JSON::Any.new(created.map { |id| JSON::Any.new(id) }),
                                                  "importing" => JSON::Any.new(true)})))
      end,
      tool("create_variant", "Creates a scene asset that is a variant of another: its root places the base scene and stores only " \
                             "its differences. With placement, it starts with that placed instance's overrides. Imports in the background.",
        {"id"        => {"type" => "string", "description" => "The variant's logical asset id"},
         "path"      => {"type" => "string", "description" => "Path under the asset root, such as scenes/props/wide_gate.json"},
         "base"      => {"type" => "string", "description" => "The base scene asset id"},
         "placement" => {"type" => "string", "description" => "A placed instance of base in the open scene whose overrides to copy"}}, ["id", "path", "base"]) do |args, reply|
        id, path, base = args["id"].as_s, args["path"].as_s, args["base"].as_s
        overrides = args["placement"]?.try(&.as_s?).try { |placement| document.instance_overrides(placement) }
        asset_session.create_variant(id, path, base, overrides)
        log("An agent created variant #{id} of #{base} at #{path}")
        reply.call(MCP::Reply.json(JSON::Any.new({"id" => JSON::Any.new(id), "path" => JSON::Any.new(path), "importing" => JSON::Any.new(true)})))
      end,
      tool("create_prefab", "Makes sibling nodes of the open scene (with their children) a reusable scene asset, then, once it is " \
                            "imported in the background, replaces them with a placement of it as one undoable edit. Save the open scenes first.",
        {"id"    => {"type" => "string", "description" => "The new scene's logical asset id"},
         "nodes" => {"type" => "array", "items" => {"type" => "string"}, "description" => "The nodes (default: the selection)"},
         "path"  => {"type" => "string", "description" => "Path under the asset root (default: next to the open scene)"}}, ["id"]) do |args, reply|
        nodes = args["nodes"]?.try(&.as_a?).try(&.map(&.as_s)) || selected_ids
        path = create_prefab(args["id"].as_s, nodes, args["path"]?.try(&.as_s?))
        reply.call(MCP::Reply.json(JSON::Any.new({"id" => JSON::Any.new(args["id"].as_s), "path" => JSON::Any.new(path),
                                                  "importing" => JSON::Any.new(true)})))
      end,
    ]
  end

  private def overrides_json(node : String, component : String?, key : String?) : JSON::Any
    origin = document.override_origin(node)
    unless origin || document.added?(node)
      raise SceneData::Error.new("#{node} isn't part of a placed scene instance", code: "unknown_entity", path: node)
    end
    result = {"node" => JSON::Any.new(node), "added" => JSON::Any.new(document.added?(node))}
    if origin
      placement = origin[0]
      result["placement"] = JSON::Any.new(placement)
      source = document.instance_asset(placement)
      result["source"] = JSON::Any.new(source)
      if source && (session = @project_session)
        result["placed_in"] = JSON.parse(session.scenes_placing(source).to_json)
      end
      result["overrides"] = document.instance_overrides(placement) || JSON::Any.new({} of String => JSON::Any)
      result["modified"] = JSON::Any.new(document.modified?(node))
      result["changes"] = JSON::Any.new(document.instance_changes(placement).map do |change|
        JSON::Any.new({"kind" => JSON::Any.new(change.kind.to_s.underscore), "node" => JSON::Any.new(change.node),
                       "component" => JSON::Any.new(change.component), "key" => JSON::Any.new(change.key)})
      end)
    end
    begin
      asset, operations = document.source_edits(node, component, key)
      result["source"] = JSON::Any.new(asset)
      result["apply_operations"] = JSON.parse(operations.to_json)
    rescue SceneData::Error
      result["apply_operations"] = JSON::Any.new([] of JSON::Any)
    end
    JSON::Any.new(result)
  end

  private def data_tools : Array(MCP::Tool)
    [
      tool("data_schemas", "The data schemas this project registers: id, version, label, description and fields.") do |_args, reply|
        schemas = @registry.data_schemas.sort_by(&.id)
        reply.call(MCP::Reply.json(JSON.parse(schemas.to_json)))
      end,
      tool("get_data", "A data asset's document (version 1 JSON: a table of rows or one record), its revision and whether it has unsaved edits. " \
                       "list_assets with kind data lists them.",
        {"document" => {"type" => "string", "description" => "A data asset id"}}, ["document"]) do |args, reply|
        file = asset_session.data(args["document"].as_s)
        reply.call(MCP::Reply.json(data_json(file, with_document: true)))
      end,
      tool("create_data", "Creates an empty data asset of a data schema at a path under the asset root and imports it " \
                          "in the background; get_data works once list_assets shows it.",
        {"id"     => {"type" => "string", "description" => "The new asset's logical id"},
         "path"   => {"type" => "string", "description" => "Path under the asset root, such as data/items.json"},
         "schema" => {"type" => "string", "description" => "A data schema id from data_schemas"},
         "table"  => {"type" => "boolean", "description" => "A table of rows (default) or one record"}}, ["id", "path", "schema"]) do |args, reply|
        session = asset_session
        id, path, schema = args["id"].as_s, args["path"].as_s, args["schema"].as_s
        session.create_data(id, path, schema, table: args["table"]?.try(&.as_bool?) != false)
        log("An agent created data asset #{id} at #{path}")
        reply.call(MCP::Reply.json(JSON::Any.new({"id" => JSON::Any.new(id), "path" => JSON::Any.new(path), "importing" => JSON::Any.new(true)})))
      end,
      tool("import_csv", "Merges a CSV file into a data table as one undoable edit: an id column and field columns by key or label. " \
                         "Known ids update the columns given; new ids are added. replace makes the table exactly the CSV's rows.",
        {"document" => {"type" => "string", "description" => "A data asset id"},
         "path"     => {"type" => "string", "description" => "The CSV file, relative to the project directory"},
         "csv"      => {"type" => "string", "description" => "CSV text, instead of a path"},
         "replace"  => {"type" => "boolean", "description" => "Replace every row (default false: merge)"}}, ["document"]) do |args, reply|
        session = asset_session
        file = session.data(args["document"].as_s)
        replace = args["replace"]?.try(&.as_bool?) || false
        text = args["csv"]?.try(&.as_s?) || args["path"]?.try(&.as_s?).try { |path| File.read(session.project.local_path(path)) } ||
               raise ArgumentError.new("Pass a CSV path or csv text")
        count = file.document.import_csv(text, replace: replace)
        log("An agent imported #{count} row#{count == 1 ? "" : "s"} into #{file.reference}")
        reply.call(MCP::Reply.json(data_json(file).tap { |result| result.as_h["rows_read"] = JSON::Any.new(count.to_i64) }))
      end,
      tool("export_csv", "A data table as CSV: an id column, then one column per field key.",
        {"document" => {"type" => "string", "description" => "A data asset id"}}, ["document"]) do |args, reply|
        file = asset_session.data(args["document"].as_s)
        reply.call(MCP::Reply.json(JSON::Any.new({"document" => JSON::Any.new(file.reference), "csv" => JSON::Any.new(file.document.to_csv)})))
      end,
    ]
  end

  # The editable asset an `apply_operations` *document* names, or nil for the
  # open scene. Raises for anything else.
  private def editable_target(document : String?) : String?
    return if document.nil? || document == active_scene_id
    session = @project_session
    if session && (entry = session.database.entry?(document)) && session.documents.has?(entry.kind)
      return document
    end
    raise ArgumentError.new("#{document} is neither the open scene nor an editable asset document; open the scene first")
  end

  private def document_tools : Array(MCP::Tool)
    [
      tool("list_documents", "Lists editable text asset documents in the open project (data tables, materials, and plugin document kinds), " \
                             "together with the registered document kinds.",
        {"kind" => {"type" => "string", "description" => "Filter by asset kind (see kinds in the response)"}}) do |args, reply|
        session = asset_session
        wanted = args["kind"]?.try(&.as_s?)
        entries = wanted == E::BuildProfileDocument::KIND ? [] of Content::AssetDatabase::Entry : session.editable_assets(wanted)
        docs = entries.map do |entry|
          open_file = session.open_document?(entry.reference)
          item = {
            "id"   => JSON::Any.new(entry.reference),
            "kind" => JSON::Any.new(entry.kind),
            "path" => JSON::Any.new(entry.path),
            "open" => JSON::Any.new(!open_file.nil?),
          }
          if open_file
            item["dirty"] = JSON::Any.new(open_file.dirty?)
            item["revision"] = JSON::Any.new(open_file.asset_document.revision.to_i64)
          end
          JSON::Any.new(item)
        end
        if wanted.nil? || wanted == E::BuildProfileDocument::KIND
          CLI::BuildProfile.ids(session.project.definition).each do |id|
            reference = CLI::BuildProfile.reference(id)
            open_file = session.open_document?(reference)
            item = {"id" => JSON::Any.new(reference), "kind" => JSON::Any.new(E::BuildProfileDocument::KIND),
                    "path" => JSON::Any.new(reference), "open" => JSON::Any.new(!open_file.nil?)}
            if open_file
              item["dirty"] = JSON::Any.new(open_file.dirty?)
              item["revision"] = JSON::Any.new(open_file.asset_document.revision.to_i64)
            end
            docs << JSON::Any.new(item)
          end
        end
        reply.call(MCP::Reply.json(JSON::Any.new({
          "kinds"     => JSON.parse((session.documents.kinds + [E::BuildProfileDocument::KIND]).to_json),
          "documents" => JSON::Any.new(docs),
        })))
      end,
      tool("get_document", "Opens and returns an editable asset document's JSON tree, kind, revision, dirty state and undo/redo availability.",
        {"document" => {"type" => "string", "description" => "An asset id from list_documents"}}, ["document"]) do |args, reply|
        file = asset_session.document(args["document"].as_s)
        reply.call(MCP::Reply.json(document_json(file, with_document: true)))
      end,
      tool("apply_document_operations", "Applies a JSON array of typed operations to any registered editable asset document as one undoable edit. " \
                                        "See get_document_schema with operations=true for each kind's operation schema.",
        {"document"   => {"type" => "string", "description" => "An asset id from list_documents"},
         "operations" => {"type" => "array", "items" => {"type" => "object"}, "description" => "Operations to apply"},
         "revision"   => {"type" => "integer", "description" => "Fail with revision_conflict unless the document is at this revision"}},
        ["document", "operations"]) do |args, reply|
        reply.call(MCP::Reply.json(apply_asset_document_operations(args["document"].as_s, args)))
      end,
      tool("undo_document", "Undoes the last edit on an open editable asset document.",
        {"document" => {"type" => "string", "description" => "An asset id from list_documents"}}, ["document"]) do |args, reply|
        file = asset_session.document(args["document"].as_s)
        undid = file.asset_document.undo
        reply.call(MCP::Reply.json(document_json(file).tap { |res| res.as_h["undid"] = JSON::Any.new(undid) }))
      end,
      tool("redo_document", "Redoes the last undone edit on an open editable asset document.",
        {"document" => {"type" => "string", "description" => "An asset id from list_documents"}}, ["document"]) do |args, reply|
        file = asset_session.document(args["document"].as_s)
        redid = file.asset_document.redo
        reply.call(MCP::Reply.json(document_json(file).tap { |res| res.as_h["redid"] = JSON::Any.new(redid) }))
      end,
      tool("save_document", "Saves an open editable asset document to disk.",
        {"document" => {"type" => "string", "description" => "An asset id from list_documents"}}, ["document"]) do |args, reply|
        session = asset_session
        file = session.document(args["document"].as_s)
        file.save
        log("An agent saved #{file.kind} document #{file.reference}")
        reply.call(MCP::Reply.json(document_json(file)))
      end,
      tool("create_document", "Creates a new blank editable asset document of any registered kind at a path under the asset root and imports it in the background.",
        {"id"      => {"type" => "string", "description" => "The new asset's logical id"},
         "kind"    => {"type" => "string", "description" => "A registered document kind from list_documents"},
         "path"    => {"type" => "string", "description" => "Path under the asset root"},
         "options" => {"type" => "object", "description" => "Kind-specific creation options (for data: {\"schema\": ..., \"table\": true})"}},
        ["id", "kind", "path"]) do |args, reply|
        session = asset_session
        id, kind, path = args["id"].as_s, args["kind"].as_s, args["path"].as_s
        options = args["options"]?.try(&.as_h?) || {} of String => JSON::Any
        session.create_document(id, kind, path, options)
        log("An agent created #{kind} document #{id} at #{path}")
        reply.call(MCP::Reply.json(JSON::Any.new({"id" => JSON::Any.new(id), "kind" => JSON::Any.new(kind),
                                                  "path" => JSON::Any.new(path), "importing" => JSON::Any.new(true)})))
      end,
      tool("get_document_schema", "JSON Schema of any registered editable asset document kind, of its operations when operations=true, " \
                                  "or with errors=true the error codes its documents report (the stable codes and the kind's domain_codes).",
        {"kind"       => {"type" => "string", "description" => "A registered document kind from list_documents"},
         "operations" => {"type" => "boolean", "description" => "Return the operations schema instead of the document schema"},
         "errors"     => {"type" => "boolean", "description" => "Return the kind's error codes instead of a schema"},
         "schema"     => {"type" => "string", "description" => "Optional sub-schema id (required for kind data)"}}, ["kind"]) do |args, reply|
        session = asset_session
        kind = args["kind"].as_s
        type = kind == E::BuildProfileDocument::KIND ? E::BuildProfileType.new(session.project.definition) : session.documents[kind]
        schema = if args["errors"]?.try(&.as_bool?)
                   type.error_catalog
                 elsif args["operations"]?.try(&.as_bool?)
                   type.operations_schema(@registry)
                 else
                   type.document_schema(@registry, args["schema"]?.try(&.as_s?))
                 end
        reply.call(MCP::Reply.json(schema))
      end,
    ]
  end

  private def json_schema(kind : String, data_schema : String?) : JSON::Any
    case kind
    when "scene"           then SceneData::JSONSchema.document(@registry)
    when "data_operations" then SceneData::JSONSchema.data_operations
    when "data"
      SceneData::JSONSchema.data(@registry, data_schema || raise ArgumentError.new("kind data needs a schema id; data_schemas lists them"))
    else SceneData::JSONSchema.operations
    end
  end

  private def apply_asset_document_operations(id : String, args : Hash(String, JSON::Any)) : JSON::Any
    file = asset_session.document(id)
    doc = file.asset_document
    ops = args["operations"].as_a
    expected = args["revision"]?.try(&.as_i64?).try(&.to_u64)
    inverse = doc.apply_json(ops, expected_revision: expected)
    log("An agent applied #{ops.size} #{file.kind} operation#{ops.size == 1 ? "" : "s"} to #{file.reference}")
    document_json(file, inverse: inverse)
  end

  private def document_json(file : E::EditableFile, *, with_document = false, inverse : Array(JSON::Any)? = nil) : JSON::Any
    doc = file.asset_document
    result = {
      "document" => JSON::Any.new(file.reference),
      "kind"     => JSON::Any.new(file.kind),
      "revision" => JSON::Any.new(doc.revision.to_i64),
      "dirty"    => JSON::Any.new(file.dirty?),
      "can_undo" => JSON::Any.new(doc.can_undo?),
      "can_redo" => JSON::Any.new(doc.can_redo?),
    }
    doc.metadata.each { |key, value| result[key] = value }
    result["inverse"] = JSON::Any.new(inverse) if inverse
    result["value"] = doc.tree if with_document
    JSON::Any.new(result)
  end

  private def data_json(file : E::DataFile, *, with_document = false) : JSON::Any
    document = file.document
    result = {
      "document" => JSON::Any.new(file.reference), "schema" => JSON::Any.new(document.schema_id),
      "table" => JSON::Any.new(document.table?), "revision" => JSON::Any.new(document.revision.to_i64),
      "dirty" => JSON::Any.new(file.dirty?), "rows" => JSON.parse(document.row_ids.to_json),
    }
    result["value"] = document.tree if with_document
    JSON::Any.new(result)
  end

  private def asset_session : E::ProjectSession
    @project_session || raise ArgumentError.new("Asset tools need an open project")
  end

  # Use the same selection provider as the sidebar, without capturing
  # entire files or sending diagnostics in an ordinary state read.
  def mode_snapshot(id : String = mode, *, selection = true) : JSON::Any
    info = @plugins.mode(id)
    tab = info.mode
    sources = tab.attachment_sources
    data = tab.mode_state.as_h.dup
    data["mode"] = JSON::Any.new(id)
    data["attachments"] = JSON.parse(sources.map(&.kind.to_s.downcase).to_json)
    if selection
      data["selection"] = JSON::Any.new(nil)
      if (source = sources.find(&.kind.selection?)) && (id != "code" || data["path"]?.try(&.as_s?))
        begin
          item = source.capture
          large = item.text.bytesize > 65_536
          data["selection"] = JSON.parse({name: item.name, target: item.target, text: large ? nil : item.text, truncated: large}.to_json)
        rescue error : ArgumentError
          data["selection_hint"] = JSON::Any.new(error.message)
        end
      end
    end
    JSON::Any.new(data)
  end

  private def command_tools : Array(MCP::Tool)
    [
      tool("get_mode_context", "Read the active tab or a named mode without switching. Returns the current document, identifiers and selection snapshot where available. In Materials, material_preview includes screen inputs and GPU measurement status, results and baseline. Use get_document for complete drafts. Text ranges use UTF-8 bytes, end exclusive.",
        {"mode" => {"type" => "string", "description" => "Mode id from get_state. Defaults to the visible tab."}}) do |args, reply|
        reply.call(MCP::Reply.json(mode_snapshot(args["mode"]?.try(&.as_s) || mode)))
      end,
      tool("reveal_reference", "Switch to and focus a verified garnet:// target from get_mode_context, such as garnet://ui/hud/play or garnet://materials/rock/tint. Encode each identifier separately.",
        {"target" => {"type" => "string"}}, ["target"]) do |args, reply|
        unless reveal_reference(args["target"].as_s)
          next reply.call(MCP::Reply.failure("Unknown or stale Workshop reference"))
        end
        reply.call(MCP::Reply.json(mode_snapshot))
      end,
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
      tool("get_state", "The editor's state: project, active mode and the available modes, open scenes, the active scene's revision, history and selection, and active_context for the visible tab.") do |_args, reply|
        reply.call(MCP::Reply.json(editor_state))
      end,
      tool("get_scene", "The open scene's authored document (version 1 JSON) and its revision.") do |_args, reply|
        reply.call(MCP::Reply.json(JSON::Any.new({"scene" => JSON::Any.new(active_scene_id), "revision" => JSON::Any.new(document.revision.to_i64),
                                                  "document" => JSON.parse(document.to_json)})))
      end,
      tool("apply_operations", "Applies operations as one undoable edit: scene operations to the open scene (see get_schema operations), " \
                               "or, with document naming any registered editable asset (data, material, or plugin kinds), that document's operations. " \
                               "Errors report a code, the path of the offending value and what was expected.",
        {"operations" => {"type" => "array", "items" => {"type" => "object"}, "description" => "Operations such as {\"op\":\"rename\",\"node\":\"gate\",\"name\":\"Front gate\"}"},
         "revision"   => {"type" => "integer", "description" => "Fail unless the document is still at this revision"},
         "document"   => {"type" => "string", "description" => "An editable asset id, or the open scene's id (the default)"}}, ["operations"]) do |args, reply|
        if target = editable_target(args["document"]?.try(&.as_s?))
          next reply.call(MCP::Reply.json(apply_asset_document_operations(target, args)))
        end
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
        reply.call(MCP::Reply.json(JSON::Any.new({"selection" => JSON.parse(@nodes.ids.to_json)})))
      end,
      tool("find_nodes", "IDs of the open scene's nodes matching a hierarchy search: words match IDs and names, " \
                         "t:word a component type or label (t:light), and -term negates.",
        {"query" => {"type" => "string"}}, ["query"]) do |args, reply|
        reply.call(MCP::Reply.json(JSON::Any.new({"ids" => JSON.parse(document.find_nodes(args["query"].as_s).to_json)})))
      end,
      tool("get_schema", "JSON Schema of this project's scene documents (scene), scene operations (operations), " \
                         "data assets of one data schema (data, with schema) or data operations (data_operations).",
        {"kind"   => {"enum" => ["scene", "operations", "data", "data_operations"]},
         "schema" => {"type" => "string", "description" => "The data schema id, for kind data"}}, ["kind"]) do |args, reply|
        reply.call(MCP::Reply.json(json_schema(args["kind"].as_s, args["schema"]?.try(&.as_s?))))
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
      tool("get_frame_dump", "The latest render frame pass dump (pass names, target sizes, draw/instance/triangle counts, CPU and GPU timings), plus ranked fragment instruction counts in Shader Complexity view, Preview ECS system timings and editor traces.") do |_args, reply|
        reply.call(MCP::Reply.json(frame_dump_json))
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
      "active_context" => mode_snapshot(selection: false),
      "mode"           => JSON::Any.new(mode),
      "modes"          => JSON.parse(@plugins.modes.map { |info| {"id" => info.id, "title" => info.title} }.to_json),
      "scene"          => JSON::Any.new(active_scene_id),
      "revision"       => JSON::Any.new(document.revision.to_i64),
      "can_undo"       => JSON::Any.new(document.can_undo?),
      "can_redo"       => JSON::Any.new(document.can_redo?),
      "selection"      => JSON.parse(@nodes.ids.to_json),
    }
    @editor_profile.try { |profile| state["profile"] = JSON::Any.new(profile.name) }
    if session
      state["project"] = JSON::Any.new(session.project.name)
      state["open_scenes"] = JSON.parse(session.scene_ids.to_json)
      state["dirty"] = JSON::Any.new(session.active.dirty?)
      state["open_data"] = JSON.parse(session.data_ids.to_json)
      state["open_documents"] = JSON.parse(session.document_ids.to_json)
      state["document_kinds"] = JSON.parse(session.documents.kinds.to_json)
      state["transaction_undo"] = JSON::Any.new(session.transactions.last_undo.try(&.label))
      state["transaction_redo"] = JSON::Any.new(session.transactions.last_redo.try(&.label))
    end
    JSON::Any.new(state)
  end
end
