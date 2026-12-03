require "spec"
require "file_utils"
require "http/client"
require "uuid"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/editor/workspace"

private def test_font : Garnet::Text::FontFamily
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
end

private def call_mcp(editor : Garnet::Editor::Workspace, url : String, tool : String,
                     arguments = {} of String => JSON::Any) : JSON::Any
  token = editor.mcp.try(&.token) || raise "MCP not started"
  body = {
    "jsonrpc" => "2.0",
    "id"      => 1,
    "method"  => "tools/call",
    "params"  => {"name" => tool, "arguments" => arguments},
  }.to_json
  done = Channel(JSON::Any).new(1)
  spawn do
    response = HTTP::Client.post(url,
      headers: HTTP::Headers{"Content-Type" => "application/json", "Authorization" => "Bearer #{token}"},
      body: body)
    done.send(JSON.parse(response.body))
  end
  deadline = Time.instant + 10.seconds
  loop do
    editor.frame(1200_f32, 800_f32)
    select
    when payload = done.receive
      return payload["result"]
    else
      raise "MCP call #{tool} timed out" if Time.instant > deadline
      sleep 2.milliseconds
    end
  end
end

private def with_v3_project(&)
  root = File.join(Dir.tempdir, "garnet-v3-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(File.join(root, "assets", "materials"))
  File.write(File.join(root, "garnet.project.json"), <<-JSON)
    {
      "schema": 1,
      "name": "V3 Test",
      "app_id": "org.example.v3",
      "executable": "V3Test",
      "entry": "game.cr",
      "assets": {"roots": ["assets"]},
      "scenes": {"paths": [], "start": "level"},
      "targets": {"desktop": {"platform": "desktop", "backend": "gl"}}
    }
    JSON
  File.write(File.join(root, "game.cr"), %q(puts "ok"))
  File.write(File.join(root, "assets", "level.json"), %({"version":1,"root":{"id":"level"}}))
  File.write(File.join(root, "assets", "level.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
    {guid: UUID.random.to_s, kind: "scene", id: "level", settings: {} of String => String}.to_json)

  base_mat = <<-JSON
    {
      "version": 1,
      "schema": "garnet.material_asset",
      "schema_version": 1,
      "value": {
        "tint": [0.2, 0.4, 0.9, 1.0],
        "double_sided": false
      }
    }
    JSON
  child_mat = <<-JSON
    {
      "version": 1,
      "schema": "garnet.material_asset",
      "schema_version": 1,
      "value": {
        "base": "mat.base",
        "unlit": true
      }
    }
    JSON
  File.write(File.join(root, "assets", "materials", "base.material.json"), base_mat)
  File.write(File.join(root, "assets", "materials", "base.material.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
    {guid: UUID.random.to_s, kind: "material", id: "mat.base", settings: {} of String => String}.to_json)
  File.write(File.join(root, "assets", "materials", "child.material.json"), child_mat)
  File.write(File.join(root, "assets", "materials", "child.material.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
    {guid: UUID.random.to_s, kind: "material", id: "mat.child", settings: {} of String => String}.to_json)

  factory = ->(_project : Garnet::Editor::Project) do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::MaterialAssets.register(registry)
    registry
  end
  yield root, factory
ensure
  FileUtils.rm_rf(root) if root
end

describe "V3 Materials and Profiler workspaces" do
  it "resolves material inheritance chains, override origins, and sphere/quad previews" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::MaterialAssets.register(registry)
    sources = {
      "mat.base" => <<-JSON,
        {"version": 1, "schema": "garnet.material_asset", "schema_version": 1,
         "value": {"tint": [0.1, 0.2, 0.9, 1.0], "double_sided": false}}
        JSON
      "mat.child" => <<-JSON,
        {"version": 1, "schema": "garnet.material_asset", "schema_version": 1,
         "value": {"base": "mat.base", "unlit": true}}
        JSON
    }
    resolver = Garnet::SceneData::MaterialAssets::Resolver.new(registry, sources)
    resolver.inheritance_chain("mat.child").should eq(["mat.child", "mat.base"])

    schema_id, resolved, origins = resolver.resolve_with_origins("mat.child")
    schema_id.should eq(Garnet::SceneData::MaterialAssets::STANDARD)
    origins["base"].should eq("override")
    origins["unlit"].should eq("override")
    origins["tint"].should eq("inherited:mat.base")
    origins["double_sided"].should eq("inherited:mat.base")
    origins["casts_shadow"].should eq("default")
    resolved["unlit"].as_bool.should be_true
    resolved["double_sided"].as_bool.should be_false

    blue_mat = resolver.material("mat.child")
    sphere_blue = Garnet::SceneData::MaterialAssets.preview(blue_mat, shape: :sphere, size: 64)
    quad_blue = Garnet::SceneData::MaterialAssets.preview(blue_mat, shape: :quad, size: 64)
    sphere_blue.bytes.should_not eq(quad_blue.bytes)

    red_mat = Garnet::Graphics::Material3D.new(Garnet::Color.new(0.95_f32, 0.1_f32, 0.1_f32, 1_f32))
    sphere_red = Garnet::SceneData::MaterialAssets.preview(red_mat, shape: :sphere, size: 64)
    sphere_red.bytes.should_not eq(sphere_blue.bytes)
  end

  it "edits materials with inheritance, override reset, live preview, and MCP sync in MaterialsMode" do
    with_v3_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, test_font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        editor.frame(1200_f32, 800_f32)
        url = editor.start_mcp

        call_mcp(editor, url, "run_command", {"id" => JSON::Any.new("workspace.mode.materials")})
        editor.mode.should eq("materials")

        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_material("mat.child")
        editor.frame(1200_f32, 800_f32)

        mode.last_chain.should eq(["mat.child", "mat.base"])
        mode.last_origins["unlit"].should eq("override")
        mode.last_origins["tint"].should eq("inherited:mat.base")
        before_bytes = mode.preview_image.should_not(be_nil).bytes.dup

        # Edit mat.child tint via MCP; preview image and live MaterialLibrary3D both update.
        edited = call_mcp(editor, url, "apply_document_operations", {
          "document"   => JSON::Any.new("mat.child"),
          "operations" => JSON.parse(%([{"op": "set", "key": "tint", "value": [0.95, 0.15, 0.1, 1.0]}])),
        })["structuredContent"]
        edited["revision"].should eq(1)
        editor.frame(1200_f32, 800_f32)

        mode.last_origins["tint"].should eq("override")
        after_bytes = mode.preview_image.should_not(be_nil).bytes.dup
        after_bytes.should_not eq(before_bytes)
        editor.material_library["mat.child"]?.should_not(be_nil).tint.red.should be_close(0.95_f32, 0.01_f32)

        # Reset the tint override from MaterialsMode and verify inheritance returns.
        mode.reset_override("tint")
        editor.frame(1200_f32, 800_f32)
        mode.last_origins["tint"].should eq("inherited:mat.base")
        editor.material_library["mat.child"]?.should_not(be_nil).tint.blue.should be_close(0.9_f32, 0.01_f32)

        # Toggle preview shape via command palette.
        call_mcp(editor, url, "run_command", {"id" => JSON::Any.new("materials.preview_quad")})
        editor.frame(1200_f32, 800_f32)
        mode.preview_shape.should eq(:quad)
      ensure
        editor.close
      end
    end
  end

  it "displays pass metrics in ProfilerMode and exposes get_frame_dump over MCP" do
    with_v3_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, test_font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        profiler = Garnet::Graphics::FrameProfiler.new("metal", dump_path: nil)
        profiler.enabled = true
        timings = Garnet::Graphics::GPUTimings.new
        timings.publish([Garnet::Graphics::GPUPassTiming.new("scene", 1.75)])

        profiler.begin_frame
        profiler.record_pass(Garnet::Graphics::RenderPassDump.new("shadow", 1024, 1024, 1, "rgba8", 4, 12, 1440_i64, 0.42))
        profiler.record_pass(Garnet::Graphics::RenderPassDump.new("scene", 1280, 720, 4, "rgba16f", 9, 28, 8640_i64, 1.15))
        profiler.end_frame(timings)

        editor.frame_profiler = profiler
        editor.gpu_timings = timings
        editor.frame(1200_f32, 800_f32)
        url = editor.start_mcp

        call_mcp(editor, url, "run_command", {"id" => JSON::Any.new("workspace.mode.profiler")})
        editor.mode.should eq("profiler")
        editor.frame(1200_f32, 800_f32)

        ui = call_mcp(editor, url, "get_ui")["structuredContent"]["nodes"].as_a
        test_ids = ui.compact_map { |node| node["test_id"]?.try(&.as_s?) }
        test_ids.should contain("profiler-summary")
        test_ids.should contain("profiler-pass:0:shadow")
        test_ids.should contain("profiler-pass:1:scene")

        dump = call_mcp(editor, url, "get_frame_dump")["structuredContent"]
        dump["version"].should eq(1)
        dump["render"]["backend"].should eq("metal")
        dump["render"]["totals"]["draws"].should eq(13)
        dump["render"]["totals"]["triangles"].should eq(10080)
        dump["render"]["passes"][1]["gpu_milliseconds"].as_f.should be_close(1.75, 0.001)

        profiler_mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        out_path = profiler_mode.export_dump
        File.file?(out_path).should be_true
        JSON.parse(File.read(out_path))["render"]["backend"].should eq("metal")
      ensure
        editor.close
      end
    end
  end
  it "opens profile sessions recorded by player builds in ProfilerMode and over MCP" do
    with_v3_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, test_font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        frames = (0...6).map do |index|
          interval = index == 4 ? 80_000_000_i64 : 16_000_000_i64
          Garnet::Profile::FrameSample.new(index.to_u32, index.to_i64 * 16_000_000, interval, 8_000_000_i64, 4_194_304_i64, 0_i64,
            1024_i64, index == 4 ? 1_u32 : 0_u32, index == 4 ? 3_000_000_i64 : 0_i64, 0, 0_i64)
        end
        update = Garnet::Schedule::Phase::Update.value.to_u8
        recorded = Garnet::Profile::Session.new({"backend" => JSON::Any.new("metal")}, ["game.ai", "scene", "boss_spawn"], frames,
          frames.map { |frame| Garnet::Profile::SystemSample.new(frame.index, 0_u16, update, 1_u16, 1_000_000_i64) },
          frames.map { |frame| Garnet::Profile::PassSample.new(frame.index, 1_u16, 2_000_000_i64, 3_000_000_i64, 7, 9, 900_i64) },
          [Garnet::Profile::MarkerSample.new(4_u32, 2_u16, 64_000_000_i64)], [] of Garnet::Profile::CounterSample,
          [Garnet::Profile::GCPauseSample.new(4_u32, 65_000_000_i64, 3_000_000_i64, 1_000_000_i64)])
        base = project.root
        Dir.mkdir_p(File.join(base, ".garnet", "profiles"))
        path = File.join(base, ".garnet", "profiles", "desktop-1.gprof")
        recorded.write(path)
        File.write(File.join(base, "broken.gprof"), "not a session")
        # Newest first: the recorded session is the latest.
        File.touch(File.join(base, "broken.gprof"), Time.utc - 1.hour)
        editor.frame(1200_f32, 800_f32)
        url = editor.start_mcp

        listed = call_mcp(editor, url, "list_profile_sessions")["structuredContent"]
        listed["sessions"].as_a.map(&.as_s).should eq([path, File.join(base, "broken.gprof")])
        listed["open"].raw.should be_nil

        # Run from the palette, the command switches to the Profiler; remote
        # commands leave the user's mode alone, so switch first here.
        call_mcp(editor, url, "run_command", {"id" => JSON::Any.new("workspace.mode.profiler")})
        call_mcp(editor, url, "run_command", {"id" => JSON::Any.new("profiler.open_session")})
        editor.mode.should eq("profiler")
        editor.frame(1200_f32, 800_f32)
        ids = call_mcp(editor, url, "get_ui")["structuredContent"]["nodes"].as_a.compact_map { |node| node["test_id"]?.try(&.as_s?) }
        ids.should contain("profiler-session-file:#{File.join(".garnet", "profiles", "desktop-1.gprof")}")
        ids.should contain("profiler-session-file:broken.gprof")

        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.open_session(File.join(base, "broken.gprof")).should be_false
        mode.choosing?.should be_true
        mode.open_session(path).should be_true
        mode.choosing?.should be_false
        editor.profile_session_path.should eq(path)
        editor.frame(1200_f32, 800_f32)
        ids = call_mcp(editor, url, "get_ui")["structuredContent"]["nodes"].as_a.compact_map { |node| node["test_id"]?.try(&.as_s?) }
        %w[profiler-summary profiler-session-frames profiler-session-gc profiler-pass:0:scene profiler-system:game.ai
          profiler-hitch:4 profiler-marker:4:boss_spawn profiler-close-session].each { |id| ids.should contain(id) }

        summary = call_mcp(editor, url, "get_profile_summary")["structuredContent"]
        summary["path"].should eq(path)
        summary["frames"].should eq(6)
        summary["meta"]["backend"].should eq("metal")
        summary["hitches"][0]["frame"].should eq(4)
        summary["passes"][0]["gpu_milliseconds"]["p50"].as_f.should eq(3.0)
        summary["gc"]["collections"].should eq(1)
        ranged = call_mcp(editor, url, "get_profile_summary", {"from_frame" => JSON::Any.new(0_i64), "to_frame" => JSON::Any.new(2_i64)})
        ranged["structuredContent"]["frames"].should eq(3)
        bad = call_mcp(editor, url, "get_profile_summary", {"path" => JSON::Any.new("broken.gprof")})
        bad["isError"].as_bool.should be_true

        call_mcp(editor, url, "run_command", {"id" => JSON::Any.new("profiler.close_session")})
        editor.profile_session.should be_nil
        opened = call_mcp(editor, url, "open_profile_session", {"path" => JSON::Any.new(File.join(".garnet", "profiles", "desktop-1.gprof"))})
        opened["structuredContent"]["frames"].should eq(6)
        editor.profile_session_path.should eq(path)
        call_mcp(editor, url, "run_command", {"id" => JSON::Any.new("profiler.close_session")})
        call_mcp(editor, url, "run_command", {"id" => JSON::Any.new("profiler.open_latest_session")})
        editor.profile_session_path.should eq(path)
      ensure
        editor.close
      end
    end
  end
end
