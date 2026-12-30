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
  it "captures the open recording or the selected timeline span within that recording" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(root), factory)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session)
      begin
        editor.set_mode("profiler")
        mode = editor.plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        path = File.join(root, ".garnet", "profiles", "boat.gprof")
        File.write(File.join(root, "enemies.cr"), <<-CRYSTAL)
          # schedule.add(:update, name: "game.ai") { decoy }
          class Enemies
            def install(world)
              world.schedule.add(:update,
                name: "game.ai") { |w, _| steer(w) }
            end

            private def steer(world)
              avoid_reefs(world)
            end
          end
          CRYSTAL
        ProfilerWorkbenchFixture.sample_session.write(path)
        mode.open_session(path).should be_true
        sources = mode.attachment_sources
        file = sources.find!(&.kind.file?).capture
        file.files.should eq([path])
        file.text.should contain("game.ai")
        selection = sources.find!(&.kind.selection?)
        expect_raises(ArgumentError, /Select/) { selection.capture }
        mode.select_frame(6)
        mode.refresh
        item = Garnet::Editor::Profiler::TimelineSelection.new(:system, "cpu", "Main", "game.ai", "update", 0.2, 18.0, stack: ["tick"])
        mode.select_timeline_item(item)
        span = JSON.parse(selection.capture.text)
        span["profile"].should eq(".garnet/profiles/boat.gprof")
        span["frame"].should eq(6)
        span["span"]["name"].should eq("game.ai")
        span["span"]["lane_id"].should eq("cpu")
        span["span"]["start_ms"].should eq(0.2)
        span["span"]["milliseconds"].should eq(18.0)
        span["span"]["stack"][0].should eq("tick")
        span["recording_ms"]["p50"].should eq(1.5)
        span["recording_ms"]["max"].should eq(18.0)
        source = span["source"]
        source["status"].should eq("matched")
        site = source["matches"][0]
        site["origin"].should eq("project")
        site["path"].should eq("enemies.cr")
        site["line"].should eq(4)
        site["symbol"].should eq("Enemies#install")
        site["code"].as_s.should contain("steer(w)")
        implementation = source["implementations"][0]
        implementation["symbol"].should eq("Enemies#steer")
        implementation["line"].should eq(8)
        implementation["code"].as_s.should contain("avoid_reefs(world)")
        player = editor.profile_span_source_json("render.shadow", lane_id: "128")
        player["frame"].should eq(6)
        player["span"]["milliseconds"].should eq(0.6)
        player["timing"]["pass"]["index"].should eq(0)
        player["timing"]["pass"]["gpu_ms"].should eq(1.2)
        player["source"]["backend"].should eq("metal")
        player["recording_ms"]["count"].should eq(12)
        mode.select_gpu_pass(0)
        gpu_payload = JSON.parse(selection.capture.text)
        gpu_payload["recording_ms"]["p50"].should eq(1.2)
        gpu = gpu_payload["span"]
        gpu["name"].should eq("shadow")
        gpu["lane_id"].should eq("gpu")
        gpu_reference = selection.capture.target || fail("Missing GPU pass link")
        mode.close_session
        mode.detail_scroll_position.offset = 200_f32
        editor.set_mode("scenes")
        editor.reveal_reference(gpu_reference).should be_true
        mode.selected_gpu_pass_index.should eq(0)
        mode.detail_scroll_position.offset.should eq(0_f32)
        timeline = editor.frame(1200_f32, 600_f32).find(test_id: "profiler-timeline-canvas").first
        scroll = timeline.parent || fail("Timeline not mounted")
        scroll[Garnet::UI::Scroll].position.offset.should be > 0
        JSON.parse(selection.capture.text)["frame"].should eq(6)
        mode.select_range({3_u32, 5_u32})
        mode.refresh
        mode.select_gpu_pass(0)
        range_reference = selection.capture.target || fail("Missing range link")
        mode.select_frame(7)
        editor.reveal_reference(range_reference).should be_true
        mode.selected_range.should eq({3_u32, 5_u32})
        JSON.parse(selection.capture.text)["span"]["averaged_over_frames"].should eq(3)
        mode.select_frame(6)
        mode.refresh
        mode.select_timeline_item(item)
        JSON.parse(selection.capture.text)["span"]["name"].should eq("game.ai")
        mode.select_frame(7)
        expect_raises(ArgumentError, /Select/) { selection.capture }
        mode.select_timeline_item(item)
        editor.open_profile_session(path)
        expect_raises(ArgumentError, /Select/) { selection.capture }
        mode.close_session
        expect_raises(ArgumentError, /profile/) { sources.find!(&.kind.file?).capture }
      ensure
        editor.close
      end
    end
  end

  it "pairs a CPU render bar with the same pass occurrence and marks its position as synthesized" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(root), factory)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font,
        session.active.path, project_session: session)
      begin
        editor.live_profiler.record
        editor.live_profiler.record_frame(interval_ms: 16.0, passes: [
          Garnet::Graphics::RenderPassDump.new("depth", 128, 128, 1, "rgba8", 20, 32, 700_i64, 0.0, 0.6),
          Garnet::Graphics::RenderPassDump.new("shadow", 128, 128, 1, "rgba8", 10, 14, 800_i64, 1.0, 0.3),
          Garnet::Graphics::RenderPassDump.new("shadow", 128, 128, 1, "rgba8", 13, 19, 900_i64, 1.0, 0.4),
        ])
        payload = editor.profile_span_source_json("render.shadow", 0, "128", 1.0)
        payload["timing"]["estimated"].as_bool.should be_true
        pass = payload["timing"]["pass"]
        pass["index"].should eq(2)
        pass["cpu_ms"].should eq(1.0)
        pass["gpu_ms"].should eq(0.4)
        pass["draws"].should eq(13)
        pass["triangles"].should eq(900)
        payload["recording_ms"]["count"].should eq(2)
        payload["recording_ms"]["p50"].should eq(1.0)
        editor.profile_span_source_json("shadow", 0, "gpu", pass_index: 1)["span"]["milliseconds"].should eq(0.3)
      ensure
        editor.close
      end
    end
  end

  it "keeps the exact occurrence, its lane, allocation and enclosing timings when names repeat" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(root), factory)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font,
        session.active.path, project_session: session)
      begin
        recorder = Garnet::Editor::Profiler::LiveProfileRecorder.new
        recorder.record_frame(interval_ms: 16.0, spans: [
          Garnet::Editor::Profiler::SpanInput.new("ocean", "update", 0.0, 6.0),
          Garnet::Editor::Profiler::SpanInput.new("foam", "user", 1.0, 1.0),
          Garnet::Editor::Profiler::SpanInput.new("foam", "user", 3.0, 2.0, allocated_bytes: 2048_i64),
          Garnet::Editor::Profiler::SpanInput.new("nearby", "user", 3.2, 0.7),
          Garnet::Editor::Profiler::SpanInput.new("other worker", "user", 3.4, 0.1, lane: 1_u8),
        ])
        path = File.join(root, "ocean.gprof")
        recorder.to_session.write(path)
        editor.set_mode("profiler")
        mode = editor.plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.open_session(path).should be_true
        mode.select_frame(0)
        mode.refresh
        mode.select_timeline_item(Garnet::Editor::Profiler::TimelineSelection.new(:cpu, "0", "World", "foam", "user", 3.0, 2.0))
        selection = mode.attachment_sources.find!(&.kind.selection?).capture
        snapshot = editor.mode_snapshot
        snapshot["recording"].as_s.should eq("ocean.gprof")
        snapshot["selection"]["target"].as_s.should eq(selection.target)
        snapshot["selection"]["text"].as_s.should eq(selection.text)
        data = JSON.parse(selection.text)
        data["timing"]["allocated_kb"].should eq(2.0)
        data["timing"]["enclosing"][0]["name"].should eq("ocean")
        data["timing"]["contained"].as_a.map(&.["name"].as_s).should eq(["nearby"])
        data["source"]["status"].should eq("unresolved")
        expect_raises(ArgumentError, /Multiple/) { editor.profile_span_source_json("foam") }
        item = editor.profile_span_source_json("foam", 0, "0", 3.0)
        item["span"]["milliseconds"].should eq(2.0)
        item["timing"].should eq(data["timing"])
        mode.close_session
        editor.set_mode("scenes")
        editor.reveal_reference("garnet://profiler/ocean.gprof/0/0/foam").should be_false
        editor.reveal_reference("garnet://profiler/..%2Focean.gprof").should be_false
        editor.profile_session.should be_nil
        editor.mode.should eq("scenes")
        editor.reveal_reference(selection.target || fail("Missing attachment target")).should be_true
        editor.mode.should eq("profiler")
        mode.refresh
        restored = mode.selected_timeline_item || fail("Missing restored selection")
        restored.start_ms.should eq(3.0)
        restored.name.should eq("foam")
        data = JSON.parse(mode.attachment_sources.find!(&.kind.selection?).capture.text)
        url = editor.start_mcp
        current = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_span_source", {} of String => JSON::Any)
        current["structuredContent"].should eq(data)
        editor.open_profile_session(path)
        stale = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_span_source", {} of String => JSON::Any)
        stale["isError"].as_bool.should be_true
      ensure
        editor.close
      end
    end
  end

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

        File.write(File.join(root, "captain.cr"), %(world.schedule.add(:update, name: "game.ai") { |w, _| steer(w) }))
        mapped = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_span_source", {
          "name" => JSON::Any.new("game.ai"), "frame" => JSON::Any.new(6_i64),
        })["structuredContent"]
        mapped["frame"].should eq(6)
        mapped["span"]["milliseconds"].should eq(18.0)
        mapped["span"]["lane_id"].should eq("0")
        mapped["source"]["matches"][0]["path"].should eq("captain.cr")
        mapped["source"]["matches"][0]["code"].as_s.should contain("steer(w)")
        # Paths and labels absent from the session are not source lookup capabilities.
        missing = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_span_source", {
          "name" => JSON::Any.new("not.a.real.span"), "frame" => JSON::Any.new(6_i64),
        })
        missing["isError"].as_bool.should be_true
        pass = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_span_source", {
          "name" => JSON::Any.new("scene"), "lane_id" => JSON::Any.new("gpu"),
        })["structuredContent"]
        pass["span"]["pass_index"].should eq(1)
        pass["span"]["triangles"].should eq(92000)
        pass["source"]["note"].as_s.should contain("GPU")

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

  it "drives the focused frame strip, flamegraph zoom, bottleneck stack selection, and session picker via UI::TestDriver" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        recorded = ProfilerWorkbenchFixture.sample_session(include_gpu: false)
        gprof_path = File.join(root, ".garnet", "profiles", "ui-test.gprof")
        recorded.write(gprof_path)
        editor.open_profile_session(gprof_path)
        editor.set_mode("profiler")

        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.refresh
        driver = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 860_f32)
        begin
          # 1. Opens in DevTools Bottom-Up view with unified collapsible tracks (Frames, CPU contexts, GPU).
          mode.active_frame_index(editor.active_profile_session).should eq(6_u32)
          mode.active_tab.should eq(Garnet::Editor::ProfilerMode::ViewTab::BottomUp)
          driver.frame.find(test_id: "profiler-source-badge").size.should eq(0)
          driver.frame.find(test_id: "profiler-gc-badge").size.should eq(1)
          mode.timeline_canvas.lanes.any? { |lane| lane.id == "audio_voices" }.should be_true
          mode.timeline_canvas.lanes.any? { |lane| lane.label == "World" }.should be_true
          mode.timeline_canvas.lanes.any? { |lane| lane.label == "Render (CPU)" }.should be_true
          mode.timeline_canvas.lanes.any? { |lane| lane.kind == :frames }.should be_true
          mode.timeline_canvas.lanes.any? { |lane| lane.kind == :gpu }.should be_true
          # No synthetic phase summary bar in the unified timeline.
          mode.timeline_canvas.lanes.any? { |lane| lane.id == "phases" }.should be_false
          driver.frame.find(test_id: "profiler-bottom-up-panel").size.should eq(1)
          driver.frame.find(test_id: "profiler-tab-summary").size.should eq(1)
          driver.frame.find(test_id: "profiler-tab-bottom-up").size.should eq(1)
          driver.frame.find(test_id: "profiler-tab-cpu").size.should eq(1)
          driver.frame.find(test_id: "profiler-tab-gpu").size.should eq(0)
          driver.frame.find(test_id: "profiler-tab-events").size.should eq(1)
          # Hitch frames are detected directly on the Frame Strip timeline.
          mode.frame_strip.hitch?(30.0).should be_true
          mode.frame_strip.hitch?(12.0).should be_false

          # Selecting the GPU execution context translates GPU passes into flat Bottom-Up & Call Tree rows.
          mode.select_lane("gpu")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-bottom-up-panel").size.should eq(1)
          driver.frame.find(test_id: "profiler-bu-row:bu:scene").size.should eq(1)
          mode.select_lane(nil)
          mode.refresh
          driver.refresh

          driver.click(test_id: "profiler-tab-cpu")
          mode.refresh
          driver.refresh
          mode.active_tab.should eq(Garnet::Editor::ProfilerMode::ViewTab::CallTree)
          driver.frame.find(test_id: "profiler-cpu-panel").size.should eq(1)

          # Hovering over a CPU timeline span displays the mouse-following popover.
          timeline_node = driver.frame.accessibility.find! { |node| node.test_id == "profiler-timeline-canvas" }
          tb = timeline_node.bounds
          first_hit = mode.timeline_canvas.hit_boxes.find! { |box| box.selection.name == "game.ai" }
          driver.router.move(tb.x + first_hit.x + first_hit.width * 0.5_f32, tb.y + first_hit.y + first_hit.height * 0.5_f32)
          mode.refresh
          driver.refresh
          hover_title = driver.frame.accessibility.find! { |node| node.test_id == "profiler-hover-title" }
          hover_title.label.should eq("game.ai")
          # Moving pointer off the canvas hides the popover.
          driver.router.move(2_f32, 2_f32)
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-hover-title").size.should eq(0)

          # 2. Jumping to Slowest narrows to frame 6; clicking game.ai selects it on the CPU timeline,
          #    and clicking the same row again unselects it (no selected/clear bar).
          driver.click(test_id: "profiler-jump-slowest")
          mode.refresh
          driver.refresh
          game_ai_row = driver.frame.accessibility.find! { |node| node.test_id.try(&.ends_with?("/node:game.ai")) }
          game_ai_row.label.should eq("game.ai")
          driver.click(test_id: game_ai_row.test_id.to_s)
          mode.refresh
          driver.refresh
          mode.selected_timeline_item.try(&.name).should eq("game.ai")
          mode.timeline_canvas.selected.try(&.name).should eq("game.ai")
          driver.frame.find(test_id: "profiler-selected-span").size.should eq(0)
          driver.frame.find(test_id: "profiler-clear-selection").size.should eq(0)

          # Clicking the already-selected row again unselects it.
          driver.click(test_id: game_ai_row.test_id.to_s)
          mode.refresh
          driver.refresh
          mode.selected_timeline_item.should be_nil
          mode.timeline_canvas.selected.should be_nil

          # 3. Frame Strip click selects a single frame; drag zooms directly to that range;
          # scrolling all the way back out restores the full session (no Full Profile button needed).
          strip_node = driver.frame.accessibility.find! { |node| node.test_id == "profiler-frame-strip" }
          sb = strip_node.bounds
          driver.pointer_click(sb.x + 30_f32, sb.y + sb.height * 0.5_f32)
          mode.refresh
          driver.refresh
          mode.timeline_frame.should_not be_nil
          mode.selected_range.should be_nil

          driver.router.move(sb.x + 20_f32, sb.y + sb.height * 0.5_f32)
          driver.router.down
          driver.router.move(sb.x + 140_f32, sb.y + sb.height * 0.5_f32)
          driver.router.up
          mode.refresh
          driver.refresh
          range = mode.selected_range
          range.should_not be_nil
          if sel_range = range
            sel_range[1].should be > sel_range[0]
          end
          mode.frame_strip.zoom.should be > 1.0
          driver.frame.find(test_id: "profiler-clear-range").size.should eq(0)

          # Mouse-anchored wheel zoom out all the way clears selection & restores 1.0x full session view.
          12.times do
            driver.router.wheel(sb.x + 80_f32, sb.y + sb.height * 0.5_f32, 120_f32)
            mode.refresh
            driver.refresh
          end
          mode.frame_strip.zoom.should eq(1.0)
          mode.selected_range.should be_nil
          mode.timeline_frame.should be_nil

          # 4. Flamegraph zoom down to microsecond scale and fit back to 1.0x.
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

          # 5. Session controls live in the Snapshots sidebar, not the content area toolbar,
          #    and the Export Perfetto download icon button exports a trace.
          driver.frame.find(test_id: "profiler-open-session").size.should eq(0)
          driver.frame.find(test_id: "profiler-record-player").size.should eq(0)
          driver.frame.find(test_id: "profiler-pull-device").size.should eq(0)
          driver.frame.find(test_id: "profiler-close-session").size.should eq(0)
          driver.frame.find(test_id: "profiler-snapshot:ui-test.gprof").size.should eq(1)
          driver.click(test_id: "profiler-export-perfetto")
          mode.refresh
          driver.refresh
          perfetto = mode.last_perfetto_path || fail "Expected Perfetto export path"
          File.file?(perfetto).should be_true
        ensure
          driver.close
        end
      ensure
        editor.close
      end
    end
  end

  it "never auto-profiles idle editor frames and only records opt-in Preview runs while playing" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        profiler = Garnet::Graphics::FrameProfiler.new("gl", dump_path: nil)
        editor.frame_profiler = profiler

        gpu = Garnet::Graphics::GPUTimings.new
        editor.gpu_timings = gpu
        # In Scenes mode with recording paused, FrameProfiler stays off (zero overhead).
        editor.mode.should eq("scenes")
        editor.live_profiler.recording?.should be_false
        editor.frame(1200_f32, 800_f32)
        profiler.enabled?.should be_false
        gpu.enabled?.should be_false
        editor.live_profiler.empty?.should be_true

        # Opening Profiler even when a previous .gprof dump exists on disk does NOT
        # auto-load that dump or auto-record the editor itself.
        stale_dump = File.join(root, ".garnet", "profiles", "previous-capture.gprof")
        ProfilerWorkbenchFixture.sample_session(include_gpu: false).write(stale_dump)
        editor.set_mode("profiler")
        editor.profile_session.should be_nil
        editor.live_profiler.recording?.should be_false
        editor.frame(1200_f32, 800_f32)
        profiler.enabled?.should be_false
        gpu.enabled?.should be_false
        editor.live_profiler.empty?.should be_true

        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.refresh
        driver = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 860_f32)
        begin
          driver.frame.find(test_id: "profiler-empty-state").size.should eq(1)
        ensure
          driver.close
        end

        # Explicitly arming Capture Preview still ignores idle editor frames while Preview is stopped.
        editor.live_profiler.record
        editor.set_mode("scenes")
        2.times do
          profiler.begin_frame
          profiler.record_pass(Garnet::Graphics::RenderPassDump.new("editor.ui", 1280, 720, 1, "rgba8", 8, 8, 120_i64, 0.8, nil))
          profiler.end_frame(nil)
          editor.frame(1200_f32, 800_f32, {1_f32, 1_f32}, 16.milliseconds)
        end
        editor.live_profiler.empty?.should be_true

        # Starting Preview records real Schedule#each_frame_timing spans and game render passes (excluding editor.ui).
        editor.play
        if world = editor.viewport.game.try(&.root.world)
          world.schedule.add(:update, name: "spec.ai_tick") do |_w, _dt|
            acc = 0
            500.times { |step| acc &+= step }
            acc
          end
        end
        2.times do
          profiler.begin_frame
          profiler.record_pass(Garnet::Graphics::RenderPassDump.new("scene.opaque", 1280, 720, 1, "rgba16f", 14, 20, 4200_i64, 1.4, nil))
          profiler.record_pass(Garnet::Graphics::RenderPassDump.new("editor.ui", 1280, 720, 1, "rgba8", 8, 8, 120_i64, 0.5, nil))
          profiler.end_frame(nil)
          editor.frame(1200_f32, 800_f32, {1_f32, 1_f32}, 16.milliseconds)
        end
        gpu.enabled?.should be_true
        recorded = editor.active_profile_session || fail "Expected Preview recorded session"
        recorded.names.should contain("spec.ai_tick")
        recorded.names.should contain("scene.opaque")
        recorded.names.should_not contain("editor.ui")

        # Stopping Preview capture turns FrameProfiler back off.
        editor.live_profiler.pause
        editor.frame(1200_f32, 800_f32)
        profiler.enabled?.should be_false
        gpu.enabled?.should be_false
      ensure
        editor.close
      end
    end
  end

  it "exposes compare_profile_sessions and export_profile_trace over MCP" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      base_path = File.join(root, ".garnet", "profiles", "base.gprof")
      curr_path = File.join(root, ".garnet", "profiles", "curr.gprof")
      ProfilerWorkbenchFixture.sample_session(frame_count: 20, slow_multiplier: 1.0).write(base_path)
      ProfilerWorkbenchFixture.sample_session(frame_count: 20, slow_multiplier: 1.5).write(curr_path)

      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        url = editor.start_mcp
        cmp = ProfilerWorkbenchFixture.call_mcp(editor, url, "compare_profile_sessions", {
          "baseline_path" => JSON::Any.new(base_path),
          "current_path"  => JSON::Any.new(curr_path),
        })["structuredContent"]
        cmp["frame_ms"]["p95_delta"].as_f.should be > 0.0

        trace_out = File.join(root, ".garnet", "mcp-trace.perfetto.json")
        editor.open_profile_session(curr_path)
        exported = ProfilerWorkbenchFixture.call_mcp(editor, url, "export_profile_trace", {
          "path" => JSON::Any.new(trace_out),
        })["structuredContent"]
        exported["path"].as_s.should eq(trace_out)
        File.file?(trace_out).should be_true
        JSON.parse(File.read(trace_out))["traceEvents"].as_a.empty?.should be_false
      ensure
        editor.close
      end
    end
  end

  it "surfaces GPU-bound verdict, GPU trend overlay, hardware overdraw, and shader breakdown" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        buckets = [
          Garnet::Graphics::MaterialBucket.new("pbr.standard", 32, 80, 96_000_i64),
          Garnet::Graphics::MaterialBucket.new("pbr.depth_read", 2, 2, 12_000_i64),
        ]
        # 1280 * 720 * 1 = 921,600 pixels; 2,304,000 samples = 2.5x overdraw
        scene_pass = Garnet::Graphics::RenderPassDump.new(
          "scene.opaque", 1280, 720, 1, "rgba16f", 34, 82, 108_000_i64, 2.1, 14.8,
          vertex_gpu_milliseconds: 3.2, fragment_gpu_milliseconds: 11.4,
          samples_passed: 2_304_000_i64, primitives_generated: 108_000_i64,
          materials: buckets,
        )
        scene_pass.overdraw.should eq(2.5)

        editor.live_profiler.record
        editor.live_profiler.record_frame(
          interval_ms: 19.2,
          work_ms: 4.1,
          spans: [Garnet::Editor::Profiler::SpanInput.new("game.update", "update", 0.0, 2.0, 1, 0_u8)],
          passes: [scene_pass],
        )

        editor.set_mode("profiler")
        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.refresh
        driver = Garnet::UI::TestDriver.new(editor.view.entity, 1280_f32, 860_f32)
        begin
          verdict = driver.frame.accessibility.find! { |node| node.test_id == "profiler-bottleneck-verdict" }
          verdict.label.should eq("GPU-bound")
          mode.frame_strip.gpu_ms_by_frame[0_u32].should be_close(14.8, 0.01)

          # GPU execution context appears directly on the unified timeline and translates passes into Bottom-Up / Call Tree / Summary.
          mode.timeline_canvas.lanes.any? { |lane| lane.kind == :gpu }.should be_true
          mode.timeline_canvas.gpu_passes.size.should eq(1)
          mode.timeline_canvas.gpu_passes[0].name.should eq("scene.opaque")

          # Hovering the GPU pass on the unified timeline displays the rich GPU hover popover.
          timeline_node = driver.frame.accessibility.find! { |node| node.test_id == "profiler-timeline-canvas" }
          tb = timeline_node.bounds
          gpu_hit = mode.timeline_canvas.hit_boxes.find! { |box| box.selection.kind == :gpu && box.selection.name == "scene.opaque" }
          driver.router.move(tb.x + gpu_hit.x + gpu_hit.width * 0.5_f32, tb.y + gpu_hit.y + gpu_hit.height * 0.5_f32)
          mode.refresh
          driver.refresh
          gpu_hover = driver.frame.accessibility.find! { |node| node.test_id == "profiler-hover-title" }
          gpu_hover.label.should eq("GPU #1 scene.opaque")

          # Selecting the GPU execution context translates passes into flat Bottom-Up & Call Tree rows
          # with extra Geometry & CPU submit columns; clicking the pass reveals overdraw, stage split,
          # and shader/material buckets in Summary.
          driver.frame.find(test_id: "profiler-col-geometry").size.should eq(0)
          driver.frame.find(test_id: "profiler-col-cpu-submit").size.should eq(0)
          mode.select_lane("gpu")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-col-geometry").size.should eq(1)
          driver.frame.find(test_id: "profiler-col-cpu-submit").size.should eq(1)
          driver.frame.find(test_id: "profiler-bu-row:bu:scene.opaque").size.should eq(1)
          driver.click(test_id: "profiler-tab-cpu")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-col-geometry").size.should eq(1)
          driver.frame.find(test_id: "profiler-col-cpu-submit").size.should eq(1)
          driver.frame.find(test_id: "profiler-ct-row:ct/node:scene.opaque").size.should eq(1)

          mode.inspect_gpu_pass(0)
          mode.refresh
          driver.refresh
          selected = driver.frame.accessibility.find! { |node| node.test_id == "profiler-selected-gpu-pass" }
          selected.label.try(&.includes?("2.5x overdraw")).should be_true
          selected.label.try(&.includes?("vtx 3.2 ms / frag 11.4 ms")).should be_true
          driver.frame.find(test_id: "profiler-material:pbr.standard").size.should eq(1)
          driver.frame.find(test_id: "profiler-material:pbr.depth_read").size.should eq(1)
        ensure
          driver.close
        end
      ensure
        editor.close
      end
    end
  end

  it "stacks nested Profile.measure spans in the flamegraph and expands caller stack trees in CPU view" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        editor.live_profiler.record
        editor.live_profiler.record_frame(
          interval_ms: 14.0,
          work_ms: 10.5,
          spans: [
            Garnet::Editor::Profiler::SpanInput.new("game.ai", "update", 0.0, 10.0, 1, 0_u8),
            Garnet::Editor::Profiler::SpanInput.new(
              "raycast", "user", 1.0, 4.4, 1, 0_u8,
              ["EnemyAISystem#chase (ai.cr:88)", "SquadCoordinator#tick (squad.cr:41)"]
            ),
            Garnet::Editor::Profiler::SpanInput.new(
              "raycast", "user", 6.0, 2.2, 1, 0_u8,
              ["PatrolSystem#advance (patrol.cr:29)"]
            ),
          ],
        )

        editor.set_mode("profiler")
        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.select_tab(Garnet::Editor::ProfilerMode::ViewTab::CallTree)
        mode.refresh
        driver = Garnet::UI::TestDriver.new(editor.view.entity, 1280_f32, 860_f32)
        begin
          # Nested Profile.measure spans stack beneath their phase & system inside World execution context.
          world_lane = mode.timeline_canvas.lanes.find! { |lane| lane.id == "0" }
          world_lane.max_depth.should be >= 3
          world_lane.spans.any? { |span| span.name == "raycast" && span.depth == 2 }.should be_true

          # Call Tree defaults to TotalTime sort and walks top-down:
          # Update -> game.ai -> SquadCoordinator#tick -> EnemyAISystem#chase -> raycast.
          mode.activity_sort.should eq(Garnet::Editor::Profiler::ActivitySort::TotalTime)
          update_id = "ct/node:Update"
          game_ai_id = "#{update_id}/node:game.ai"
          squad_id = "#{game_ai_id}/node:SquadCoordinator#tick (squad.cr:41)"
          chase_id = "#{squad_id}/node:EnemyAISystem#chase (ai.cr:88)"
          patrol_id = "#{game_ai_id}/node:PatrolSystem#advance (patrol.cr:29)"
          driver.frame.find(test_id: "profiler-ct-row:#{update_id}").size.should eq(1)
          driver.frame.find(test_id: "profiler-ct-row:#{game_ai_id}").size.should eq(1)
          driver.click(test_id: "profiler-ct-toggle:#{game_ai_id}")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-ct-row:#{squad_id}").size.should eq(1)
          driver.frame.find(test_id: "profiler-ct-row:#{patrol_id}").size.should eq(1)
          driver.click(test_id: "profiler-ct-toggle:#{squad_id}")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-ct-row:#{chase_id}").size.should eq(1)
          driver.click(test_id: "profiler-ct-toggle:#{chase_id}")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-ct-row:#{chase_id}/node:raycast").size.should eq(1)

          # Verify exact subtree totals (zero double-counting) and true inverse in Bottom-Up.
          ct_rows = Garnet::Editor::Profiler::ActivityAnalyzer.build_call_tree([world_lane], 10.5)
          ct_rows.first.label.should eq("Update")
          ct_rows.first.self_ms.should be_close(0.0, 1e-4)
          ct_rows.first.total_ms.should be_close(10.0, 1e-4)
          ct_rows.first.children.first.label.should eq("game.ai")
          ct_rows.first.children.first.self_ms.should be_close(3.4, 1e-4)
          ct_rows.first.children.first.total_ms.should be_close(10.0, 1e-4)

          bu_rows = Garnet::Editor::Profiler::ActivityAnalyzer.build_bottom_up([world_lane], 10.5)
          bu_rows.first.label.should eq("raycast")
          bu_rows.first.self_ms.should be_close(6.6, 1e-4)
          bu_rows.first.children.map(&.label).should eq(["EnemyAISystem#chase (ai.cr:88)", "PatrolSystem#advance (patrol.cr:29)"])
          bu_rows.first.children.first.children.first.label.should eq("SquadCoordinator#tick (squad.cr:41)")
          bu_rows.first.children.first.children.first.children.first.label.should eq("game.ai")
          bu_rows.first.children.first.children.first.children.first.children.first.label.should eq("Update")

          # Switching to Bottom-Up uses independent SelfTime sort and shows inverted caller tree.
          driver.click(test_id: "profiler-tab-bottom-up")
          mode.refresh
          driver.refresh
          mode.activity_sort.should eq(Garnet::Editor::Profiler::ActivitySort::SelfTime)
          driver.frame.find(test_id: "profiler-bu-row:bu:raycast").size.should eq(1)
          driver.click(test_id: "profiler-bu-toggle:bu:raycast")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-bu-row:bu:raycast/<EnemyAISystem#chase (ai.cr:88)").size.should eq(1)
          driver.frame.find(test_id: "profiler-bu-row:bu:raycast/<PatrolSystem#advance (patrol.cr:29)").size.should eq(1)
        ensure
          driver.close
        end
      ensure
        editor.close
      end
    end
  end

  it "switches the Scene Preview split button to Preview with Profile and opens Profiler automatically on stop" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        profiler = Garnet::Graphics::FrameProfiler.new("gl", dump_path: nil)
        editor.frame_profiler = profiler

        # Profiler toolbar no longer carries a Capture Preview toggle.
        editor.set_mode("profiler")
        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.select_tab(Garnet::Editor::ProfilerMode::ViewTab::CallTree)
        mode.refresh
        p_driver = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 860_f32)
        begin
          p_driver.frame.find(test_id: "profiler-record-toggle").size.should eq(0)
        ensure
          p_driver.close
        end

        # Back in Scenes, the split button switches to Preview with Profile and launches a profiled preview.
        editor.set_mode("scenes")
        editor.preview_with_profile?.should be_false
        editor.select_preview_action(true)
        editor.preview_with_profile?.should be_true

        driver = Garnet::UI::TestDriver.new(editor.view.entity, 1280_f32, 860_f32)
        begin
          play_btn = driver.frame.accessibility.find! { |node| node.test_id == "play" }
          play_btn.label.should eq("Preview + Profile")
          driver.frame.find(test_id: "preview-mode-menu").size.should eq(1)

          driver.click(test_id: "play")
          editor.frame(1280_f32, 860_f32, {1_f32, 1_f32}, 16.milliseconds)
          editor.live_profiler.recording?.should be_true
          editor.viewport.game.should_not be_nil

          2.times do
            profiler.vram_bytes = 64_i64 * 1024 * 1024
            profiler.begin_frame
            profiler.record_pass(Garnet::Graphics::RenderPassDump.new("scene.opaque", 1280, 720, 1, "rgba16f", 10, 12, 2400_i64, 1.2, 4.5))
            profiler.end_frame(nil)
            editor.frame(1280_f32, 860_f32, {1_f32, 1_f32}, 16.milliseconds)
          end

          # Stopping the profiled preview pauses recording and jumps automatically to the Profiler tab.
          editor.stop
          editor.live_profiler.recording?.should be_false
          profiler.enabled?.should be_false
          editor.mode.should eq("profiler")
          captured = editor.active_profile_session || fail "Expected profiled preview session"
          captured.frames.size.should be >= 2
          captured.names.should contain("scene.opaque")
          captured.names.should contain("vram_bytes")

          mode.refresh
          v_driver = Garnet::UI::TestDriver.new(mode.view, 1280_f32, 860_f32)
          begin
            res = v_driver.frame.accessibility.find! { |node| node.test_id == "profiler-frame-resources" }
            res.label.try(&.includes?("VRAM 64.0 MB")).should be_true
          ensure
            v_driver.close
          end
        ensure
          driver.close
        end
      ensure
        editor.close
      end
    end
  end

  it "explores frames, CPU call trees, GPU passes, VRAM, timelines, hitches, and Preview capture over MCP" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        profiler = Garnet::Graphics::FrameProfiler.new("metal", dump_path: nil)
        editor.frame_profiler = profiler
        url = editor.start_mcp

        # start_preview(profile: true) starts Preview with live profiling; stop_preview switches to Profiler.
        started = ProfilerWorkbenchFixture.call_mcp(editor, url, "start_preview", {
          "profile" => JSON::Any.new(true),
        })["structuredContent"]
        started["running"].as_bool.should be_true
        started["profiling"].as_bool.should be_true

        profiler.vram_bytes = 96_i64 * 1024 * 1024
        profiler.begin_frame
        profiler.record_pass(Garnet::Graphics::RenderPassDump.new("scene.opaque", 1280, 720, 1, "rgba16f", 10, 12, 2400_i64, 1.2, 4.5))
        profiler.end_frame(nil)
        editor.frame(1280_f32, 860_f32, {1_f32, 1_f32}, 16.milliseconds)

        stopped = ProfilerWorkbenchFixture.call_mcp(editor, url, "stop_preview")["structuredContent"]
        stopped["running"].as_bool.should be_false
        stopped["mode"].as_s.should eq("profiler")
        stopped["captured_frames"].as_i.should be >= 1

        # Seed a rich live session with nested stacks, GPU overdraw/materials, VRAM, and a hitch frame.
        editor.live_profiler.clear
        editor.live_profiler.record
        buckets = [Garnet::Graphics::MaterialBucket.new("pbr.standard", 16, 40, 48_000_i64)]
        fast_pass = Garnet::Graphics::RenderPassDump.new("scene.opaque", 1280, 720, 1, "rgba16f", 16, 40, 48_000_i64, 1.1, 4.2,
          vertex_gpu_milliseconds: 1.0, fragment_gpu_milliseconds: 3.1, samples_passed: 1_843_200_i64, materials: buckets)
        slow_pass = Garnet::Graphics::RenderPassDump.new("scene.opaque", 1280, 720, 1, "rgba16f", 48, 120, 180_000_i64, 2.4, 22.5,
          vertex_gpu_milliseconds: 4.5, fragment_gpu_milliseconds: 17.8, samples_passed: 3_686_400_i64, materials: buckets)
        editor.live_profiler.record_frame(
          interval_ms: 12.0, work_ms: 4.0,
          spans: [Garnet::Editor::Profiler::SpanInput.new("game.ai", "update", 0.0, 2.0, 1, 0_u8)],
          passes: [fast_pass], counters: [{"vram_bytes", (80_i64 * 1024 * 1024).to_f64}],
        )
        editor.live_profiler.record_frame(
          interval_ms: 44.0, work_ms: 14.0,
          spans: [
            Garnet::Editor::Profiler::SpanInput.new("game.ai", "update", 0.0, 11.0, 1, 0_u8),
            Garnet::Editor::Profiler::SpanInput.new("raycast", "user", 1.0, 6.5, 1, 0_u8,
              ["EnemyAISystem#chase (ai.cr:88)", "SquadCoordinator#tick (squad.cr:41)"]),
          ],
          passes: [slow_pass], counters: [{"vram_bytes", (128_i64 * 1024 * 1024).to_f64}],
        )
        editor.live_profiler.pause

        # Enriched get_profile_summary includes VRAM, CPU contexts, GPU summary, and stacks count.
        summary = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_summary")["structuredContent"]
        summary["vram_mb"]["peak"].as_f.should be_close(128.0, 0.1)
        summary["cpu_contexts"].as_a.any? { |ctx| ctx["context"] == "World" }.should be_true
        summary["gpu_summary"]["peak_gpu_ms"].as_f.should be_close(22.5, 0.1)
        summary["stacks_captured"].as_i.should be >= 1

        # get_profile_frames sorts by interval or gpu and reports breakdown + VRAM.
        frames = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_frames", {
          "sort_by" => JSON::Any.new("gpu"),
          "limit"   => JSON::Any.new(5_i64),
        })["structuredContent"]
        frames["total_frames"].as_i.should eq(2)
        frames["frames"][0]["index"].as_i.should eq(1)
        frames["frames"][0]["gpu_ms"].as_f.should be_close(22.5, 0.1)
        frames["frames"][0]["vram_mb"].as_f.should be_close(128.0, 0.1)
        frames["frames"][0]["unaccounted_ms"].as_f.should be > 0.0

        # get_profile_call_tree returns hierarchical CPU + caller stack nodes.
        tree = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_call_tree", {
          "frame" => JSON::Any.new(1_i64),
        })["structuredContent"]
        tree["scope"].as_s.should eq("frame:1")
        tree.to_json.should contain("EnemyAISystem#chase")
        tree.to_json.should contain("SquadCoordinator#tick")

        # get_profile_gpu returns pass queue, target, stage split, overdraw, materials, and VRAM.
        gpu = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_gpu", {
          "frame" => JSON::Any.new(1_i64),
        })["structuredContent"]
        gpu["total_gpu_ms"].as_f.should be_close(22.5, 0.1)
        gpu["vram_mb"].as_f.should be_close(128.0, 0.1)
        pass0 = gpu["passes"][0]
        pass0["name"].as_s.should eq("scene.opaque")
        pass0["overdraw"].as_f.should be_close(4.0, 0.01)
        pass0["fragment_gpu_ms"].as_f.should be_close(17.8, 0.01)
        pass0["materials"][0]["name"].as_s.should eq("pbr.standard")

        # Enriched get_profile_timeline includes timing_breakdown, memory, jobs, and rich gpu_passes.
        timeline = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_timeline", {
          "frame" => JSON::Any.new(1_i64),
        })["structuredContent"]
        timeline["timing_breakdown"]["bottleneck"].as_s.should eq("gpu_bound")
        timeline["memory"]["vram_mb"].as_f.should be_close(128.0, 0.1)
        timeline["gpu_passes"][0]["overdraw"].as_f.should be_close(4.0, 0.01)

        # Enriched find_hitches includes gpu_ms, unaccounted_ms, vram_mb, top_gpu_passes, and caller stacks.
        hitches = ProfilerWorkbenchFixture.call_mcp(editor, url, "find_hitches", {
          "threshold_ms" => JSON::Any.new(25.0),
        })["structuredContent"]
        hitches["count"].as_i.should eq(1)
        hitch = hitches["hitches"][0]
        hitch["gpu_ms"].as_f.should be_close(22.5, 0.1)
        hitch["vram_mb"].as_f.should be_close(128.0, 0.1)
        hitch["top_gpu_passes"][0]["name"].as_s.should eq("scene.opaque")
        hitch["root_cause"].as_s.should contain("GPU")
      ensure
        editor.close
      end
    end
  end

  it "collects, imports, renames, pins, compares, and deletes snapshots in the Profiler Snapshots sidebar" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      fast_path = File.join(root, ".garnet", "profiles", "before-opt.gprof")
      slow_path = File.join(root, ".garnet", "profiles", "after-opt.gprof")
      external_path = File.join(Dir.tempdir, "external-capture-#{Random::Secure.hex(4)}.gprof")
      external_name = File.basename(external_path)
      ProfilerWorkbenchFixture.sample_session(frame_count: 14, slow_multiplier: 1.5).write(fast_path)
      ProfilerWorkbenchFixture.sample_session(frame_count: 14, slow_multiplier: 0.9).write(slow_path)
      ProfilerWorkbenchFixture.sample_session(frame_count: 10, slow_multiplier: 1.2).write(external_path)

      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        editor.set_mode("profiler")
        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.refresh
        driver = Garnet::UI::TestDriver.new(editor.view.entity, 1280_f32, 860_f32)
        begin
          # Sidebar shows saved snapshots cleanly without auto-loading one on startup.
          driver.frame.find(test_id: "profiler-snapshots-sidebar").size.should eq(1)
          driver.frame.find(test_id: "profiler-empty-state").size.should eq(1)
          driver.frame.find(test_id: "profiler-snapshot:before-opt.gprof").size.should eq(1)
          driver.frame.find(test_id: "profiler-snapshot:after-opt.gprof").size.should eq(1)
          File.file?(File.join(root, ".garnet", "profiles", "index.json")).should be_true

          # Import an external .gprof via the inline Path… card.
          driver.click(test_id: "profiler-sidebar-import-path")
          mode.refresh
          driver.refresh
          mode.import_path_field.buffer.replace_all(external_path)
          driver.click(test_id: "profiler-import-confirm")
          mode.refresh
          driver.refresh
          imported_dest = File.join(root, ".garnet", "profiles", external_name)
          File.file?(imported_dest).should be_true
          editor.profile_session_path.should eq(File.realpath(imported_dest))
          driver.frame.find(test_id: "profiler-snapshot:#{external_name}").size.should eq(1)

          # Helper to right-click a snapshot card and activate a context menu item by label.
          open_menu_and_pick = ->(card_test_id : String, action_label : String) do
            node = driver.frame.accessibility.find! { |entry_node| entry_node.test_id == card_test_id }
            b = node.bounds
            driver.router.move(b.x + b.width * 0.8_f32, b.y + b.height * 0.75_f32)
            driver.router.context_menu
            mode.refresh
            driver.refresh
            driver.click(role: Garnet::UI::Role::MenuItem, label: action_label)
            mode.refresh
            driver.refresh
          end

          # Rename and pin `before-opt.gprof` via right-click context menu; verify persistence and sort order.
          open_menu_and_pick.call("profiler-snapshot:before-opt.gprof", "Rename…")
          mode.rename_field.buffer.replace_all("Before Bloom Fix")
          driver.click(test_id: "profiler-rename-save")
          mode.refresh
          driver.refresh
          editor.profile_snapshot_label(fast_path).should eq("Before Bloom Fix")

          open_menu_and_pick.call("profiler-snapshot:before-opt.gprof", "Pin to Top")
          editor.profile_snapshots.first.filename.should eq("before-opt.gprof")
          editor.profile_snapshots.first.pinned.should be_true

          # Clicking anywhere on the card (including lower-right metrics area) selects `after-opt.gprof`.
          after_card = driver.frame.accessibility.find! { |entry_node| entry_node.test_id == "profiler-snapshot:after-opt.gprof" }
          ab = after_card.bounds
          driver.pointer_click(ab.x + ab.width * 0.85_f32, ab.y + ab.height * 0.8_f32)
          mode.refresh
          driver.refresh
          editor.profile_session_path.should eq(File.realpath(slow_path))

          # Set `before-opt.gprof` as Baseline via context menu to compare.
          open_menu_and_pick.call("profiler-snapshot:before-opt.gprof", "Set as Baseline")

          driver.frame.find(test_id: "profiler-compare-banner").size.should eq(1)
          labels = driver.frame.accessibility.find! { |entry_node| entry_node.test_id == "profiler-compare-labels" }
          labels.label.should eq("Before Bloom Fix  ->  after-opt")

          # Open the Diff sub-tab and verify KPI deltas and system/GPU diff rows render.
          driver.click(test_id: "profiler-tab-diff")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-diff-panel").size.should eq(1)
          driver.frame.find(test_id: "profiler-diff-kpi:frame_p95").size.should eq(1)
          driver.frame.find(test_id: "profiler-diff-sys:game.ai").size.should eq(1)
          driver.frame.find(test_id: "profiler-diff-gpu:scene").size.should eq(1)

          # Swap baseline & current, then clear baseline.
          driver.click(test_id: "profiler-compare-swap")
          mode.refresh
          driver.refresh
          swapped = driver.frame.accessibility.find! { |entry_node| entry_node.test_id == "profiler-compare-labels" }
          swapped.label.should eq("after-opt  ->  Before Bloom Fix")

          driver.click(test_id: "profiler-compare-clear")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-compare-banner").size.should eq(0)

          # Two-step delete triggered from context menu removes the imported snapshot from disk and sidebar.
          open_menu_and_pick.call("profiler-snapshot:#{external_name}", "Delete…")
          driver.click(test_id: "profiler-snapshot-delete-confirm:#{external_name}")
          mode.refresh
          driver.refresh
          File.exists?(imported_dest).should be_false
          driver.frame.find(test_id: "profiler-snapshot:#{external_name}").size.should eq(0)

          # Collapse and re-expand the Snapshots sidebar via top-left toggle.
          driver.click(test_id: "toggle:snapshots")
          mode.refresh
          driver.refresh
          mode.sidebar_collapsed?.should be_true
          driver.click(test_id: "toggle:snapshots")
          mode.refresh
          driver.refresh
          mode.sidebar_collapsed?.should be_false
        ensure
          driver.close
        end
      ensure
        editor.close
        File.delete?(external_path)
      end
    end
  end

  it "supports collapsible & selectable tracks, DevTools Bottom-Up/Grouping/Filter/Summary/Event Log, mouse-anchored zoom, and Perfetto screenshots" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        # Record a rich frame with nested spans, worker lane, markers, and GPU passes.
        editor.live_profiler.record
        editor.live_profiler.record_frame(
          interval_ms: 16.0,
          work_ms: 11.2,
          spans: [
            Garnet::Editor::Profiler::SpanInput.new("game.ai", "update", 0.0, 6.0, 1, 0_u8),
            Garnet::Editor::Profiler::SpanInput.new("raycast", "user", 1.0, 4.0, 1, 0_u8,
              ["EnemyAISystem#chase (ai.cr:88)"]),
            Garnet::Editor::Profiler::SpanInput.new("physics.step", "fixed_update", 6.2, 2.5, 1, 0_u8),
            Garnet::Editor::Profiler::SpanInput.new("job.navmesh", "update", 1.0, 3.0, 1, 1_u8),
          ],
          passes: [
            Garnet::Graphics::RenderPassDump.new("shadow.map", 1024, 1024, 1, "D32F", 12, 12, 6_000_i64, 0.4, 2.2),
            Garnet::Graphics::RenderPassDump.new("scene.opaque", 1280, 720, 1, "RGBA16F", 48, 96, 42_000_i64, 0.9, 5.1),
          ],
          markers: [{"wave.spawn", 2.5}],
          counters: [{"vram_bytes", (64 * 1024 * 1024).to_f64}],
        )

        # Save snapshot and attach a synthetic frame PNG under `<stem>.frames/`.
        gprof_path = editor.save_live_profile_session
        frames_dir = Garnet::Editor::Profiler::SnapshotLibrary.frames_dir(gprof_path)
        Dir.mkdir_p(frames_dir)
        png_path = File.join(frames_dir, "frame_000000.png")
        File.write(png_path, Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        editor.open_profile_session(gprof_path)
        editor.set_mode("profiler")
        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.refresh
        driver = Garnet::UI::TestDriver.new(editor.view.entity, 1280_f32, 860_f32)
        begin
          # 1. Collapsing Main Thread shrinks its height to single-row flattened strip height.
          main_lane = mode.timeline_canvas.lanes.find! { |lane| lane.id == "0" }
          expanded_h = mode.timeline_canvas.lane_height(main_lane)
          expanded_h.should be > Garnet::Editor::Profiler::TimelineCanvasState::COLLAPSED_LANE_HEIGHT

          timeline_node = driver.frame.accessibility.find! { |entry_node| entry_node.test_id == "profiler-timeline-canvas" }
          tb = timeline_node.bounds
          toggle_box = mode.timeline_canvas.lane_toggle_boxes.find! { |b| b.lane_id == "0" }
          driver.pointer_click(tb.x + toggle_box.x + toggle_box.width * 0.5_f32, tb.y + toggle_box.y + toggle_box.height * 0.5_f32)
          mode.refresh
          driver.refresh
          mode.lane_collapsed?("0").should be_true
          mode.timeline_canvas.lane_height(main_lane).should eq(Garnet::Editor::Profiler::TimelineCanvasState::COLLAPSED_LANE_HEIGHT)

          # Re-expand World execution context.
          collapsed_toggle = mode.timeline_canvas.lane_toggle_boxes.find! { |b| b.lane_id == "0" }
          driver.pointer_click(tb.x + collapsed_toggle.x + collapsed_toggle.width * 0.5_f32,
            tb.y + collapsed_toggle.y + collapsed_toggle.height * 0.5_f32)
          mode.refresh
          driver.refresh
          mode.lane_collapsed?("0").should be_false

          # 2. Selecting a track header scopes Bottom-Up to that track (e.g. Job Worker or GPU).
          worker_lane = mode.timeline_canvas.lanes.find! { |lane| lane.kind == :worker }
          worker_hdr = mode.timeline_canvas.lane_header_boxes.find! { |b| b.lane_id == worker_lane.id }
          driver.pointer_click(tb.x + worker_hdr.x + worker_hdr.width * 0.5_f32, tb.y + worker_hdr.y + worker_hdr.height * 0.5_f32)
          mode.refresh
          driver.refresh
          mode.selected_lane_id.should eq(worker_lane.id)
          driver.frame.find(test_id: "profiler-track-scope-clear").size.should eq(1)
          driver.frame.find(test_id: "profiler-bu-row:bu:job.navmesh").size.should eq(1)
          driver.frame.find(test_id: "profiler-bu-row:bu:raycast").size.should eq(0)

          # Collapse Frames and World so GPU is well inside the scroll viewport, then click the GPU context header.
          mode.toggle_lane_collapsed("frames")
          mode.toggle_lane_collapsed("0")
          mode.refresh
          driver.refresh
          timeline_node = driver.frame.accessibility.find! { |entry_node| entry_node.test_id == "profiler-timeline-canvas" }
          tb = timeline_node.bounds
          gpu_hdr = mode.timeline_canvas.lane_header_boxes.find! { |b| b.lane_id == "gpu" }
          driver.pointer_click(tb.x + gpu_hdr.x + 40_f32, tb.y + gpu_hdr.y + gpu_hdr.height * 0.5_f32)
          mode.refresh
          driver.refresh
          mode.selected_lane_id.should eq("gpu")
          driver.frame.find(test_id: "profiler-col-geometry").size.should eq(1)
          driver.frame.find(test_id: "profiler-col-cpu-submit").size.should eq(1)
          driver.frame.find(test_id: "profiler-bu-row:bu:scene.opaque").size.should eq(1)

          # Clicking the track scope pill clears track filtering back to all tracks.
          driver.click(test_id: "profiler-track-scope-clear")
          mode.refresh
          driver.refresh
          mode.selected_lane_id.should be_nil

          # 3. Bottom-Up self-time ranking, Grouping modes, and Case/Regex filtering.
          driver.frame.find(test_id: "profiler-bu-row:bu:raycast").size.should eq(1)
          mode.activity_grouping = Garnet::Editor::Profiler::ActivityGrouping::Category
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-bu-row:bu-grp:Physics").size.should eq(1)

          mode.activity_grouping = Garnet::Editor::Profiler::ActivityGrouping::None
          mode.activity_filter_query = "^ray"
          mode.toggle_activity_regex
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-bu-row:bu:raycast").size.should eq(1)
          driver.frame.find(test_id: "profiler-bu-row:bu:physics.step").size.should eq(0)
          mode.clear_activity_filter
          mode.toggle_activity_regex

          # 4. Summary tab & Event Log tab render cleanly.
          driver.click(test_id: "profiler-tab-summary")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-summary-panel").size.should eq(1)
          driver.frame.find(test_id: "profiler-summary-bar").size.should eq(1)

          driver.click(test_id: "profiler-tab-events")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-events-panel").size.should eq(1)
          driver.frame.find(test_id: "profiler-event-row:0").size.should eq(1)

          # 5. Sidebar optional Frames toggle flips workspace.capture_frame_snapshots?.
          editor.capture_frame_snapshots?.should be_false
          driver.click(test_id: "profiler-sidebar-frames")
          mode.refresh
          driver.refresh
          editor.capture_frame_snapshots?.should be_true

          # 6. Perfetto export includes counter tracks and Chrome DevTools Screenshot events.
          trace_path = File.join(root, ".garnet", "perfetto-screenshots.json")
          editor.export_perfetto(trace_path)
          parsed = JSON.parse(File.read(trace_path))
          events = parsed["traceEvents"].as_a
          events.any? { |e| e["ph"]?.try(&.as_s?) == "C" && e["name"]?.try(&.as_s?) == "Frame Time (ms)" }.should be_true
          events.any? { |e| e["ph"]?.try(&.as_s?) == "C" && e["name"]?.try(&.as_s?) == "VRAM (MB)" }.should be_true
          events.any? { |e| e["ph"]?.try(&.as_s?) == "O" && e["name"]?.try(&.as_s?) == "Screenshot" }.should be_true

          # 7. Mouse-anchored wheel zoom on TimelineCanvasState pins time under cursor
          #    and keeps every rendered span strictly within the canvas box bounds.
          mode.timeline_canvas.zoom_fit
          anchor_x = tb.x + Garnet::Editor::Profiler::TimelineCanvasState::LABEL_GUTTER + 160_f32
          driver.router.wheel(anchor_x, tb.y + 40_f32, -120_f32)
          driver.router.wheel(anchor_x, tb.y + 40_f32, -120_f32)
          driver.router.wheel(anchor_x, tb.y + 40_f32, -120_f32)
          mode.refresh
          driver.refresh
          mode.timeline_canvas.zoom.should be > 1.0
          mode.timeline_canvas.pan_ms.should be > 0.0
          mode.timeline_canvas.hit_boxes.each do |box|
            box.x.should be >= 0_f32
            (box.x + box.width).should be <= tb.width + 0.5_f32
          end
        ensure
          driver.close
        end
      ensure
        editor.close
      end
    end
  end

  it "plots GPU passes at calibrated gpu_start_ms and falls back to render.frame start for legacy dumps" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        # 1. Calibrated v5 session with real `gpu_start_ns` offset at +10.0 ms inside frame 0.
        frame_start = 5_000_000_i64
        v5_session = Garnet::Profile::Session.new(
          {"program" => JSON::Any.new("gpu-ts-test")},
          ["startup.load", "render.frame", "shadow", "scene"],
          [Garnet::Profile::FrameSample.new(0_u32, frame_start, 20_000_000_i64, 15_000_000_i64, 1_i64, 1_i64, 0_i64, 0_u32, 0_i64, 0, 0_i64)],
          [
            Garnet::Profile::SystemSample.new(0_u32, 0_u16, Garnet::Schedule::Phase::Startup.value.to_u8, 1_u16, 8_000_000_i64, frame_start, 0_u8),
            Garnet::Profile::SystemSample.new(0_u32, 1_u16, Garnet::Schedule::Phase::Render.value.to_u8, 1_u16, 7_000_000_i64, frame_start + 8_000_000_i64, 0_u8),
          ],
          [
            Garnet::Profile::PassSample.new(0_u32, 2_u16, 2_000_000_i64, 3_000_000_i64, 10, 10, 500_i64, 0_i64, frame_start + 10_000_000_i64),
            Garnet::Profile::PassSample.new(0_u32, 3_u16, 4_000_000_i64, 5_000_000_i64, 20, 40, 2000_i64, 0_i64, frame_start + 13_500_000_i64),
          ],
        )
        v5_path = File.join(root, ".garnet", "profiles", "gpu-v5.gprof")
        Dir.mkdir_p(File.dirname(v5_path))
        v5_session.write(v5_path)
        editor.open_profile_session(v5_path)

        editor.set_mode("profiler")
        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.refresh
        driver = Garnet::UI::TestDriver.new(editor.view.entity, 1280_f32, 860_f32)
        begin
          # GPU passes sit past the 50% horizontal midpoint (10.0 ms / 18.5 ms), NOT at x = 0.
          shadow_box = mode.timeline_canvas.hit_boxes.find! { |b| b.selection.kind == :gpu && b.selection.pass_index == 0 }
          scene_box = mode.timeline_canvas.hit_boxes.find! { |b| b.selection.kind == :gpu && b.selection.pass_index == 1 }
          timeline_w = driver.frame.accessibility.find! { |entry_node| entry_node.test_id == "profiler-timeline-canvas" }.bounds.width
          shadow_box.x.should be > timeline_w * 0.45_f32
          scene_box.x.should be > shadow_box.x + shadow_box.width - 1_f32

          # Perfetto export emits real calibrated `gpu_start_ns / 1000.0` timestamps.
          trace_path = File.join(root, ".garnet", "perfetto-gpu-ts.json")
          editor.export_perfetto(trace_path)
          events = JSON.parse(File.read(trace_path))["traceEvents"].as_a
          gpu_shadow = events.find! { |e| e["cat"]?.try(&.as_s?) == "gpu" && e["name"]?.try(&.as_s?) == "shadow" }
          gpu_shadow["ts"].as_f.should be_close((frame_start + 10_000_000_i64) / 1000.0, 1e-3)

          # 2. Legacy dump with NO_START anchors GPU passes at `render.frame` start (8.0 ms), NOT 0.0 ms.
          legacy_session = Garnet::Profile::Session.new(
            {"program" => JSON::Any.new("gpu-legacy-test")},
            ["startup.load", "render.frame", "shadow"],
            [Garnet::Profile::FrameSample.new(0_u32, frame_start, 20_000_000_i64, 15_000_000_i64, 1_i64, 1_i64, 0_i64, 0_u32, 0_i64, 0, 0_i64)],
            [
              Garnet::Profile::SystemSample.new(0_u32, 0_u16, Garnet::Schedule::Phase::Startup.value.to_u8, 1_u16, 8_000_000_i64, frame_start, 0_u8),
              Garnet::Profile::SystemSample.new(0_u32, 1_u16, Garnet::Schedule::Phase::Render.value.to_u8, 1_u16, 7_000_000_i64, frame_start + 8_000_000_i64, 0_u8),
            ],
            [
              Garnet::Profile::PassSample.new(0_u32, 2_u16, 2_000_000_i64, 3_000_000_i64, 10, 10, 500_i64, 0_i64, Garnet::Profile::NO_START),
            ],
          )
          legacy_path = File.join(root, ".garnet", "profiles", "gpu-legacy.gprof")
          legacy_session.write(legacy_path)
          mode.open_session(legacy_path)
          mode.refresh
          driver.refresh

          mode.timeline_canvas.gpu_fallback_start_ms.should be_close(8.0, 1e-4)
          legacy_box = mode.timeline_canvas.hit_boxes.find! { |b| b.selection.kind == :gpu && b.selection.pass_index == 0 }
          legacy_box.x.should be > timeline_w * 0.40_f32
        ensure
          driver.close
        end
      ensure
        editor.close
      end
    end
  end

  it "captures raw .grtf frame thumbnails during Preview with Profile, loads them into the filmstrip, and deletes them with the profile" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        # 1. RawFrameSnapshot round-trips uncompressed RGBA8 images and converts to PNG on demand.
        pixels = Bytes.new(32 * 18 * 4) { |i| ((i * 37) % 256).to_u8 }
        img = Garnet::Graphics::Image.new(32, 18, pixels,
          color_space: Garnet::Graphics::ColorSpace::Linear,
          alpha_mode: Garnet::Graphics::AlphaMode::Premultiplied)
        raw_test = File.join(root, ".garnet", "test_frame.grtf")
        Garnet::Editor::Profiler::RawFrameSnapshot.write(raw_test, img)
        loaded = Garnet::Editor::Profiler::RawFrameSnapshot.read_image(raw_test).should_not be_nil
        loaded.width.should eq(32)
        loaded.height.should eq(18)
        loaded.color_space.should eq(Garnet::Graphics::ColorSpace::Linear)
        loaded.alpha_mode.should eq(Garnet::Graphics::AlphaMode::Premultiplied)
        loaded.bytes.should eq(pixels)
        tex = Garnet::Editor::Profiler::RawFrameSnapshot.to_texture(raw_test).should_not be_nil
        tex.width.should eq(32)
        tex.height.should eq(18)
        png = Garnet::Editor::Profiler::RawFrameSnapshot.to_png_bytes(raw_test).should_not be_nil
        png[0, 4].should eq(Bytes[0x89, 0x50, 0x4E, 0x47])
        File.delete?(raw_test)

        # 2. Preview with Profile stages raw .grtf frames, commits them beside the saved .gprof on stop,
        #    and loads them directly as G::Texture thumbnails in the Profiler filmstrip.
        flushed = false
        editor.preview_snapshot_flusher = -> { flushed = true; nil }
        editor.play_with_profile
        staging = editor.live_frames_dir.should_not be_nil
        File.directory?(staging).should be_true

        3.times do |i|
          editor.live_profiler.record_frame(
            interval_ms: 16.0 + i,
            work_ms: 9.0,
            spans: [Garnet::Editor::Profiler::SpanInput.new("game.step", "update", 0.0, 5.0, 1, 0_u8)],
          )
          # Simulate Host writing the raw .grtf thumbnail for each sampled frame.
          raw_path = File.join(staging, "frame_%06d.grtf" % i)
          Garnet::Editor::Profiler::RawFrameSnapshot.write(raw_path, img)
        end
        # Also drop an evicted frame index that shouldn't survive pruning.
        Garnet::Editor::Profiler::RawFrameSnapshot.write(File.join(staging, "frame_000999.grtf"), img)

        editor.stop
        flushed.should be_true
        editor.live_frames_dir.should be_nil
        File.directory?(staging).should be_false

        saved_path = editor.last_saved_preview_profile_path.should_not be_nil
        File.file?(saved_path).should be_true
        frames_dir = Garnet::Editor::Profiler::SnapshotLibrary.frames_dir(saved_path)
        File.directory?(frames_dir).should be_true
        File.file?(File.join(frames_dir, "frame_000000.grtf")).should be_true
        File.file?(File.join(frames_dir, "frame_000002.grtf")).should be_true
        File.file?(File.join(frames_dir, "frame_000999.grtf")).should be_false

        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.refresh
        mode.lane_collapsed?("frames").should be_false
        mode.timeline_canvas.frame_thumbs.size.should eq(3)
        mode.timeline_canvas.frame_thumbs.all? { |track| !track.texture.nil? }.should be_true

        # 3. Perfetto export converts raw .grtf frames into PNG Screenshot events on demand.
        trace_path = File.join(root, ".garnet", "perfetto-raw-frames.json")
        editor.export_perfetto(trace_path)
        events = JSON.parse(File.read(trace_path))["traceEvents"].as_a
        shot = events.find! { |e| e["ph"]?.try(&.as_s?) == "O" && e["name"]?.try(&.as_s?) == "Screenshot" }
        decoded = Base64.decode(shot["args"]["snapshot"].as_s)
        decoded[0, 4].should eq(Bytes[0x89, 0x50, 0x4E, 0x47])

        # 4. Deleting the profile automatically deletes its sibling .frames/ directory.
        editor.delete_profile_snapshot(saved_path).should be_true
        File.file?(saved_path).should be_false
        File.directory?(frames_dir).should be_false
      ensure
        editor.close
      end
    end
  end

  it "preserves Bottom-Up scroll position when selecting and unselecting rows" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        spans = (0...35).map do |i|
          Garnet::Editor::Profiler::SpanInput.new("sys.work_#{i}", "update", i * 0.2, 0.18, 1, 0_u8)
        end
        editor.live_profiler.record
        editor.live_profiler.record_frame(interval_ms: 16.0, work_ms: 8.0, spans: spans)
        editor.live_profiler.pause

        editor.set_mode("profiler")
        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.select_tab(Garnet::Editor::ProfilerMode::ViewTab::BottomUp)
        mode.refresh
        driver = Garnet::UI::TestDriver.new(editor.view.entity, 1280_f32, 860_f32)
        begin
          # Scroll down into the list, select a visible row, and verify scroll offset stays pinned.
          mode.detail_scroll_position.offset = 120_f32
          driver.refresh
          scrolled = mode.detail_scroll_position.offset
          scrolled.should be > 50_f32

          # Column header stays pinned above the scrolled rows while only value rows scroll.
          driver.frame.find(test_id: "profiler-sort-self").size.should eq(1)
          target_row = driver.frame.accessibility.find! { |entry_node| entry_node.test_id == "profiler-bu-row:bu:sys.work_14" }
          driver.click(test_id: target_row.test_id.to_s)
          mode.refresh
          driver.refresh
          mode.selected_timeline_item.try(&.name).should eq("sys.work_14")
          mode.detail_scroll_position.offset.should be_close(scrolled, 1.0_f32)

          # Clicking the same row again unselects it without jumping back to the top.
          driver.click(test_id: target_row.test_id.to_s)
          mode.refresh
          driver.refresh
          mode.selected_timeline_item.should be_nil
          mode.detail_scroll_position.offset.should be_close(scrolled, 1.0_f32)
        ensure
          driver.close
        end
      ensure
        editor.close
      end
    end
  end

  it "captures keyboard input and virtualizes viewport mouse movement, clicks, and scroll into running Preview" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        editor.play
        editor.viewport.game_resolution = {960, 540}
        driver = Garnet::UI::TestDriver.new(editor.view.entity, 1280_f32, 860_f32)
        begin
          devices = editor.viewport.game_input_devices.should_not be_nil

          # 1. Keyboard press/release & text reach Preview world's Input::Devices.
          editor.viewport.forward_key(Garnet::Input::Key::W, Garnet::Input::Transition::Press)
          editor.viewport.forward_text('a')
          editor.viewport.advance(16.milliseconds)
          devices.keyboard.held?(Garnet::Input::Key::W).should be_true
          devices.keyboard.pressed?(Garnet::Input::Key::W).should be_true
          devices.text.should eq("a")

          editor.viewport.forward_key(Garnet::Input::Key::W, Garnet::Input::Transition::Release)
          editor.viewport.advance(16.milliseconds)
          devices.keyboard.held?(Garnet::Input::Key::W).should be_false
          devices.keyboard.released?(Garnet::Input::Key::W).should be_true

          # 2. Mouse movement and clicks inside the fitted 960x540 game viewport are virtualized
          #    into 0..960 x 0..540 coordinates; clicks outside (letterbox) are ignored.
          game_bounds = editor.viewport.game_panel[Garnet::UI::Bounds].rect.should_not be_nil
          game_view = Garnet::Editor::WorkshopViewport::GameView.fit(game_bounds.width, game_bounds.height, {960, 540})
          center_x = game_bounds.x + game_view.rect.x + game_view.rect.width * 0.5_f32
          center_y = game_bounds.y + game_view.rect.y + game_view.rect.height * 0.5_f32

          driver.router.move(center_x, center_y)
          driver.router.down(Garnet::Input::PointerInfo::MOUSE, Garnet::Input::MouseButton::Left)
          editor.viewport.advance(16.milliseconds)
          devices.mouse.inside?.should be_true
          devices.mouse.position[0].should be_close(480_f32, 2.0_f32)
          devices.mouse.position[1].should be_close(270_f32, 2.0_f32)
          devices.mouse.held?(Garnet::Input::MouseButton::Left).should be_true

          driver.router.up(Garnet::Input::PointerInfo::MOUSE, Garnet::Input::MouseButton::Left)
          editor.viewport.advance(16.milliseconds)
          devices.mouse.held?(Garnet::Input::MouseButton::Left).should be_false

          # Right-click and scroll inside the viewport also forward into Preview.
          driver.router.down(Garnet::Input::PointerInfo::MOUSE, Garnet::Input::MouseButton::Right)
          driver.router.wheel(center_x, center_y, -36_f32)
          editor.viewport.advance(16.milliseconds)
          devices.mouse.held?(Garnet::Input::MouseButton::Right).should be_true
          devices.mouse.wheel_y.should be_close(1.0_f32, 0.05_f32)

          # Pausing releases any held keys/buttons so nothing sticks.
          editor.viewport.forward_key(Garnet::Input::Key::Space, Garnet::Input::Transition::Press)
          editor.viewport.advance(16.milliseconds)
          devices.keyboard.held?(Garnet::Input::Key::Space).should be_true
          editor.viewport.paused = true
          editor.viewport.paused = false
          editor.viewport.advance(16.milliseconds)
          devices.keyboard.held?(Garnet::Input::Key::Space).should be_false
          devices.mouse.held?(Garnet::Input::MouseButton::Right).should be_false
        ensure
          driver.close
        end
      ensure
        editor.close
      end
    end
  end
end

private alias RecordedVoice = Garnet::Profile::AudioVoiceSample

describe "Recorded audio in the Profiler" do
  it "keeps independent mixers and anonymous events separate, even at equal frame and voice numbers" do
    session = ProfilerWorkbenchFixture.sample_session
    session.audio_voices.concat([
      RecordedVoice.new(0_u32, :queued, cue: 9_u64),
      RecordedVoice.new(1_u32, :playing, mixer: 1_u64, voice: 3_u64),
      RecordedVoice.new(1_u32, :playing, mixer: 2_u64, voice: 3_u64),
      RecordedVoice.new(1_u32, :skipped),
      RecordedVoice.new(1_u32, :failed),
      RecordedVoice.new(2_u32, :finished, mixer: 1_u64, voice: 3_u64),
    ])
    traces = Garnet::Editor::Profiler::VoiceTrace.collect(session, Set{1_u32, 2_u32}, Garnet::Editor::Profiler::ActivityFilter.new)
    traces.map(&.indices).should eq([[1, 5], [2], [3], [4]])
  end

  it "scopes measurements, jumps to the peak frame and exposes the same data over MCP" do
    ProfilerWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, ProfilerWorkbenchFixture.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        recorded = ProfilerWorkbenchFixture.sample_session
        {
          "audio.render_load_pct" => [150.0, 80.0, 110.0],
          "audio.underrun_frames" => [500.0, 12.0, 32.0],
          "audio.voices"          => [10.0, 2.0, 4.0],
          "audio.clip_bytes"      => [0.0, 1024.0, 2048.0],
          "audio.master_peak"     => [1.0, 0.0, 0.5],
        }.each do |name, values|
          key = recorded.names.size.to_u16
          recorded.names << name
          values.each_with_index { |value, idx| recorded.counters << Garnet::Profile::CounterSample.new(idx.to_u32, key, value) }
        end
        bell = recorded.names.size.to_u16
        recorded.names.concat(["Harbor Bell", "Waves"])
        owner = Garnet::EntityHandle.new(42_u64, 8, 1_u64)
        other = Garnet::EntityHandle.new(42_u64, 8, 2_u64)
        recorded.audio_voices.concat([
          RecordedVoice.new(0_u32, :queued, cue: UInt64::MAX, entity: owner, name: bell),
          RecordedVoice.new(1_u32, :playing, cue: UInt64::MAX, mixer: 1_u64, voice: 32_u64,
            bus: 0, kind: :clip, gain: 0_f32, pan: -0.5_f32, entity: owner, name: bell),
          RecordedVoice.new(2_u32, :finished, cue: UInt64::MAX, mixer: 1_u64, voice: 32_u64),
          RecordedVoice.new(2_u32, :skipped, cue: 7_u64, entity: other, name: bell + 1),
        ])
        31.times do |i|
          recorded.audio_voices << RecordedVoice.new(3_u32, :stopped, cue: (i + 100).to_u64)
        end
        path = File.join(root, ".garnet", "profiles", "audio.gprof")
        recorded.write(path)
        editor.open_profile_session(path)
        editor.set_mode("profiler")
        mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        mode.select_range({1_u32, 2_u32})
        mode.refresh
        driver = Garnet::UI::TestDriver.new(editor.view.entity, 1280_f32, 860_f32)
        begin
          driver.click(test_id: "profiler-tab-audio")
          mode.refresh
          driver.refresh
          tree = driver.frame.accessibility
          tree.find! { |node| node.test_id == "audio-total-underrun_frames" }.label.should eq("Sum 44")
          tree.find! { |node| node.test_id == "audio-peak-render_load_pct" }.label.should eq("110.0%")
          driver.click(test_id: "audio-jump-render_load_pct")
          mode.refresh
          driver.refresh
          mode.timeline_frame.should eq(2)
          driver.frame.accessibility.find! { |node| node.test_id == "audio-value-voices" }.label.should eq("4")
          mode.select_frame(6)
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "profiler-audio-empty").size.should eq(1)
          driver.click(test_id: "profiler-audio-reset")
          mode.refresh
          driver.refresh
          mode.narrowed?.should be_false
          driver.frame.accessibility.find! { |node| node.test_id == "audio-total-underrun_frames" }.label.should eq("Sum 544")
          driver.click(test_id: "audio-voices")
          mode.refresh
          driver.refresh
          driver.frame.accessibility.find! { |node| node.test_id == "audio-state-1" }.label.should eq("Skipped")
          driver.frame.find(test_id: "audio-inspect-32").should be_empty
          driver.click(test_id: "audio-next")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "audio-inspect-32").size.should eq(1)
          driver.click(test_id: "audio-prev")
          mode.refresh
          driver.refresh
          mode.activity_filter_query = "bell"
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "audio-state-1").should be_empty
          driver.click(test_id: "audio-inspect-0")
          mode.refresh
          driver.refresh
          tree = driver.frame.accessibility
          tree.find! { |node| node.test_id == "audio-trace-title" }.label.should eq("Harbor Bell")
          tree.find! { |node| node.test_id == "audio-trace-id" }.label.to_s.should contain("World 42 · Entity 8 · Generation 1")
          tree.find! { |node| node.test_id == "audio-state-0" }.label.should eq("Queued")
          tree.find! { |node| node.test_id == "audio-gain-0" }.label.should eq("—")
          tree.find! { |node| node.test_id == "audio-gain-1" }.label.should eq("0.000")
          tree.find! { |node| node.test_id == "audio-pan-1" }.label.should eq("-0.500")
          tree.find! { |node| node.test_id == "audio-state-2" }.label.should eq("Finished")
          driver.click(test_id: "audio-frame-1")
          mode.refresh
          driver.refresh
          mode.timeline_frame.should eq(1)
          driver.frame.accessibility.find! { |node| node.test_id == "audio-state-0" }.label.should eq("Playing")
          driver.frame.find(test_id: "audio-state-1").should be_empty
          driver.click(test_id: "audio-mixer")
          mode.refresh
          driver.refresh
          driver.frame.find(test_id: "audio-value-voices").size.should eq(1)
        ensure
          driver.close
        end
        url = editor.start_mcp
        summary = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_summary", {
          "range" => JSON.parse(%({"start_frame": 1, "end_frame": 2})),
        })["structuredContent"]["audio"]
        summary["underrun_frames"]["total"].should eq(44)
        summary["voices"]["avg"].should eq(3)
        summary["voices"].as_h.has_key?("total").should be_false
        summary["render_load_pct"]["peak_frame"].should eq(2)
        summary["clip_bytes"]["peak"].should eq(2048)
        timeline = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_timeline", {
          "frame" => JSON::Any.new(2_i64),
        })["structuredContent"]
        voices = timeline["audio_voices"].as_a
        voices.size.should eq(2)
        voices.first["cue"].should eq(UInt64::MAX.to_s)
        voices.first["state"].should eq("finished")
        voices.last["voice"].raw.should be_nil
        voices.last["emitter"].should eq("Waves")
        voices.last["generation"].should eq("2")
        timeline["audio"]["master_peak"].should eq(0.5)
        timeline["audio"].as_h.has_key?("stream_read_ms").should be_false
        editor.run_command("profiler.tab_summary")
        mode.active_tab.summary?.should be_true
        editor.run_command("profiler.tab_audio")
        mode.active_tab.audio?.should be_true
        missing = ProfilerWorkbenchFixture.call_mcp(editor, url, "get_profile_timeline", {
          "frame" => JSON::Any.new(6_i64),
        })["structuredContent"]
        missing.as_h.has_key?("audio").should be_false
        missing.as_h.has_key?("audio_voices").should be_false
      ensure
        editor.close
      end
    end
  end
end
