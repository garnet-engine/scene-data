require "garnet-runtime/profile"
require "garnet-cli/profile_pull"
require "./workspace"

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

  # The open profiling session: a `.gprof` file recorded by a player build.
  getter profile_session : Garnet::Profile::Session?
  # The absolute path of `#profile_session`.
  getter profile_session_path : String?
  # Counts opens and closes, so views know when to rebuild.
  getter profile_session_revision = 0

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

  # `Profile::Summary` JSON of the session at *path*, or of the open one,
  # optionally over frames *from_frame* to *to_frame*.
  def profile_summary_json(path : String? = nil, from_frame : Int? = nil, to_frame : Int? = nil,
                           hitch_ms : Float64? = nil) : JSON::Any
    session, file = profile_session_at(path)
    summary = JSON.parse(session.summary(from_frame, to_frame, hitch_ms: hitch_ms).to_json).as_h
    summary["path"] = JSON::Any.new(file)
    JSON::Any.new(summary)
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
    json["path"] = JSON::Any.new(file)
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

  # The session at *path* (read from disk) or the open one, and its path.
  private def profile_session_at(path : String?) : {Garnet::Profile::Session, String?}
    if path
      full = File.expand_path(path, profile_root)
      {Garnet::Profile::Session.read(full), full}
    else
      {@profile_session || raise(ArgumentError.new("No profile session is open; pass path or open one first")),
       @profile_session_path}
    end
  end

  private def profile_root : String
    @project_session.try(&.project.root) || Dir.current
  end
end
