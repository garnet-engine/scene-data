require "garnet-runtime/profile"
require "garnet-cli/profile_pull"
require "./workspace"
require "./profiler_model"

class Garnet::Editor::Workspace
  # The profiling session open in the Profiler: a `.gprof` file a player
  # build compiled with `-Dgarnet_profile` recorded (`garnet run
  # --profiling`). Opening one only reads the file; games never talk to
  # the editor.
  getter profile_session : Garnet::Profile::Session?
  # The absolute path of `#profile_session`.
  getter profile_session_path : String?
  # Counts opens and closes, so views know when to rebuild.
  getter profile_session_revision = 0
  # Continuous 600-frame live ring buffer for in-editor Preview profiling.
  getter live_profiler = E::Profiler::LiveProfileRecorder.new
  # Active platform key used to evaluate `.budget.json` targets.
  property budget_platform : String = "desktop"
  # Baseline session loaded for Compare / regression diffs.
  getter baseline_profile_session : Garnet::Profile::Session?
  getter baseline_profile_path : String?
  # Most recent Frame Debugger `.gframe` capture.
  getter last_frame_capture : E::Profiler::FrameCapture?
  @fallback_budget : SceneData::BudgetDocument? = nil
  @budget_reference : String? = nil

  # Returns the project's `.budget.json` document if one is registered in the
  # open `ProjectSession`, or an in-memory default `BudgetDocument` otherwise.
  def active_budget : SceneData::BudgetDocument
    if ref = budget_document_reference
      if session = @project_session
        doc = session.document(ref).asset_document
        return doc if doc.is_a?(SceneData::BudgetDocument)
      end
    end
    @fallback_budget ||= SceneData::BudgetDocument.default
  end

  # The asset reference of the active `.budget.json` document in the open
  # project, or `nil` when using the in-memory default budget.
  def budget_document_reference : String?
    session = @project_session || return
    if (ref = @budget_reference) && session.database.entry?(ref)
      return ref
    end
    entry = session.editable_assets(SceneData::BudgetDocument::KIND).first? || return
    @budget_reference = entry.reference
  end

  # Explicitly selects which `.budget.json` asset reference is active.
  def select_budget_document(reference : String?) : Nil
    @budget_reference = reference
    @profile_session_revision += 1
  end

  # The active profiling session: the open `.gprof` session if any, otherwise
  # a snapshot of `#live_profiler` when frames have been recorded.
  def active_profile_session : Garnet::Profile::Session?
    return @profile_session if @profile_session
    return if @live_profiler.empty?
    backend = @frame_profiler.try(&.backend) || "preview"
    @live_profiler.to_session(backend: backend)
  end

  # Where sessions are looked for: the project root, `.garnet/profiles` and
  # each `.garnet/build/*` directory.
  def profile_session_files : Array(String)
    root = profile_root
    patterns = [File.join(root, "*.gprof"), File.join(root, ".garnet", "profiles", "*.gprof"),
                File.join(root, ".garnet", "build", "*", "*.gprof")]
    files = patterns.flat_map { |pattern| Dir.glob(Path[pattern].to_posix.to_s) }.uniq!
    files.sort_by! { |file| {-File.info(file).modification_time.to_unix_ms, file} }
  end

  # Reads the session at *path* (relative to the project root) and opens it
  # in the Profiler. Raises `Garnet::Profile::FormatError` for a file that
  # isn't a session, or `File::NotFoundError`.
  def open_profile_session(path : String) : Garnet::Profile::Session
    full = File.expand_path(path, profile_root)
    session = Garnet::Profile::Session.read(full)
    @profile_session = session
    @profile_session_path = full
    @profile_session_revision += 1
    log("Opened profile session #{full} (#{session.frames.size} frames)")
    session
  end

  # Loads a `.gprof` session as the comparison baseline.
  def open_baseline_session(path : String) : Garnet::Profile::Session
    full = File.expand_path(path, profile_root)
    session = Garnet::Profile::Session.read(full)
    @baseline_profile_session = session
    @baseline_profile_path = full
    @profile_session_revision += 1
    log("Loaded baseline profile session #{full} (#{session.frames.size} frames)")
    session
  end

  def clear_baseline_session : Nil
    @baseline_profile_session = nil
    @baseline_profile_path = nil
    @profile_session_revision += 1
  end

  # Saves the live ring buffer to a `.gprof` session file under `.garnet/profiles`.
  def save_live_profile_session(path : String? = nil) : String
    target = path || File.join(profile_root, ".garnet", "profiles", "preview-#{Time.local.to_s("%Y%m%d-%H%M%S")}.gprof")
    backend = @frame_profiler.try(&.backend) || "preview"
    @live_profiler.save_gprof(target, backend: backend)
    @profile_session_revision += 1
    log("Saved live profile session to #{target} (#{@live_profiler.size} frames)")
    target
  end

  # Captures a single frame's ordered draw submission list (`.gframe` model)
  # for the Frame Debugger.
  def capture_frame(frame : UInt64? = nil) : E::Profiler::FrameCapture
    capture = E::Profiler::FrameCapture.capture(self, frame_override: frame)
    @last_frame_capture = capture
    @profile_session_revision += 1
    log("Captured frame ##{capture.frame} (#{capture.draws.size} draws across #{capture.passes.size} passes)")
    capture
  end

  # Exports the open session or live ring buffer (with frame dump metadata)
  # to a Chrome/Perfetto JSON trace file.
  def export_perfetto(path : String? = nil) : String
    session = active_profile_session || @live_profiler.to_session(backend: @frame_profiler.try(&.backend) || "preview")
    target = path || File.join(profile_root, ".garnet", "profile-trace.perfetto.json")
    E::Profiler::PerfettoExporter.write(target, session, frame_dump_json)
    log("Exported Perfetto trace to #{target}")
    target
  end

  # Opens the most recently written session in `#profile_session_files`.
  # Returns `nil` when there is none.
  def open_latest_profile_session : Garnet::Profile::Session?
    profile_session_files.first?.try { |path| open_profile_session(path) }
  end

  # Closes the open session; the Profiler shows the Preview again.
  def close_profile_session : Nil
    return unless @profile_session
    @profile_session = nil
    @profile_session_path = nil
    @profile_session_revision += 1
  end

  # `Profile::Summary` JSON of the session at *path*, the open session, or
  # the live ring buffer, optionally over frames *from_frame* to *to_frame*,
  # including active platform budget violations.
  def profile_summary_json(path : String? = nil, from_frame : Int? = nil, to_frame : Int? = nil,
                           hitch_ms : Float64? = nil, platform : String? = nil) : JSON::Any
    session, file = profile_session_at(path)
    summary_obj = session.summary(from_frame, to_frame, hitch_ms: hitch_ms)
    chosen_platform = platform || @budget_platform
    resident = E::Profiler::ResidentMemorySummary.from_database(@project_session.try(&.database))
    tex_mb = resident.texture_bytes > 0 ? resident.texture_mb : nil
    violations = active_budget.evaluate(summary_obj, chosen_platform, resident_texture_mb: tex_mb)

    summary = JSON.parse(summary_obj.to_json).as_h
    summary["path"] = file ? JSON::Any.new(file) : JSON::Any.new(nil)
    summary["platform"] = JSON::Any.new(chosen_platform)
    summary["budget_violations"] = JSON::Any.new(violations.map(&.to_json_any))
    JSON::Any.new(summary)
  end

  # Ranked frame hitches exceeding *threshold_ms* with top contributing spans,
  # GC pauses, markers, and root-cause explanation.
  def find_hitches_json(threshold_ms : Float64? = nil, limit : Int32 = 20, path : String? = nil,
                        from_frame : Int? = nil, to_frame : Int? = nil) : JSON::Any
    session, file = profile_session_at(path)
    threshold, hitches = E::Profiler::HitchAnalyzer.find_hitches(
      session,
      threshold_ms: threshold_ms,
      limit: limit,
      from_frame: from_frame.try(&.to_u32),
      to_frame: to_frame.try(&.to_u32),
    )
    JSON::Any.new({
      "path"         => file ? JSON::Any.new(file) : JSON::Any.new(nil),
      "threshold_ms" => JSON::Any.new(threshold),
      "count"        => JSON::Any.new(hitches.size.to_i64),
      "hitches"      => JSON.parse(hitches.to_json),
    })
  end

  # Returns the captured draw submission list, passes, and draw states for
  # *frame* (capturing one on demand if none exists or a specific frame is requested).
  def frame_capture_json(frame : Int? = nil) : JSON::Any
    existing = @last_frame_capture
    capture = if frame
                if existing && existing.frame == frame.to_u64
                  existing
                else
                  capture_frame(frame.to_u64)
                end
              else
                existing || capture_frame
              end
    capture.to_json_any
  end

  # Runs adb, devicectl and simctl for `#pull_profile_sessions`.
  property profile_pull_runner : Garnet::CLI::ProfilePull::Runner = Garnet::CLI::ProfilePull::Runner.new

  # The frame a timeline shows when none is chosen: the slowest one.
  def self.slowest_profile_frame(session : Garnet::Profile::Session) : UInt32?
    session.frames.max_by?(&.interval_ns).try(&.index)
  end

  # `Profile::Timeline` JSON of frame *frame* (by default the slowest) of
  # the session at *path*, or of the open one.
  def profile_timeline_json(frame : Int? = nil, path : String? = nil) : JSON::Any
    session, file = profile_session_at(path)
    chosen = frame || Workspace.slowest_profile_frame(session) || raise(ArgumentError.new("The profile session has no frames"))
    timeline = session.timeline(chosen) || raise(ArgumentError.new("The profile session doesn't keep frame #{chosen}"))
    json = JSON.parse(timeline.to_json).as_h
    json["span_ms"] = JSON::Any.new(timeline.span_ms.round(4))
    json["path"] = file ? JSON::Any.new(file) : JSON::Any.new(nil)
    JSON::Any.new(json)
  end

  # Copies the sessions a profiling build recorded on a device into the
  # project's `.garnet/profiles` in a background job (see
  # `Garnet::CLI::ProfilePull`), then opens the newest one. *platform* is
  # `android`, `ios` or `ios-simulator`, or `nil` to detect it. Calls *done*
  # with the result JSON (platform, device, sessions, opened) or the error.
  def pull_profile_sessions(platform : String? = nil, device : String? = nil, *, latest : Bool = false,
                            &done : JSON::Any | Exception ->) : Nil
    project = @project_session.try(&.project.definition) || raise(ArgumentError.new("Pulling profile sessions needs an open project"))
    chosen = platform.try { |name| Garnet::CLI::ProfilePull::Platform.parse(name) }
    log("Pulling profile sessions from #{chosen.try(&.label) || "the connected device"}")
    job = job_runner.submit("Pull profile sessions", category: "profile") do |progress|
      runner = profile_pull_runner
      puller = Garnet::CLI::ProfilePull.new(project, chosen || Garnet::CLI::ProfilePull.detect(runner), device, runner: runner)
      progress.report(0.1, "Listing sessions on #{puller.platform.label}")
      pulled = puller.pull(latest: latest)
      {puller.platform.label, puller.device, pulled}
    end
    job.on_success do |(label, serial, pulled)|
      pulled.each { |session| log("Pulled #{session.source} to #{session.path}") }
      opened = pulled.last?.try do |session|
        open_profile_session(session.path)
        session.path
      end
      done.call(JSON::Any.new({
        "platform" => JSON::Any.new(label),
        "device"   => JSON::Any.new(serial),
        "sessions" => JSON.parse(pulled.to_json),
        "opened"   => JSON::Any.new(opened),
      }))
    end
    # The job runner logs the failure.
    job.on_failure { |error| done.call(error) }
  rescue error : Garnet::CLI::Error | ArgumentError
    @log.error { "Pulling profile sessions failed: #{error.message}" }
    @console_dirty = true
    done.call(error)
  end

  # The session at *path* (read from disk), the open session, or the live ring buffer.
  private def profile_session_at(path : String?) : {Garnet::Profile::Session, String?}
    if path
      full = File.expand_path(path, profile_root)
      {Garnet::Profile::Session.read(full), full}
    elsif open = @profile_session
      {open, @profile_session_path}
    elsif live = active_profile_session
      {live, nil}
    else
      raise ArgumentError.new("No profile session is open and no live frames have been recorded; pass path or open one first")
    end
  end

  private def profile_root : String
    @project_session.try(&.project.root) || Dir.current
  end
end
