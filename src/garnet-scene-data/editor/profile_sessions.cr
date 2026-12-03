require "garnet-runtime/profile"
require "./workspace"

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
    session, file = if path
                      full = File.expand_path(path, profile_root)
                      {Garnet::Profile::Session.read(full), full}
                    else
                      {@profile_session || raise(ArgumentError.new("No profile session is open; pass path or open one first")),
                       @profile_session_path}
                    end
    summary = JSON.parse(session.summary(from_frame, to_frame, hitch_ms: hitch_ms).to_json).as_h
    summary["path"] = JSON::Any.new(file)
    JSON::Any.new(summary)
  end

  private def profile_root : String
    @project_session.try(&.project.root) || Dir.current
  end
end
