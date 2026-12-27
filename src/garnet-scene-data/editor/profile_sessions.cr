require "garnet-runtime/profile"
require "garnet-cli/profile_pull"
require "./workspace"
require "./profiler_model"
require "./profiler_snapshots"
require "./profile_mcp_queries"
require "./profiler_sources"

class Garnet::Editor::Workspace
  # Internal handle for a direct `garnet run --profiling` player capture when
  # the project has no saved build profiles yet. The child process is spawned
  # and reaped on the editor thread; the job watches it from a worker thread.
  private class PlayerProfileRun
    getter session : String
    getter output : String
    @process : Process?
    @status : Process::Status?
    @job : E::Job?
    @lock = Thread::Mutex.new

    def initialize(@session : String, @output : String)
    end

    def process=(process : Process) : Nil
      @lock.synchronize { @process = process }
    end

    def job : E::Job?
      @job
    end

    def job=(job : E::Job) : Nil
      @job = job
    end

    def status : Process::Status?
      @lock.synchronize { @status }
    end

    def reap : Bool
      process = @lock.synchronize { @process } || return false
      return false unless process.terminated?
      exited = process.wait
      @lock.synchronize do
        @status = exited
        @process = nil
      end
      true
    end

    def stop : Nil
      @lock.synchronize do
        process = @process || return
        process.terminate(graceful: true) unless process.terminated?
      rescue RuntimeError
      end
    end

    def self.start_direct(workspace : Workspace, project : E::Project) : PlayerProfileRun
      profiles_dir = File.join(project.root, ".garnet", "profiles")
      Dir.mkdir_p(profiles_dir)
      stamp = Time.local.to_s("%Y%m%d-%H%M%S")
      session_path = File.join(profiles_dir, "player-#{stamp}.gprof")
      log_path = File.join(profiles_dir, "player-#{stamp}.log")
      run = PlayerProfileRun.new(session_path, log_path)
      tool = E::BuildJob.tool(project)
      args = ["run", "--project", project.root, "--profiling", "--session", session_path]

      job = workspace.job_runner.submit("Profile player build", category: "profile") do |progress|
        progress.report(0.15, "Building & running profiling player")
        watch(run, progress)
        session_path
      end
      run.job = job
      env = if workspace.capture_frame_snapshots?
              frames_dir = E::Profiler::SnapshotLibrary.frames_dir(session_path)
              Dir.mkdir_p(frames_dir)
              {
                "GARNET_PROFILE_SNAPSHOTS"    => "1",
                "GARNET_PROFILE_SNAPSHOT_DIR" => frames_dir,
              }
            end
      File.open(log_path, "w") do |output|
        run.process = Process.new(tool, args, env: env, chdir: project.root, output: output, error: output)
      end
      run
    end

    private def self.watch(run : PlayerProfileRun, progress : E::JobProgress) : Nil
      stopped = false
      loop do
        if progress.cancelled? && !stopped
          run.stop
          stopped = true
        end
        if status = run.status
          progress.check! if stopped || progress.cancelled?
          return if status.success?
          detail = tail_file(run.output)
          raise Garnet::CLI::Error.new(detail.presence || "Profiling player exited with code #{status.exit_code}")
        end
        pause
      end
    end

    private def self.pause : Nil
      {% if flag?(:preview_mt) %}
        sleep 50.milliseconds
      {% elsif flag?(:win32) %}
        LibC.Sleep(50_u32)
      {% else %}
        req = LibC::Timespec.new(tv_sec: 0, tv_nsec: 50_000_000)
        LibC.nanosleep(pointerof(req), nil)
      {% end %}
    end

    private def self.tail_file(path : String, max_bytes : Int32 = 2048) : String
      return "" unless File.file?(path)
      File.open(path) do |io|
        io.seek({0_i64, io.size - max_bytes}.max)
        io.gets_to_end.scrub.lines.reverse!.find(&.presence).try(&.strip) || ""
      end
    rescue IO::Error
      ""
    end
  end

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
            number, passes = timings.snapshot
            JSON::Any.new({
              "available"              => JSON::Any.new(true),
              "frames"                 => JSON::Any.new(number.to_i64),
              "total_gpu_milliseconds" => JSON::Any.new(passes.sum(&.milliseconds).round(4)),
              "passes"                 => JSON::Any.new(passes.map do |pass|
                JSON::Any.new({"name" => JSON::Any.new(pass.name), "milliseconds" => JSON::Any.new(pass.milliseconds.round(4))})
              end),
            })
          else
            JSON::Any.new({"available" => JSON::Any.new(false)})
          end
    material = @mode_context && visible_mode.as?(E::MaterialsMode)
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
      "version"           => JSON::Any.new(1_i64),
      "render"            => render_dump || JSON::Any.new(nil),
      "gpu_timings"       => gpu,
      "shader_complexity" => viewport.scene_view.try(&.shader_inspection).try(&.to_json_any) || JSON::Any.new(nil),
      "material_preview"  => material.try(&.gpu_measurement_json) || JSON::Any.new(nil),
      "preview_running"   => preview["running"]? || JSON::Any.new(false),
      "preview_systems"   => systems,
      "editor_traces"     => JSON::Any.new(traces),
    })
  end

  # The profiling session open in the Profiler: a `.gprof` file a player
  # build compiled with `-Dgarnet_profile` recorded (`garnet run
  # --profiling`). Opening one only reads the file; games never talk to
  # the editor.
  getter profile_session : Garnet::Profile::Session?
  # The absolute path of `#profile_session`.
  getter profile_session_path : String?
  # Counts opens and closes, so views know when to rebuild.
  getter profile_session_revision = 0
  # Continuous 600-frame live ring buffer for in-editor Preview & Editor
  # profiling. Starts paused so Scenes and Code incur zero overhead until
  # recording is enabled or the Profiler mode is opened.
  getter live_profiler = E::Profiler::LiveProfileRecorder.new(recording: false)
  # Active platform key used to evaluate `.budget.json` targets.
  property budget_platform : String = "desktop"
  # Optional opt-in toggle to capture frame filmstrip screenshots when
  # recording profiles (off by default to avoid readback overhead).
  property? capture_frame_snapshots : Bool = false
  # Staging directory storing raw `.grtf` thumbnails captured during an active
  # `Preview with Profile` session (moved beside the `.gprof` when saved, or
  # deleted automatically if discarded/cleared).
  getter live_frames_dir : String? = nil
  # Host callback flushing any queued background raw frame writes before saving.
  property preview_snapshot_flusher : Proc(Nil)? = nil
  # Baseline session loaded for Compare / regression diffs.
  getter baseline_profile_session : Garnet::Profile::Session?
  getter baseline_profile_path : String?
  # Persistent metadata & summary cache for `.garnet/profiles/*.gprof`.
  getter profile_snapshot_library = E::Profiler::SnapshotLibrary.new
  getter last_saved_preview_profile_path : String? = nil
  # Most recent Frame Debugger `.gframe` capture.
  getter last_frame_capture : E::Profiler::FrameCapture?
  @fallback_budget : SceneData::BudgetDocument? = nil
  @budget_reference : String? = nil
  @player_profile_run : PlayerProfileRun? = nil
  @player_release_run : E::Releases::Run? = nil
  @player_profile_callback : Proc(JSON::Any | Exception, Nil)? = nil
  @last_live_frame_index : UInt32? = nil
  @last_queued_snapshot_frame : UInt32? = nil

  # Whether an external `--profiling` player build is currently running.
  def player_profiling? : Bool
    if rel = @player_release_run
      return true unless rel.job.finished?
    end
    if run = @player_profile_run
      if job = run.job
        return true unless job.finished?
      end
    end
    false
  end

  # Allocates a fresh staging directory for raw `.grtf` thumbnails captured
  # during `Preview with Profile`.
  def begin_live_frame_snapshots : String
    clear_live_frame_snapshots
    profiles_dir = File.join(profile_root, ".garnet", "profiles")
    Dir.mkdir_p(profiles_dir)
    staging = File.join(profiles_dir, ".preview-staging-#{Process.pid}-#{Time.utc.to_unix_ms}.frames")
    Dir.mkdir_p(staging)
    @live_frames_dir = staging
    @last_live_frame_index = nil
    @last_queued_snapshot_frame = nil
    staging
  end

  # Deletes any unsaved staging frame thumbnails (called on clear/restart/close).
  def clear_live_frame_snapshots : Nil
    @preview_snapshot_flusher.try(&.call)
    if dir = @live_frames_dir
      FileUtils.rm_rf(dir) if File.directory?(dir)
    end
    @live_frames_dir = nil
    @last_live_frame_index = nil
    @last_queued_snapshot_frame = nil
  rescue IO::Error
    @live_frames_dir = nil
  end

  # Returns the raw `.grtf` output path for the just-sampled Preview frame once
  # per frame so `Host` can enqueue an async GPU-downscaled raw capture.
  def take_preview_snapshot_path : String?
    return unless @profiling_preview_active
    dir = @live_frames_dir || return
    idx = @last_live_frame_index || return
    return if @last_queued_snapshot_frame == idx
    @last_queued_snapshot_frame = idx
    File.join(dir, "frame_%06d%s" % {idx, E::Profiler::RawFrameSnapshot::EXT})
  end

  private def recording_live_profile? : Bool
    @live_profiler.recording? && @profile_session.nil?
  end

  # Frame capture only samples an explicit Preview recording. The Diagnostics
  # dock independently needs pass timestamps, managed by sync_gpu_timings.
  private def sample_live_profiler : Nil
    recording = recording_live_profile?
    @frame_profiler.try(&.enabled = recording)
    return unless recording
    if idx = @live_profiler.sample_workspace(self)
      @last_live_frame_index = idx
    end
  end

  # Reaps any finished direct `garnet run --profiling` player process on the
  # editor thread and finishes any completed player profile capture.
  private def poll_player_profile_run : Nil
    if run = @player_profile_run
      run.reap
      if (job = run.job) && job.finished?
        @player_profile_run = nil
        finish_player_profile_job(job, nil, run.session)
      end
    end
    if rel = @player_release_run
      if rel.job.finished?
        @player_release_run = nil
        finish_player_profile_job(rel.job, rel.profile, rel.session)
      end
    end
  end

  private def finish_player_profile_job(job : E::Job, profile_id : String?, recorded : String?) : Nil
    callback = @player_profile_callback
    @player_profile_callback = nil
    @profile_session_revision += 1
    if recorded && File.file?(recorded)
      @profile_snapshot_library.set_source(profile_root, recorded, "player")
    end
    opened = recorded && File.file?(recorded) ? (show_profile_session(recorded) ? recorded : nil) : nil
    if job.state.succeeded? || opened
      callback.try &.call(JSON::Any.new({
        "profile" => JSON::Any.new(profile_id),
        "session" => JSON::Any.new(recorded),
        "opened"  => JSON::Any.new(opened),
      }))
    else
      callback.try &.call(job.error || Garnet::CLI::Error.new("Profiling player build #{job.state.to_s.downcase}"))
    end
  end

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
    use_profile_session(full, session)
  end

  # References inspect a recording before replacing the visible session.
  def use_profile_session(full : String, session : Garnet::Profile::Session) : Garnet::Profile::Session
    @profile_session = session
    @profile_sources = nil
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

  # Lists all saved `.gprof` snapshots with cached metrics, custom labels, and pins.
  def profile_snapshots : Array(E::Profiler::ProfileSnapshotEntry)
    @profile_snapshot_library.entries(profile_root, profile_session_files)
  end

  def profile_snapshot_label(path : String?) : String
    @profile_snapshot_library.display_name(profile_root, path)
  end

  # Copies an external `.gprof` file into `.garnet/profiles/`, records it as
  # imported in `index.json`, and opens it in the Profiler.
  def import_profile_session(source_path : String, label : String? = nil) : String
    dest = @profile_snapshot_library.import_file(profile_root, source_path, label: label)
    open_profile_session(dest)
    log("Imported profile snapshot #{File.basename(dest)}")
    dest
  end

  # Renames a snapshot's display label in `.garnet/profiles/index.json`.
  def rename_profile_snapshot(path : String, label : String?) : Nil
    @profile_snapshot_library.set_label(profile_root, path, label)
    @profile_session_revision += 1
  end

  # Pins or unpins a snapshot so pinned snapshots stay at the top of the list.
  def pin_profile_snapshot(path : String, pinned : Bool) : Nil
    @profile_snapshot_library.set_pinned(profile_root, path, pinned)
    @profile_session_revision += 1
  end

  # Permanently deletes a `.gprof` snapshot from disk (and any sibling `.log`),
  # clearing it if it was currently open or set as baseline.
  def delete_profile_snapshot(path : String) : Bool
    full = File.expand_path(path, profile_root)
    return false unless File.file?(full)
    File.delete(full)
    sibling_log = full.sub(/\.gprof\z/i, ".log")
    File.delete?(sibling_log) if sibling_log != full
    E::Profiler::SnapshotLibrary.delete_frames_dir(full)
    @profile_snapshot_library.remove(profile_root, full)
    if @profile_session_path == full
      @profile_session = nil
      @profile_sources = nil
      @profile_session_path = nil
    end
    if @baseline_profile_path == full
      @baseline_profile_session = nil
      @baseline_profile_path = nil
    end
    if @last_saved_preview_profile_path == full
      @last_saved_preview_profile_path = nil
    end
    @profile_session_revision += 1
    log("Deleted profile snapshot #{File.basename(full)}")
    true
  end

  # Swaps the active snapshot and the comparison baseline when both are loaded.
  def swap_profile_baseline : Bool
    base_sess = @baseline_profile_session
    base_path = @baseline_profile_path
    curr_sess = active_profile_session
    curr_path = @profile_session_path || @last_saved_preview_profile_path
    return false unless base_sess && curr_sess
    @profile_session = base_sess
    @profile_sources = nil
    @profile_session_path = base_path
    @baseline_profile_session = curr_sess
    @baseline_profile_path = curr_path
    @profile_session_revision += 1
    true
  end

  # Computes structured comparison deltas between `#baseline_profile_session`
  # and `#active_profile_session`, or `nil` when no baseline is active.
  def active_profile_comparison : E::Profiler::ProfileComparison::Result?
    baseline = @baseline_profile_session || return
    current = active_profile_session || return
    E::Profiler::ProfileComparison.compare(
      baseline.summary,
      current.summary,
      baseline_label: profile_snapshot_label(@baseline_profile_path),
      current_label: profile_snapshot_label(@profile_session_path || @last_saved_preview_profile_path),
      budget: active_budget,
      platform: @budget_platform,
    )
  end

  # Saves the live ring buffer to a `.gprof` session file under `.garnet/profiles`,
  # moving any staged raw frame thumbnails alongside it (`<name>.frames/`).
  def save_live_profile_session(path : String? = nil) : String
    @preview_snapshot_flusher.try(&.call)
    target = path || File.join(profile_root, ".garnet", "profiles", "preview-#{Time.local.to_s("%Y%m%d-%H%M%S")}.gprof")
    backend = @frame_profiler.try(&.backend) || "preview"
    @live_profiler.save_gprof(target, backend: backend)
    commit_live_frame_snapshots(target)
    @profile_snapshot_library.set_source(profile_root, target, "preview")
    @last_saved_preview_profile_path = File.expand_path(target, profile_root)
    @profile_session_revision += 1
    log("Saved live profile session to #{target} (#{@live_profiler.size} frames)")
    target
  end

  private def commit_live_frame_snapshots(gprof_path : String) : Nil
    staging = @live_frames_dir || return
    @live_frames_dir = nil
    @last_live_frame_index = nil
    @last_queued_snapshot_frame = nil
    return unless File.directory?(staging)

    keep = @live_profiler.frames.map(&.index).to_set
    E::Profiler::SnapshotLibrary.prune_frames_dir(staging, keep)
    remaining = E::Profiler::SnapshotLibrary.frame_snapshot_files_in_dir(staging)
    if remaining.empty?
      FileUtils.rm_rf(staging)
      return
    end

    dest = E::Profiler::SnapshotLibrary.frames_dir(gprof_path)
    FileUtils.rm_rf(dest) if File.directory?(dest)
    Dir.mkdir_p(File.dirname(dest))
    begin
      File.rename(staging, dest)
    rescue File::Error
      FileUtils.mv(staging, dest)
    end
  rescue IO::Error
    if s = staging
      FileUtils.rm_rf(s) rescue nil
    end
  end

  # Captures a single frame's ordered draw submission list (`.gframe` model)
  # for the Frame Debugger.
  def capture_frame(frame : UInt64? = nil) : E::Profiler::FrameCapture
    @frame_profiler.try(&.enabled = true)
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
    snap_path = @profile_session_path || @last_saved_preview_profile_path
    snapshots = if path_str = snap_path
                  E::Profiler::SnapshotLibrary.frame_snapshot_files(path_str)
                else
                  E::Profiler::SnapshotLibrary.frame_snapshot_files_in_dir(@live_frames_dir)
                end
    E::Profiler::PerfettoExporter.write(target, session, frame_dump_json, frame_snapshots: snapshots)
    log("Exported Perfetto trace to #{target}")
    target
  end

  # Opens the most recently written session in `#profile_session_files`.
  # Returns `nil` when there is none.
  def open_latest_profile_session : Garnet::Profile::Session?
    profile_session_files.first?.try { |path| open_profile_session(path) }
  end

  # Closes the open session; the Profiler shows the live buffer again.
  def close_profile_session : Nil
    return unless @profile_session
    @profile_session = nil
    @profile_sources = nil
    @profile_session_path = nil
    @profile_session_revision += 1
  end

  # Builds and runs the project with `-Dgarnet_profile` (`garnet run --profiling`)
  # in a background job, and opens the recorded `.gprof` session as soon as
  # the player exits. Uses `Releases#run_with_profiling` when a saved build
  # profile exists (or *profile_id* is specified), otherwise runs the project's
  # default target directly.
  def record_player_profile(profile_id : String? = nil, &done : JSON::Any | Exception ->) : Nil
    raise ArgumentError.new("A profiling player build is already running") if player_profiling?
    session = @project_session || raise ArgumentError.new("Profiling a player build needs an open project")

    chosen_profile = profile_id.try(&.presence) || (@mode_context.try(&.releases.profile_ids.first?))
    @player_profile_callback = ->(res : JSON::Any | Exception) { done.call(res); nil }
    if chosen_profile && (ctx = @mode_context)
      @player_release_run = ctx.releases.run_with_profiling(chosen_profile)
    else
      run = PlayerProfileRun.start_direct(self, session.project)
      @player_profile_run = run
      log("Building & running player with profiling (#{File.basename(run.session)})")
    end
    @profile_session_revision += 1
  rescue error : Garnet::CLI::Error | ArgumentError | IO::Error
    @player_profile_callback = nil
    @log.error { "Recording player profile failed: #{error.message}" }
    @console_dirty = true
    done.call(error)
  end

  # Cancels any running external `--profiling` player build.
  def cancel_player_profile : Bool
    if rel = @player_release_run
      @mode_context.try &.releases.cancel(rel)
      @player_release_run = nil
      @player_profile_callback = nil
      @profile_session_revision += 1
      return true
    end
    if run = @player_profile_run
      run.job.try &.cancel
      run.stop
      @player_profile_run = nil
      @player_profile_callback = nil
      @profile_session_revision += 1
      return true
    end
    false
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
    E::Profiler::McpQueries.enrich_summary(summary, session, from_frame, to_frame)
    JSON::Any.new(summary)
  end

  # Compares a baseline `.gprof` session against *current_path* (or the open
  # session / live ring buffer) and returns structured metric deltas.
  def compare_profile_sessions_json(baseline_path : String? = nil, current_path : String? = nil) : JSON::Any
    baseline, base_file = if baseline_path
                            full = File.expand_path(baseline_path, profile_root)
                            {Garnet::Profile::Session.read(full), full}
                          elsif loaded = @baseline_profile_session
                            {loaded, @baseline_profile_path}
                          else
                            raise ArgumentError.new("No baseline session is loaded; pass baseline_path or set a baseline first")
                          end
    current, cur_file = profile_session_at(current_path)
    result = E::Profiler::ProfileComparison.compare(
      baseline.summary,
      current.summary,
      baseline_label: base_file ? File.basename(base_file) : "Baseline",
      current_label: cur_file ? File.basename(cur_file) : "Live",
      budget: active_budget,
      platform: @budget_platform,
    )
    json = JSON.parse(result.to_json).as_h
    json["baseline_path"] = JSON::Any.new(base_file)
    json["current_path"] = JSON::Any.new(cur_file)
    JSON::Any.new(json)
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
    pass_dumps = file.nil? ? @live_profiler.pass_details(chosen.to_u32) : [] of G::RenderPassDump
    E::Profiler::McpQueries.enrich_timeline(json, session, timeline, pass_dumps)
    JSON::Any.new(json)
  end

  # Per-frame timing, GPU, GC, memory, VRAM, draw, and job metrics for a
  # recorded or live profiling session, optionally filtered and sorted.
  def profile_frames_json(path : String? = nil, from_frame : Int? = nil, to_frame : Int? = nil,
                          sort_by : String = "index", descending : Bool? = nil, limit : Int32 = 50) : JSON::Any
    session, file = profile_session_at(path)
    E::Profiler::McpQueries.frames_json(session, file, from_frame, to_frame,
      sort_by: sort_by, descending: descending, limit: limit)
  end

  # Hierarchical CPU call tree (`Execution Context -> Phase -> System ->
  # Nested Profile.measure -> Callers`) for a single frame, frame range, or
  # full session.
  def profile_call_tree_json(path : String? = nil, frame : Int? = nil, from_frame : Int? = nil,
                             to_frame : Int? = nil, max_depth : Int32 = 8, min_ms : Float64 = 0.01) : JSON::Any
    session, file = profile_session_at(path)
    E::Profiler::McpQueries.call_tree_json(session, file, frame, from_frame, to_frame,
      max_depth: max_depth, min_ms: min_ms)
  end

  # GPU pass execution queue, target info, vertex/fragment split, overdraw,
  # shader/material buckets, and VRAM summary for a frame or frame range.
  def profile_gpu_json(path : String? = nil, frame : Int? = nil, from_frame : Int? = nil,
                       to_frame : Int? = nil) : JSON::Any
    session, file = profile_session_at(path)
    E::Profiler::McpQueries.gpu_json(session, file, frame, from_frame, to_frame, @live_profiler, file.nil?)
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

  def profile_root : String
    @project_session.try(&.project.root) || Dir.current
  end

  @profile_sources : E::Profiler::SpanSources?
  @profile_source_loader : Garnet::OwnerThread?

  # Only prefetch for a recorded selection with the sidebar open. The
  # loader owns its snapshot until joined and never touches editor state.
  def prepare_profile_sources : Nil
    return unless @profile_session && sidebar_open?
    return if @profile_sources || @profile_source_loader.try(&.running?)
    sources = E::Profiler::SpanSources.new(code_root)
    @profile_sources = sources
    @profile_source_loader = Garnet::OwnerThread.new("garnet-profile-sources") { sources.prepare }
  end

  # Resolve a span recorded by this session. Never use an MCP argument as
  # a file path or accept a caller-supplied stack.
  def profile_span_source_json(name : String, frame : Int? = nil, lane_id : String? = nil,
                               start_ms : Float64? = nil, pass_index : Int? = nil) : JSON::Any
    session = active_profile_session || raise ArgumentError.new("Open a profile or record Preview frames first")
    raise ArgumentError.new("Invalid frame index") if frame && !frame.in?(0..UInt32::MAX)
    lane_id ||= "gpu" if pass_index
    index = frame || E::Profiler::SpanQuery.slowest_frame(session, name, lane_id)
    timeline = index && session.timeline(index)
    raise ArgumentError.new("No matching recorded frame") unless timeline
    sample = E::Profiler::SpanQuery.find(timeline, name, lane_id, start_ms, pass_index)
    source = profile_span_source(session, name, sample.phase, sample.kind, sample.stack)
    recording_ms = E::Profiler::SpanQuery.recording_ms(session, name, sample.phase, sample.kind)
    JSON.parse({frame: timeline.frame, span: sample.details, source: source, timing: sample.timing(timeline), recording_ms: recording_ms}.to_json)
  end

  def profile_span_source(session : Garnet::Profile::Session, name : String, phase : String, kind : Symbol,
                          stack = [] of String, *, group = false) : JSON::Any
    drafts = {} of String => String
    @code_pane.buffers.each do |buffer|
      if buffer.dirty? && (path = buffer.path)
        drafts[path] = buffer.text
      end
    end
    backend = session.meta["backend"]?.try(&.as_s?)
    @profile_source_loader.try &.join
    @profile_source_loader = nil
    sources = @profile_sources ||= E::Profiler::SpanSources.new(code_root)
    source = sources.resolve(name, phase, kind, stack, group: group, backend: backend, drafts: drafts)
    source.as_h["backend"] = JSON::Any.new(backend) if backend
    source
  end
end
