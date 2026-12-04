require "spec"
require "file_utils"
require "http/client"
require "uuid"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-ui/testing"
require "../src/garnet-scene-data/editor/workspace"

module ProfilerWorkbenchFixture
  alias E = Garnet::Editor
  alias P = Garnet::Editor::Profiler
  alias U = Garnet::UI

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.sample_session(*, frame_count : Int32 = 12, include_gpu : Bool = true,
                          slow_multiplier : Float64 = 1.0) : Garnet::Profile::Session
    frames = [] of Garnet::Profile::FrameSample
    systems = [] of Garnet::Profile::SystemSample
    passes = [] of Garnet::Profile::PassSample
    markers = [] of Garnet::Profile::MarkerSample
    counters = [] of Garnet::Profile::CounterSample
    pauses = [] of Garnet::Profile::GCPauseSample

    names = ["game.ai", "physics.step", "job.cull", "shadow", "scene", "boss_spawn", "entities"]
    update = Garnet::Schedule::Phase::Update.value.to_u8
    physics = Garnet::Schedule::Phase::FixedUpdate.value.to_u8

    clock = 0_i64
    frame_count.times do |idx|
      hitch = idx == frame_count // 2
      interval_ms = (hitch ? 48.0 : 12.0) * slow_multiplier
      interval_ns = (interval_ms * 1e6).round.to_i64
      ai_ms = (hitch ? 18.0 : 1.5) * slow_multiplier
      phys_ms = (hitch ? 4.0 : 1.0) * slow_multiplier
      cull_ms = 0.8 * slow_multiplier
      gc_ns = hitch ? (14.0 * slow_multiplier * 1e6).round.to_i64 : 0_i64
      work_ns = ((ai_ms + phys_ms + 2.5) * 1e6).round.to_i64

      frames << Garnet::Profile::FrameSample.new(
        idx.to_u32, clock, interval_ns, work_ns,
        (64 + idx * 2).to_i64 * 1024 * 1024, 4_i64 * 1024 * 1024, (32 + idx * 4).to_i64 * 1024,
        hitch ? 1_u32 : 0_u32, gc_ns, 4, 1_500_000_i64
      )
      systems << Garnet::Profile::SystemSample.new(idx.to_u32, 0_u16, update, 1_u16, (ai_ms * 1e6).round.to_i64, clock + 200_000_i64, 0_u8)
      systems << Garnet::Profile::SystemSample.new(idx.to_u32, 1_u16, physics, 2_u16, (phys_ms * 1e6).round.to_i64, clock + 2_000_000_i64, 0_u8)
      systems << Garnet::Profile::SystemSample.new(idx.to_u32, 2_u16, update, 1_u16, (cull_ms * 1e6).round.to_i64, clock + 500_000_i64, 1_u8)

      shadow_gpu = include_gpu ? (1.2 * slow_multiplier * 1e6).round.to_i64 : Garnet::Profile::NO_GPU
      scene_gpu = include_gpu ? (3.4 * slow_multiplier * 1e6).round.to_i64 : Garnet::Profile::NO_GPU
      passes << Garnet::Profile::PassSample.new(idx.to_u32, 3_u16, 600_000_i64, shadow_gpu, 12, 24, 14_000_i64)
      passes << Garnet::Profile::PassSample.new(idx.to_u32, 4_u16, 1_400_000_i64, scene_gpu, 35, 90, 92_000_i64)
      counters << Garnet::Profile::CounterSample.new(idx.to_u32, 6_u16, (100 + idx * 5).to_f64)
      if hitch
        markers << Garnet::Profile::MarkerSample.new(idx.to_u32, 5_u16, clock + 1_000_000_i64)
        pauses << Garnet::Profile::GCPauseSample.new(idx.to_u32, clock + 4_000_000_i64, gc_ns, gc_ns // 2)
      end
      clock += interval_ns
    end

    Garnet::Profile::Session.new({"backend" => JSON::Any.new("metal")}, names, frames, systems, passes, markers, counters, pauses)
  end

  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-prof-wb-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(root, "assets", "textures"))
    Dir.mkdir_p(File.join(root, "assets", "budgets"))
    File.write(File.join(root, "garnet.project.json"), <<-JSON)
      {
        "schema": 1,
        "name": "Profiler Workbench Test",
        "app_id": "org.example.profwb",
        "executable": "ProfWB",
        "entry": "game.cr",
        "assets": {"roots": ["assets"]},
        "scenes": {"paths": [], "start": "level"},
        "targets": {"desktop": {"platform": "desktop", "backend": "metal"}}
      }
      JSON
    File.write(File.join(root, "game.cr"), %q(puts "ok"))
    File.write(File.join(root, "assets", "level.json"), <<-JSON)
      {
        "version": 1,
        "root": {
          "id": "level",
          "children": [
            {"id": "hero", "name": "Hero"},
            {"id": "crate", "name": "Crate"}
          ]
        }
      }
      JSON
    File.write(File.join(root, "assets", "level.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "scene", id: "level", settings: {} of String => String}.to_json)

    File.write(File.join(root, "assets", "budgets", "default.budget.json"), Garnet::SceneData::BudgetDocument.default.to_json)
    File.write(File.join(root, "assets", "budgets", "default.budget.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "budget", id: "budgets.default", settings: {} of String => String}.to_json)

    File.write(File.join(root, "assets", "textures", "hero.png"), Bytes.new(4096, 1_u8))
    File.write(File.join(root, "assets", "textures", "hero.png#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "texture", id: "tex.hero", settings: {"format" => "astc_4x4"}}.to_json)

    factory = ->(_project : Garnet::Editor::Project) { Garnet::SceneData::Registry.new }
    yield root, factory
  ensure
    FileUtils.rm_rf(root) if root
  end

  def self.call_mcp(editor : Garnet::Editor::Workspace, url : String, tool : String,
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
      editor.frame(1280_f32, 860_f32)
      select
      when payload = done.receive
        return payload["result"]
      else
        raise "MCP call #{tool} timed out" if Time.instant > deadline
        sleep 2.milliseconds
      end
    end
  end

  @[E::Plugin(id: "spec.profiler.audio_lane")]
  class AudioLanePlugin < E::ProfilerLane
    def lane_id : String
      "audio_voices"
    end

    def label : String
      "Audio Voices"
    end

    def spans(session : Garnet::Profile::Session?, frame : UInt32?) : Array(E::CustomLaneSpan)
      return [] of E::CustomLaneSpan unless session && frame
      [E::CustomLaneSpan.new("audio.mix", "audio", 0.25, 1.1)]
    end
  end

  @[E::Plugin(id: "spec.profiler.network_view")]
  class NetworkViewPlugin < E::ProfilerView
    def tab_id : String
      "network"
    end

    def title : String
      "Network"
    end

    def build(context : E::Context, session : Garnet::Profile::Session?,
              range : Tuple(UInt32, UInt32)?) : Garnet::Entity
      panel = U::Widgets.panel
      U.build(panel, context.font) do |gui|
        label = gui.label("Network bandwidth: 42 KB/s", size: 12_f32)
        label << U::Semantics.new(:text, "Network bandwidth: 42 KB/s", test_id: "profiler-plugin-network")
      end
      panel
    end
  end

  @[E::Plugin(id: "spec.profiler.custom_source")]
  class CustomCaptureSource < E::CaptureSource
    def source_id : String
      "mock_import"
    end

    def label : String
      "Mock Import"
    end

    def capture(context : E::Context) : String?
      nil
    end
  end
end

describe "Profiler Workbench Models & Operations" do
  it "records up to 600 frames in LiveProfileRecorder with pause/resume/clear and .gprof save/load" do
    recorder = Garnet::Editor::LiveProfileRecorder.new(600)
    recorder.recording?.should be_true

    615.times do |idx|
      pass = Garnet::Graphics::RenderPassDump.new("scene", 1280, 720, 4, "rgba16f", 8, 16, 4000_i64, 1.1, nil)
      recorder.record_frame(
        interval_ms: 14.0 + (idx % 5),
        spans: [
          Garnet::Editor::Profiler::SpanInput.new("game.update", "update", 0.1, 1.2, 1, 0_u8),
          Garnet::Editor::Profiler::SpanInput.new("job.skinning", "update", 0.3, 0.7, 1, 1_u8),
        ],
        passes: [pass],
        gc_pauses: idx == 610 ? [Garnet::Editor::Profiler::GCPauseInput.new(2.0, 4.5, 2.2)] : [] of Garnet::Editor::Profiler::GCPauseInput,
        markers: idx == 610 ? [{"wave_start", 1.0}] : [] of Tuple(String, Float64),
        counters: [{"enemies", (idx % 20).to_f64}],
      )
    end

    # Ring buffer caps strictly at 600 most recent frames (15..614).
    recorder.size.should eq(600)
    recorder.frames.first.index.should eq(15_u32)
    recorder.frames.last.index.should eq(614_u32)

    # Pause suppresses new frames; resume re-enables recording.
    recorder.pause
    recorder.paused?.should be_true
    recorder.record_frame(interval_ms: 16.0).should be_nil
    recorder.size.should eq(600)
    recorder.resume
    recorder.record_frame(interval_ms: 16.0).should eq(615_u32)
    recorder.size.should eq(600)
    recorder.frames.last.index.should eq(615_u32)

    # Round-trip through .gprof preserving NO_GPU as unavailable (nil in summary).
    dir = File.join(Dir.tempdir, "garnet-live-prof-#{Random::Secure.hex(6)}")
    path = File.join(dir, "live.gprof")
    begin
      recorder.save_gprof(path, backend: "gl")
      loaded = Garnet::Profile::Session.read(path)
      loaded.frames.size.should eq(600)
      summary = loaded.summary
      summary.gpu_milliseconds.should be_nil
      summary.gc_collections.should eq(1)
      summary.markers.any?(&.name.==("wave_start")).should be_true
      summary.systems.any?(&.name.==("render.scene")).should be_true
    ensure
      FileUtils.rm_rf(dir)
    end

    recorder.clear
    recorder.empty?.should be_true
    recorder.frame_counter.should eq(0_u32)
  end

  it "supports invertible operations, undo/redo, revision checks, and budget evaluation on BudgetDocument" do
    doc = Garnet::SceneData::BudgetDocument.default
    doc.kind.should eq("budget")
    doc.revision.should eq(0_u64)

    ops = JSON.parse(<<-JSON).as_a
      [
        {"op": "set_budget", "platform": "ios", "metric": "frame_ms", "value": 14.5},
        {"op": "set_system_budget", "platform": "*", "system": "game.ai", "ms": 1.0},
        {"op": "annotate", "session": "captures/boss.gprof", "frame": 6, "text": "hitch: navmesh rebuild"},
        {"op": "set_baseline", "session": "captures/main.gprof"}
      ]
      JSON
    inverse = doc.apply_json(ops, expected_revision: 0_u64)
    doc.revision.should eq(1_u64)
    doc.platform_target("ios", "frame_ms").should eq(14.5)
    doc.system_target("ios", "game.ai").should eq(1.0)
    doc.annotation_for("captures/boss.gprof", 6).try(&.text).should eq("hitch: navmesh rebuild")
    doc.baseline.should eq("captures/main.gprof")

    # Stale revision fails with revision_conflict.
    expect_raises(Garnet::SceneData::Error) do
      doc.apply_json([JSON.parse(%({"op":"remove_budget","platform":"ios","metric":"frame_ms"}))], expected_revision: 0_u64)
    end

    # Undo/redo and applying inverses both restore prior state.
    doc.undo.should be_true
    doc.platform_target("ios", "frame_ms").should eq(16.6)
    doc.system_target("ios", "game.ai").should be_nil
    doc.annotation_for("captures/boss.gprof", 6).should be_nil
    doc.redo.should be_true
    doc.platform_target("ios", "frame_ms").should eq(14.5)

    doc.apply_json(inverse)
    doc.platform_target("ios", "frame_ms").should eq(16.6)
    doc.system_target("ios", "game.ai").should be_nil

    # Remove ops & replace_document work cleanly.
    doc.apply_json([
      JSON.parse(%({"op":"set_system_budget","platform":"desktop","system":"game.ai","ms":0.8})),
      JSON.parse(%({"op":"set_budget","platform":"desktop","metric":"frame_ms","value":10.0})),
      JSON.parse(%({"op":"set_budget","platform":"desktop","metric":"gc_pause_p99_ms","value":1.5})),
    ])

    session = ProfilerWorkbenchFixture.sample_session
    violations = doc.evaluate(session.summary, "desktop", resident_texture_mb: 300.0)
    metrics = violations.map(&.metric)
    metrics.should contain("frame_ms")
    metrics.should contain("gc_pause_p99_ms")
    metrics.should contain("resident_texture_mb")
    metrics.should contain("game.ai")
  end

  it "computes p50/p95/p99/mean deltas and regression flags in ProfileComparison" do
    baseline = ProfilerWorkbenchFixture.sample_session(slow_multiplier: 1.0)
    current = ProfilerWorkbenchFixture.sample_session(slow_multiplier: 1.6)
    budget = Garnet::SceneData::BudgetDocument.default
    budget.apply_json([JSON.parse(%({"op":"set_system_budget","platform":"*","system":"game.ai","ms":1.5}))])

    diff = Garnet::Editor::ProfileComparison.compare(
      baseline.summary,
      current.summary,
      baseline_label: "main.gprof",
      current_label: "branch.gprof",
      budget: budget,
      platform: "desktop",
    )
    diff.frame_ms.p95_delta.should be > 0.0
    diff.frame_ms.regression.should be_true
    diff.gpu_ms.should_not be_nil
    diff.gpu_ms.try(&.regression).should be_true
    ai_delta = diff.systems.find { |item| item.name == "game.ai" } || fail "Expected game.ai delta"
    ai_delta.p95_delta.should be > 0.0
    diff.regressions.should_not be_empty
    diff.budget_violations.any?(&.metric.==("game.ai")).should be_true

    # Range-vs-range comparison within one session.
    range_diff = Garnet::Editor::ProfileComparison.compare_ranges(baseline, {0_u32, 4_u32}, {5_u32, 11_u32})
    range_diff.baseline_label.should eq("Frames 0..4")
    range_diff.current_label.should eq("Frames 5..11")
  end

  it "captures ordered draw submissions, steps 1..N, and round-trips .gframe JSON" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        profiler = Garnet::Graphics::FrameProfiler.new("metal", dump_path: nil)
        profiler.enabled = true
        profiler.begin_frame
        profiler.record_pass(Garnet::Graphics::RenderPassDump.new("shadow", 1024, 1024, 1, "rgba8", 2, 4, 480_i64, 0.5, 0.8))
        profiler.record_pass(Garnet::Graphics::RenderPassDump.new("scene", 1280, 720, 4, "rgba16f", 3, 6, 1800_i64, 1.4, 2.1))
        profiler.end_frame
        editor.frame_profiler = profiler

        capture = editor.capture_frame
        capture.draws.size.should eq(5)
        capture.passes.size.should eq(2)
        capture.draws.first.index.should eq(1)
        capture.draws.last.index.should eq(5)

        step = capture.step_state(3)
        step.current_draw.should eq(3)
        step.visible.size.should eq(2)
        step.highlighted.try(&.index).should eq(3)
        step.highlighted.try(&.pass).should eq("scene")
        step.hidden_count.should eq(2)

        out_path = File.join(root, ".garnet", "frame1.gframe")
        capture.write(out_path)
        reloaded = Garnet::Editor::Profiler::FrameCapture.read(out_path)
        reloaded.draws.size.should eq(5)
        reloaded.draws[2].entity.should eq(capture.draws[2].entity)
        reloaded.draws[2].shader.should eq(capture.draws[2].shader)
      ensure
        editor.close
      end
    end
  end

  it "exports Chrome/Perfetto JSON with traceEvents, GPU lane, and frame dump metadata" do
    session = ProfilerWorkbenchFixture.sample_session
    dump_meta = JSON.parse(%({"version": 1, "backend": "metal"}))
    json_text = Garnet::Editor::Profiler::PerfettoExporter.to_json(session, dump_meta)
    parsed = JSON.parse(json_text)
    parsed["displayTimeUnit"].should eq("ms")
    parsed["garnetFrameDump"]["backend"].should eq("metal")
    events = parsed["traceEvents"].as_a
    events.any? { |item| item["name"]? == "game.ai" && item["ph"]? == "X" }.should be_true
    events.any? { |item| item["cat"]? == "gpu" && item["name"]? == "scene" }.should be_true
    events.any? { |item| item["name"]? == "gc" && item["ph"]? == "X" }.should be_true
  end
end

describe "Profiler Workbench MCP Tools & Interactive UI" do
  it "serves enhanced get_profile_summary(range), find_hitches, and get_frame_capture over MCP" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        recorded = ProfilerWorkbenchFixture.sample_session
        gprof_path = File.join(root, ".garnet", "profiles", "mcp-test.gprof")
        recorded.write(gprof_path)
        editor.open_profile_session(gprof_path)
        editor.frame(1280_f32, 860_f32)
        url = editor.start_mcp

        # get_profile_summary with range {start_frame, end_frame} and budget violations.
        summary = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_summary", {
          "range"    => JSON.parse(%({"start_frame": 2, "end_frame": 8})),
          "platform" => JSON::Any.new("desktop"),
        })["structuredContent"]
        summary["frames"].should eq(7)
        summary["platform"].should eq("desktop")
        summary["budget_violations"].as_a.should_not be_empty
        summary["systems"].as_a.any? { |sys| sys["name"] == "game.ai" && sys["milliseconds"]["p99"].as_f > 0 }.should be_true

        # find_hitches returns ranked slow frames with root_cause and top_spans.
        hitches = ProfilerWorkbenchFixture.call_mcp(editor, url, "find_hitches", {
          "threshold_ms" => JSON::Any.new(25.0),
          "limit"        => JSON::Any.new(5_i64),
        })["structuredContent"]
        hitches["count"].as_i.should eq(1)
        first = hitches["hitches"][0]
        first["frame"].should eq(6)
        first["gc_pause_ms"].as_f.should be > 10.0
        first["top_spans"][0]["name"].should eq("game.ai")
        first["root_cause"].as_s.should contain("game.ai")

        # get_frame_capture returns ordered draw list and passes.
        capture = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_frame_capture", {
          "frame" => JSON::Any.new(42_i64),
        })["structuredContent"]
        capture["frame"].should eq(42)
        capture["draws"].as_a.should_not be_empty
        capture["passes"].as_a.should_not be_empty
      ensure
        editor.close
      end
    end
  end

  it "drives frame strip click/drag, timeline zoom/select, bottom tabs, Frame Debugger, plugins, and budget undo/redo via UI::TestDriver" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        # Open session without GPU timings first to verify explicit "not available" UI.
        no_gpu = ProfilerWorkbenchFixture.sample_session(include_gpu: false)
        gprof_path = File.join(root, ".garnet", "profiles", "ui-test.gprof")
        no_gpu.write(gprof_path)
        editor.open_profile_session(gprof_path)
        editor.set_mode("profiler")

        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.refresh
        driver = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 860_f32)
        begin
          # 1. Explicit "GPU timing: not available" shown rather than 0.0.
          driver.frame.find(test_id: "profiler-gpu-unavailable").size.should eq(1)
          # Custom ProfilerLane plugin rendered.
          driver.frame.find(test_id: "profiler-lane:audio_voices").size.should eq(1)

          # 2. Frame Strip click selects a single frame; drag selects a range.
          strip_node = driver.frame.accessibility.find! { |node| node.test_id == "profiler-frame-strip" }
          sb = strip_node.bounds
          driver.pointer_click(sb.x + sb.width * 0.25_f32, sb.y + sb.height * 0.5_f32)
          mode.refresh
          driver.refresh
          mode.timeline_frame.should_not be_nil
          mode.selected_range.should be_nil

          # Drag across frame strip from 15% to 75% width -> range selection.
          driver.router.move(sb.x + sb.width * 0.15_f32, sb.y + sb.height * 0.5_f32)
          driver.router.down
          driver.router.move(sb.x + sb.width * 0.75_f32, sb.y + sb.height * 0.5_f32)
          driver.router.up
          mode.refresh
          driver.refresh
          range = mode.selected_range
          range.should_not be_nil
          if sel_range = range
            sel_range[1].should be > sel_range[0]
          end

          # 3. Timeline zoom down to microsecond scale + span selection into inspector.
          10.times do
            driver.click(test_id: "profiler-zoom-in")
            mode.refresh
            driver.refresh
          end
          mode.timeline_canvas.zoom.should be > 50.0
          mode.timeline_canvas.microsecond_scale?.should be_true
          mode.timeline_canvas.zoom_label.should contain("µs")

          driver.click(test_id: "profiler-zoom-fit")
          mode.refresh
          driver.refresh
          mode.timeline_canvas.zoom.should eq(1.0)

          driver.click(test_id: "profiler-span:0:game.ai")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-selected-span").size.should eq(1)
          driver.frame.find(test_id: "profiler-selected-span-stats").size.should eq(1)

          # 4. Switch across all bottom tabs: Memory & GC, Counters, Compare, Budgets, and plugin Network tab.
          driver.click(test_id: "profiler-tab:memory")
          mode.refresh
          driver.refresh
          mode.active_tab.should eq("memory")
          driver.frame.find(test_id: "profiler-memory-chart").size.should eq(1)
          driver.frame.find(test_id: "profiler-resident-texture:astc_4x4").size.should eq(1)

          driver.click(test_id: "profiler-tab:counters")
          mode.refresh
          driver.refresh
          mode.active_tab.should eq("counters")
          driver.frame.find(test_id: "profiler-counter:entities").size.should eq(1)

          driver.click(test_id: "profiler-tab:compare")
          mode.refresh
          driver.refresh
          driver.click(test_id: "profiler-compare-ranges")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-compare-header").size.should eq(1)

          driver.click(test_id: "profiler-tab:budgets")
          mode.refresh
          driver.refresh
          before_budget = editor.active_budget.platform_target("desktop", "frame_ms") || fail "Expected desktop frame_ms budget"
          driver.click(test_id: "profiler-budget-inc:frame_ms")
          mode.refresh
          driver.refresh
          after_budget = editor.active_budget.platform_target("desktop", "frame_ms") || fail "Expected updated frame_ms budget"
          after_budget.should be_close(before_budget + 1.0, 0.01)

          # Undo/Redo on .budget.json through ProfilerMode#history.
          mode.history_state.should eq({true, false})
          mode.history(true).should be_true
          undone_budget = editor.active_budget.platform_target("desktop", "frame_ms") || fail "Expected undone frame_ms budget"
          undone_budget.should be_close(before_budget, 0.01)
          mode.history(false).should be_true
          redone_budget = editor.active_budget.platform_target("desktop", "frame_ms") || fail "Expected redone frame_ms budget"
          redone_budget.should be_close(after_budget, 0.01)

          # Custom ProfilerView plugin tab renders its view.
          driver.click(test_id: "profiler-tab:network")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-plugin-network").size.should eq(1)

          # 5. Export Perfetto JSON via button.
          driver.click(test_id: "profiler-export-perfetto")
          mode.refresh
          driver.refresh
          perfetto = mode.last_perfetto_path || fail "Expected Perfetto export path"
          File.file?(perfetto).should be_true

          # 6. Frame Debugger sub-view: capture & step through draws 1..N.
          driver.click(test_id: "profiler-capture-frame")
          mode.refresh
          driver.refresh
          mode.view_mode.should eq(:frame_debugger)
          mode.frame_debugger_draw.should eq(1)
          driver.frame.find(test_id: "profiler-frame-debugger-canvas").size.should eq(1)
          driver.frame.find(test_id: "profiler-draw-inspector").size.should eq(1)

          driver.click(test_id: "profiler-draw-next")
          mode.refresh
          driver.refresh
          mode.frame_debugger_draw.should eq(2)

          driver.click(test_id: "profiler-draw-first")
          mode.refresh
          driver.refresh
          mode.frame_debugger_draw.should eq(1)
        ensure
          driver.close
        end
      ensure
        editor.close
      end
    end
  end
end
