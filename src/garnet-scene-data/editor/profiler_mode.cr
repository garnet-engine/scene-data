require "./modes"
require "./workspace"
require "./profile_sessions"

class Garnet::Editor::Workspace
  # The renderer's `Graphics::FrameProfiler`, when the host provides one.
  getter frame_profiler : G::FrameProfiler?

  def frame_profiler=(profiler : G::FrameProfiler?) : G::FrameProfiler?
    @frame_profiler.try(&.enabled = false) unless @frame_profiler.same?(profiler)
    @frame_profiler = profiler
    profiler
  end

  # Structured JSON frame pass dump combining `FrameProfiler#latest`,
  # `GPUTimings#latest`, Preview ECS system timings, and editor traces.
  def frame_dump_json : JSON::Any
    @frame_profiler.try(&.enabled = true)
    @gpu_timings.try(&.enabled = true)
    render_dump = @frame_profiler.try(&.latest).try(&.to_json_any)
    gpu = if timings = @gpu_timings
            JSON::Any.new({
              "available"              => JSON::Any.new(true),
              "frames"                 => JSON::Any.new(timings.frames.to_i64),
              "total_gpu_milliseconds" => JSON::Any.new(timings.total_milliseconds.round(4)),
              "passes"                 => JSON::Any.new(timings.latest.map do |pass|
                JSON::Any.new({"name" => JSON::Any.new(pass.name), "milliseconds" => JSON::Any.new(pass.milliseconds.round(4))})
              end),
            })
          else
            JSON::Any.new({"available" => JSON::Any.new(false)})
          end
    preview = preview_state
    systems = preview["systems"]? || JSON::Any.new([] of JSON::Any)
    traces = diagnostics.samples.group_by(&.name).map do |name, samples|
      times = samples.map(&.duration.total_milliseconds).sort!
      p95 = times[(times.size * 0.95).ceil.to_i - 1]
      JSON::Any.new({
        "name"    => JSON::Any.new(name.to_s),
        "samples" => JSON::Any.new(times.size.to_i64),
        "p95_ms"  => JSON::Any.new(p95.round(3)),
      })
    end
    JSON::Any.new({
      "version"         => JSON::Any.new(1_i64),
      "render"          => render_dump || JSON::Any.new(nil),
      "gpu_timings"     => gpu,
      "preview_running" => preview["running"]? || JSON::Any.new(false),
      "preview_systems" => systems,
      "editor_traces"   => JSON::Any.new(traces),
    })
  end
end

module Garnet::Editor
  # Dedicated Profiler / Frame Debugger workspace mode: displays per-pass
  # render target sizes, draw/instance/triangle counts, CPU & GPU timings,
  # Preview ECS system timings, and editor diagnostics, with JSON export.
  #
  # It also opens profiling sessions (`.gprof`) recorded by player builds
  # (`garnet run --profiling`) and shows their statistics instead of the
  # Preview's: frame times and hitches, a timeline of one frame (a lane per
  # thread, systems at their start times), render passes, systems, GC and
  # memory, markers and counters. Sessions recorded on Android and iOS
  # devices are pulled off the device first (`profiler.pull_from_device`).
  @[Mode(id: "profiler", title: "Profiler", order: 25)]
  class ProfilerMode < EditorMode
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias G = Garnet::Graphics

    getter selected_pass : Int32? = nil
    getter last_export_path : String? = nil

    @root : Entity?
    @summary_panel : Entity?
    @passes_panel : Entity?
    @systems_panel : Entity?
    @seen : UInt64?
    # Whether the passes panel lists session files to open.
    getter? choosing = false
    # The session frame the timeline shows; `nil` shows the slowest one.
    getter timeline_frame : UInt32? = nil
    # Whether a pull from a device is running.
    getter? pulling = false

    def setup : Nil
      context.commands.register("profiler.refresh", "Refresh Frame Profile", category: "Profiler", mode: "profiler") do
        invalidate
        refresh
      end
      context.commands.register("profiler.export", "Export Frame Dump JSON", category: "Profiler", mode: "profiler") do
        export_dump
      end
      context.commands.register("profiler.open_session", "Open Profile Session…", category: "Profiler") do
        context.switch_mode("profiler")
        choose_session
      end
      context.commands.register("profiler.open_latest_session", "Open Latest Profile Session", category: "Profiler") do
        context.switch_mode("profiler")
        open_latest_session
      end
      context.commands.register("profiler.pull_from_device", "Pull Profile Sessions from Device", category: "Profiler",
        enabled: -> { !@pulling }) do
        context.switch_mode("profiler")
        pull_from_device
      end
      context.commands.register("profiler.close_session", "Close Profile Session", category: "Profiler", mode: "profiler",
        enabled: -> { !context.workspace.profile_session.nil? }) do
        close_session
      end
    end

    # Lists the project's session files in the Profiler to pick one.
    def choose_session : Nil
      @choosing = true
      invalidate
    end

    # Shows frame *frame* of the open session on the timeline, or the
    # slowest frame for `nil`.
    def select_frame(frame : Int?) : Nil
      @timeline_frame = frame.try(&.to_u32)
      invalidate
    end

    # Copies the sessions a profiling build recorded on a connected Android
    # or iOS device (or a booted simulator) into the project in a job, then
    # opens the newest; see `Workspace#pull_profile_sessions`. Failures are
    # logged to the console.
    def pull_from_device(platform : String? = nil, device : String? = nil) : Nil
      return if @pulling
      @pulling = true
      invalidate
      context.workspace.pull_profile_sessions(platform, device) do |result|
        @pulling = false
        if result.is_a?(JSON::Any) && result["opened"]?.try(&.as_s?)
          @choosing = false
          @timeline_frame = nil
        end
        invalidate
      end
    end

    # Opens the session at *path*. Returns whether it could be read; when
    # not, the console says why.
    def open_session(path : String) : Bool
      context.workspace.open_profile_session(path)
      @timeline_frame = nil
      @choosing = false
      invalidate
      true
    rescue error : Garnet::Profile::FormatError | IO::Error
      context.log("Cannot open profile session #{path}: #{error.message}")
      false
    end

    # Opens the newest session file, if any.
    def open_latest_session : Bool
      if latest = context.workspace.profile_session_files.first?
        open_session(latest)
      else
        context.log("No profile sessions found. Record one with `garnet run --profiling`.")
        false
      end
    end

    # Closes the open session and shows the Preview again.
    def close_session : Nil
      @choosing = false
      @timeline_frame = nil
      context.workspace.close_profile_session
      invalidate
    end

    def view : Entity
      @root ||= build_root
    end

    def activated : Nil
      context.workspace.frame_profiler.try(&.enabled = true)
      context.workspace.gpu_timings.try(&.enabled = true)
      invalidate
      refresh
    end

    def deactivated : Nil
      context.workspace.frame_profiler.try(&.enabled = false)
    end

    def refresh : Nil
      view
      workspace = context.workspace
      if session = workspace.profile_session
        sig = {:session, workspace.profile_session_revision, @timeline_frame, @pulling}.hash
        return if sig == @seen
        @seen = sig
        summary = session.summary
        rebuild_session_summary(summary, workspace.profile_session_path)
        rebuild_session_passes(session, summary)
        rebuild_session_systems(summary)
        return
      end
      if @choosing
        sig = {:choosing, workspace.profile_session_revision, @pulling}.hash
        return if sig == @seen
        @seen = sig
        rebuild_chooser
        return
      end
      dump = context.workspace.frame_profiler.try(&.latest)
      timings = context.workspace.gpu_timings
      systems = context.workspace.preview_state["systems"]?.try(&.as_a?) || [] of JSON::Any
      sig = {dump.try(&.frame), timings.try(&.frames), systems.size, context.workspace.diagnostics.samples.size, @selected_pass}.hash
      return if sig == @seen
      @seen = sig
      rebuild_summary(dump, timings)
      rebuild_passes(dump)
      rebuild_systems(systems)
    end

    # Writes the latest structured frame dump JSON to *path* (defaults to `.garnet/frame-dump.json`).
    def export_dump(path : String? = nil) : String
      target = path || File.join(context.session.try(&.project.root) || Dir.current, ".garnet", "frame-dump.json")
      Dir.mkdir_p(File.dirname(target))
      Editor.write_atomic(target) { |file| file << context.workspace.frame_dump_json.to_pretty_json << '\n' }
      @last_export_path = target
      context.log("Exported frame dump to #{target}")
      target
    end

    private def invalidate : Nil
      @seen = nil
    end

    private def build_root : Entity
      summary = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, padding: 8_f32, gap: 8_f32, shrink: 0_f32)))
      summary << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(1_f32, :border))
      passes = make_scroll
      systems = make_scroll
      @summary_panel, @passes_panel, @systems_panel = summary, passes, systems

      right = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(340_f32), min_height: 0_f32, shrink: 0_f32)))
      right << U::BoxStyle.new(fill: :surface, left: U::Border.new(1_f32, :border))
      right << systems

      body = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
        basis: L::Length.points(0_f32))))
      body << passes
      body << right

      root = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
        basis: L::Length.points(0_f32))))
      root << summary
      root << body
      root
    end

    private def rebuild_summary(dump : G::FrameDump?, timings : G::GPUTimings?) : Nil
      panel = @summary_panel || return
      clear_children(panel)
      if dump
        gpu_text = dump.total_gpu_milliseconds.try { |value| " · GPU #{value.round(2)} ms" } || ""
        panel << make_label("Backend: #{dump.backend} · Frame ##{dump.frame} · CPU #{dump.total_cpu_milliseconds.round(2)} ms#{gpu_text}",
          size: 13_f32, test_id: "profiler-summary")
        panel << make_label("Passes: #{dump.passes.size} · Draws: #{dump.total_draws} · Instances: #{dump.total_instances} · Triangles: #{dump.total_triangles}",
          size: 12_f32, muted: true, test_id: "profiler-totals")
      elsif timings && !timings.latest.empty?
        panel << make_label("GPU passes: #{timings.latest.size} · #{timings.total_milliseconds.round(2)} ms total",
          size: 13_f32, test_id: "profiler-summary")
      else
        panel << make_label("Waiting for profiled frame (enable FrameProfiler or set GARNET_RENDER_DUMP)",
          size: 13_f32, muted: true, test_id: "profiler-summary")
      end
      panel << make_button("Export JSON", test_id: "profiler-export") { export_dump }
      panel << make_button("Open Session…", test_id: "profiler-open-session") { choose_session }
      panel << pull_button
    end

    private def pull_button : Entity
      text = @pulling ? "Pulling from Device…" : "Pull from Device"
      make_button(text, marked: @pulling, test_id: "profiler-pull-device") { pull_from_device }
    end

    private def rebuild_chooser : Nil
      if summary = @summary_panel
        clear_children(summary)
        summary << make_label("Open a profiling session recorded by a player build", size: 13_f32, test_id: "profiler-summary")
        summary << make_button("Cancel", test_id: "profiler-cancel-open") do
          @choosing = false
          invalidate
        end
        summary << pull_button
      end
      if panel = @passes_panel
        clear_children(panel)
        panel << make_label("Profile Sessions", size: 14_f32)
        files = context.workspace.profile_session_files
        if files.empty?
          panel << make_label("No .gprof files in the project. Record one with `garnet run --profiling`, or pull one from a device.",
            size: 12_f32, muted: true, test_id: "profiler-no-sessions")
        end
        root = context.session.try(&.project.root) || Dir.current
        files.each do |file|
          relative = ::Path[file].relative_to(root).to_s
          stamp = File.info(file).modification_time.to_local.to_s("%Y-%m-%d %H:%M")
          panel << make_button("#{relative} · #{stamp}", test_id: "profiler-session-file:#{relative}") { open_session(file) }
        end
      end
      @systems_panel.try { |systems| clear_children(systems) }
    end

    private def rebuild_session_summary(summary : Garnet::Profile::Summary, path : String?) : Nil
      panel = @summary_panel || return
      clear_children(panel)
      meta = summary.meta
      frame = summary.frame_milliseconds
      name = path ? File.basename(path) : "session"
      backend = meta["backend"]?.try(&.as_s?).try { |value| " · #{value}" } || ""
      panel << make_label("Session: #{name}#{backend} · #{summary.frames} frames · #{summary.seconds.round(1)} s · #{summary.fps.round(1)} fps",
        size: 13_f32, test_id: "profiler-summary")
      panel << make_label("Frame ms p50 #{frame.p50.round(2)} · p95 #{frame.p95.round(2)} · p99 #{frame.p99.round(2)} · max #{frame.max.round(2)} · " \
                          "work p95 #{summary.work_milliseconds.p95.round(2)}",
        size: 12_f32, muted: true, test_id: "profiler-session-frames")
      gpu = summary.gpu_milliseconds.try { |stats| " · GPU p95 #{stats.p95.round(2)} ms" } || " · GPU n/a"
      panel << make_label("Draws avg #{summary.draws.mean.round(1)} (max #{summary.draws.max.to_i}) · Triangles avg #{summary.triangles.mean.round.to_i64}#{gpu}",
        size: 12_f32, muted: true, test_id: "profiler-totals")
      panel << make_label("GC: #{summary.gc_collections} collections · pause p95 #{summary.gc_pause_milliseconds.p95.round(2)} ms · " \
                          "max #{summary.gc_pause_milliseconds.max.round(2)} ms · heap #{summary.heap_megabytes.max.round(1)} MB max · " \
                          "#{summary.allocated_kilobytes_per_frame.mean.round(1)} KB/frame",
        size: 12_f32, muted: true, test_id: "profiler-session-gc")
      panel << make_button("Open Session…", test_id: "profiler-open-session") { choose_session }
      panel << pull_button
      panel << make_button("Close Session", test_id: "profiler-close-session") { close_session }
    end

    private def rebuild_session_passes(session : Garnet::Profile::Session, summary : Garnet::Profile::Summary) : Nil
      panel = @passes_panel || return
      clear_children(panel)
      add_timeline(panel, session)
      panel << make_label("Frame Times", size: 14_f32)
      bounds = Garnet::Profile::Summary::HISTOGRAM_BOUNDS
      summary.histogram.each_with_index do |count, index|
        range = (bound = bounds[index]?) ? "≤ #{bound} ms" : "> #{bounds.last} ms"
        panel << make_label("#{range}: #{count}", size: 12_f32, muted: count == 0, test_id: "profiler-histogram:#{index}")
      end
      panel << make_label("Hitches (> #{summary.hitch_threshold_ms.round(1)} ms)", size: 14_f32)
      panel << make_label("None", size: 12_f32, muted: true) if summary.hitches.empty?
      summary.hitches.each do |hitch|
        markers = hitch.markers.empty? ? "" : " · #{hitch.markers.join(", ")}"
        gc = hitch.gc_pause_milliseconds > 0 ? " · GC #{hitch.gc_pause_milliseconds} ms" : ""
        panel << make_button("Frame #{hitch.frame}: #{hitch.milliseconds} ms#{gc}#{markers}", marked: @timeline_frame == hitch.frame,
          test_id: "profiler-hitch:#{hitch.frame}") { select_frame(hitch.frame) }
      end
      panel << make_label("Render Passes", size: 14_f32)
      panel << make_label("No render passes recorded", size: 12_f32, muted: true) if summary.passes.empty?
      summary.passes.each_with_index do |pass, index|
        gpu = pass.gpu_milliseconds.try { |stats| " · GPU p50 #{stats.p50.round(3)} / p95 #{stats.p95.round(3)} ms" } || " · GPU n/a"
        panel << make_label("#{index + 1}. #{pass.name} · #{pass.draws.round(1)} draws · #{pass.instances.round(1)} inst · " \
                            "#{pass.triangles.round.to_i64} tris · CPU p50 #{pass.cpu_milliseconds.p50.round(3)} / p95 #{pass.cpu_milliseconds.p95.round(3)} ms#{gpu}",
          size: 12_f32, test_id: "profiler-pass:#{index}:#{pass.name}")
      end
    end

    # Width of a timeline lane's track, in layout units.
    TIMELINE_WIDTH = 560_f32
    LANE_HEIGHT    =  18_f32
    LANE_LABEL     =  72_f32
    # Spans narrower than this show no name.
    SPAN_LABEL_MIN = 44_f32
    GC_FILL        = Garnet::Color.srgb(0.85_f32, 0.38_f32, 0.32_f32)
    TRACK_FILL     = Garnet::Color.srgb(0.13_f32, 0.15_f32, 0.18_f32)
    PHASE_FILLS    = {
      Garnet::Color.srgb(0.29_f32, 0.52_f32, 0.85_f32),
      Garnet::Color.srgb(0.36_f32, 0.68_f32, 0.47_f32),
      Garnet::Color.srgb(0.78_f32, 0.6_f32, 0.28_f32),
      Garnet::Color.srgb(0.6_f32, 0.45_f32, 0.8_f32),
      Garnet::Color.srgb(0.3_f32, 0.66_f32, 0.72_f32),
    }

    # One frame of the session laid out in time: a lane per thread with its
    # spans placed at their start, then the frame's markers and passes.
    private def add_timeline(panel : Entity, session : Garnet::Profile::Session) : Nil
      panel << make_label("Frame Timeline", size: 14_f32)
      frame = @timeline_frame || Workspace.slowest_profile_frame(session)
      timeline = frame.try { |index| session.timeline(index) }
      unless timeline
        panel << make_label("No frame to show", size: 12_f32, muted: true, test_id: "profiler-timeline")
        return
      end
      which = @timeline_frame ? "" : " (slowest)"
      estimated = timeline.estimated? ? " · start times estimated (older session format)" : ""
      header = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, gap: 8_f32, shrink: 0_f32)))
      header << make_label("Frame #{timeline.frame}#{which} · interval #{timeline.interval_ms.round(2)} ms · work #{timeline.work_ms.round(2)} ms · " \
                           "span #{timeline.span_ms.round(2)} ms#{estimated}", size: 12_f32, test_id: "profiler-timeline")
      header << make_button("Slowest Frame", test_id: "profiler-timeline-slowest") { select_frame(nil) } if @timeline_frame
      panel << header
      scale = (TIMELINE_WIDTH / timeline.span_ms.clamp(0.001, nil)).to_f32
      timeline.lanes.each { |lane| panel << timeline_lane(lane, scale) }
      unless timeline.markers.empty?
        text = timeline.markers.map { |marker| "#{marker.name} @ #{marker.start_ms.round(2)} ms" }.join(" · ")
        panel << make_label("Markers: #{text}", size: 12_f32, muted: true, test_id: "profiler-timeline-markers")
      end
      timeline.passes.each_with_index do |pass, index|
        gpu = pass.gpu_ms.try { |value| " · GPU #{value.round(3)} ms" } || ""
        panel << make_label("Pass #{pass.name} · CPU #{pass.cpu_ms.round(3)} ms#{gpu} · #{pass.draws} draws · #{pass.triangles} tris",
          size: 12_f32, muted: true, test_id: "profiler-timeline-pass:#{index}:#{pass.name}")
      end
    end

    private def timeline_lane(lane : Garnet::Profile::TimelineLane, scale : Float32) : Entity
      row = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, gap: 6_f32, shrink: 0_f32)))
      name = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(LANE_LABEL), shrink: 0_f32), clip: true))
      name << make_label(lane.name, size: 11_f32, muted: true, test_id: "profiler-lane:#{lane.lane}")
      row << name
      track = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(TIMELINE_WIDTH),
        height: L::Length.points(LANE_HEIGHT), shrink: 0_f32), clip: true))
      track << U::BoxStyle.new(fill: TRACK_FILL)
      lane.spans.each { |span| track << timeline_span(lane, span, scale) }
      row << track
      row
    end

    private def timeline_span(lane : Garnet::Profile::TimelineLane, span : Garnet::Profile::TimelineSpan, scale : Float32) : Entity
      width = (span.milliseconds * scale).to_f32.clamp(2_f32, nil)
      block = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(width), height: L::Length.points(LANE_HEIGHT),
        x: (span.start_ms * scale).to_f32, y: 0_f32, absolute: true), clip: true))
      fill = lane.lane == Garnet::Profile::Timeline::GC_LANE ? GC_FILL : PHASE_FILLS[span.phase.bytes.sum(&.to_i) % PHASE_FILLS.size]
      block << U::BoxStyle.new(fill: fill, radius: 2_f32)
      runs = span.runs > 1 ? " ×#{span.runs}" : ""
      description = "#{span.name} (#{span.phase}) · #{span.start_ms.round(3)}–#{span.end_ms.round(3)} ms#{runs}"
      block << U::Semantics.new(:text, description, test_id: "profiler-span:#{lane.lane}:#{span.name}")
      if width >= SPAN_LABEL_MIN
        block << U::Widgets.label(U::Label.new(span.name, context.font, 10_f32, FOREGROUND),
          U::Style.new(layout: L::Style.new(padding: 2_f32), clip: true))
      end
      block
    end

    private def rebuild_session_systems(summary : Garnet::Profile::Summary) : Nil
      panel = @systems_panel || return
      clear_children(panel)
      panel << make_label("Systems (by p95)", size: 14_f32)
      panel << make_label("No systems recorded", size: 12_f32, muted: true) if summary.systems.empty?
      summary.systems.each do |system|
        stats = system.milliseconds
        runs = system.runs_per_frame == 1 ? "" : " · ×#{system.runs_per_frame.round(1)}"
        panel << make_label("#{system.name} (#{system.phase}) · p50 #{stats.p50.round(3)} · p95 #{stats.p95.round(3)} · max #{stats.max.round(3)} ms#{runs}",
          size: 12_f32, test_id: "profiler-system:#{system.name}")
      end
      panel << make_label("Phases", size: 14_f32)
      summary.phases.each do |phase, stats|
        panel << make_label("#{phase} · p50 #{stats.p50.round(3)} · p95 #{stats.p95.round(3)} ms", size: 12_f32, muted: true,
          test_id: "profiler-phase:#{phase}")
      end
      panel << make_label("Jobs: #{summary.jobs_completed_per_frame.mean.round(1)} items/frame · busy p95 #{summary.jobs_busy_milliseconds.p95.round(3)} ms",
        size: 12_f32, muted: true, test_id: "profiler-jobs")
      unless summary.markers.empty?
        panel << make_label("Markers", size: 14_f32)
        summary.markers.each do |marker|
          panel << make_label("#{marker.seconds.round(3)} s · frame #{marker.frame} · #{marker.name}", size: 12_f32, muted: true,
            test_id: "profiler-marker:#{marker.frame}:#{marker.name}")
        end
      end
      unless summary.counters.empty?
        panel << make_label("Counters", size: 14_f32)
        summary.counters.each do |counter|
          panel << make_label("#{counter.name} · min #{counter.min} · max #{counter.max} · last #{counter.last}", size: 12_f32, muted: true,
            test_id: "profiler-counter:#{counter.name}")
        end
      end
    end

    private def rebuild_passes(dump : G::FrameDump?) : Nil
      panel = @passes_panel || return
      clear_children(panel)
      panel << make_label("Render Passes", size: 14_f32)
      if dump.nil? || dump.passes.empty?
        panel << make_label("No render passes captured yet", size: 12_f32, muted: true)
        return
      end
      dump.passes.each_with_index do |pass, index|
        gpu = pass.gpu_milliseconds.try { |value| " · GPU #{value.round(3)} ms" } || ""
        target = pass.width > 0 ? "#{pass.width}x#{pass.height} #{pass.format} #{pass.msaa}x" : "internal"
        text = "#{index + 1}. #{pass.name} [#{target}] · #{pass.draws} draws · #{pass.instances} inst · #{pass.triangles} tris · CPU #{pass.cpu_milliseconds.round(3)} ms#{gpu}"
        panel << make_button(text, marked: @selected_pass == index, test_id: "profiler-pass:#{index}:#{pass.name}") do
          @selected_pass = index
          invalidate
        end
      end
      if (idx = @selected_pass) && (selected = dump.passes[idx]?)
        panel << make_label("Selected Pass: #{selected.name} (#{selected.width}x#{selected.height}, #{selected.format}, MSAA #{selected.msaa}x)",
          size: 12_f32, test_id: "profiler-selected-pass")
      end
    end

    private def rebuild_systems(systems : Array(JSON::Any)) : Nil
      panel = @systems_panel || return
      clear_children(panel)
      panel << make_label("Preview ECS Systems", size: 14_f32)
      if systems.empty?
        panel << make_label("Start Preview to measure ECS systems", size: 12_f32, muted: true)
      else
        systems.each do |sys|
          name = sys["name"].as_s
          phase = sys["phase"].as_s
          ms = sys["last_ms"]?.try(&.as_f?).try { |value| " · #{value.round(3)} ms" } || ""
          state = sys["enabled"].as_bool ? "on" : "off"
          panel << make_label("#{name} (#{phase}, #{state})#{ms}", size: 12_f32, test_id: "profiler-system:#{name}")
        end
      end

      panel << make_label("Editor Diagnostics", size: 14_f32)
      grouped = context.workspace.diagnostics.samples.group_by(&.name)
      if grouped.empty?
        panel << make_label("No editor trace samples yet", size: 12_f32, muted: true)
      else
        grouped.each do |name, samples|
          times = samples.map(&.duration.total_milliseconds).sort!
          p95 = times[(times.size * 0.95).ceil.to_i - 1]
          panel << make_label("#{name.to_s.gsub('_', ' ')} · #{p95.round(2)} ms p95 (#{times.size})",
            size: 12_f32, muted: true, test_id: "profiler-trace:#{name}")
        end
      end
    end

    private def clear_children(entity : Entity) : Nil
      entity.children.to_a.each &.kill!
    end

    private def make_scroll : Entity
      U::Widgets.scroll_view(L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, padding: 8_f32, gap: 6_f32))
    end

    FOREGROUND = Garnet::Color.srgb(0.92_f32, 0.94_f32, 0.96_f32)
    MUTED      = Garnet::Color.srgb(0.62_f32, 0.67_f32, 0.74_f32)

    private def make_label(text : String, *, size : Float32 = 13_f32, muted : Bool = false, test_id : String? = nil) : Entity
      color = muted ? MUTED : FOREGROUND
      entity = U::Widgets.label(U::Label.new(text, context.font, size, color),
        U::Style.new(layout: L::Style.new(padding: 2_f32, shrink: 0_f32), clip: true))
      entity << U::Semantics.new(:text, text, test_id: test_id)
      entity
    end

    private def make_button(text : String, *, marked : Bool = false, test_id : String? = nil, &block : ->) : Entity
      entity = U::Widgets.button(U::Label.new(text, context.font, 12_f32, FOREGROUND),
        U::Style.new(layout: L::Style.new(height: L::Length.points(26_f32), padding: 4_f32, shrink: 0_f32),
          clip: true, rounded_clip: false))
      entity << U::Semantics.new(:button, text, test_id: test_id)
      entity << U::Current.new if marked
      state = entity[U::Interactive].state
      state.on(:click) { |event| event.defer { block.call } }
      entity
    end
  end
end
