require "./workspace"

# The editor across restarts: its role profile, the session it saves with
# the layout (open scenes, the active scene, mode, selection and code
# files), rebuilding itself, and showing why `garnet edit` fell back to the
# last good editor build.
class Garnet::Editor::Workspace
  # How many lines of a build-error log the console shows.
  BUILD_ERROR_LINES = 200

  # The role profile this editor runs with (see `PluginSet#restrict`).
  getter editor_profile : CLI::EditorProfile?

  # Whether the user asked to rebuild and restart the editor. The host then
  # closes and exits with `CLI::EDITOR_RESTART_EXIT`.
  getter? restart_requested = false

  # Sets the profile shown in the editor; restrict `#plugins` to it first.
  def editor_profile=(profile : CLI::EditorProfile?) : Nil
    @editor_profile = profile
    profile.try { |value| log("Editor profile: #{value.display_name}") }
    excluded = @plugins.excluded
    log("Left out by the profile: #{excluded.join(", ")}") unless excluded.empty?
  end

  # Saves everything and asks `garnet edit` to rebuild the editor (with its
  # project plugins) and start it again in the same session.
  def request_restart : Nil
    raise ArgumentError.new("Rebuilding the editor needs a project started with garnet edit") unless session = @project_session
    session.save_all
    @code_pane.save_all
    @restart_requested = true
    log("Rebuilding the editor")
  end

  # Shows the log at *path* that `garnet edit` wrote when it fell back to
  # the last good editor build: the compiler errors of a failed rebuild or a
  # crash report. Each line goes to the console, which is brought forward.
  def show_build_errors(path : String) : Nil
    lines = File.read_lines(path)
    @log.error { "The editor build failed, so this is the last good build. Fix the errors and run Rebuild Editor:" }
    lines.first(BUILD_ERROR_LINES).each { |line| @log.error { line } unless line.blank? }
    @log.error { "... #{lines.size - BUILD_ERROR_LINES} more lines in #{path}" } if lines.size > BUILD_ERROR_LINES
    @console_dirty = true
    docks.select(:console)
  rescue error : IO::Error
    report(error)
  end

  # The session saved with the layout.
  private def session_json : JSON::Any
    session = {} of String => JSON::Any
    if project = @project_session
      session["scenes"] = JSON::Any.new(project.scene_ids.map { |id| JSON::Any.new(id) })
      session["active"] = JSON::Any.new(project.active_id)
    end
    session["mode"] = JSON::Any.new(@mode_id)
    session["selection"] = JSON::Any.new(@selected.get.map { |id| JSON::Any.new(id) })
    session["files"] = JSON::Any.new(@code_pane.open_paths.map { |path| JSON::Any.new(path) })
    @code_pane.active_path.try { |path| session["file"] = JSON::Any.new(path) }
    JSON::Any.new(session)
  end

  # Reopens the saved session: its scenes (the active one only when
  # *activate*), mode, selection and code files. Parts that no longer exist
  # are skipped.
  def restore_session(*, activate : Bool = true) : Nil
    return unless (path = @layout_path) && File.exists?(path)
    session = JSON.parse(File.read(path))["session"]? || return
    restore_scenes(session, activate)
    session["files"]?.try &.as_a.each do |file|
      next unless (name = file.as_s?) && File.file?(name)
      @code_pane.open_file(name)
    end
    session["file"]?.try(&.as_s?).try { |name| @code_pane.open_file(name) if File.file?(name) }
    selected = session["selection"]?.try(&.as_a.compact_map(&.as_s?)) || [] of String
    select_nodes(selected.select { |id| document.preview[id]? })
    session["mode"]?.try(&.as_s?).try { |mode| set_mode(mode) if @plugins.mode?(mode) }
  rescue error : JSON::ParseException | TypeCastError | KeyError
    log("Ignored the saved session: #{error.message}")
  end

  private def restore_scenes(session : JSON::Any, activate : Bool) : Nil
    return unless project = @project_session
    session["scenes"]?.try &.as_a.each do |id|
      next unless (name = id.as_s?) && project.database.entry?(name)
      project.scene(name)
    rescue error : IO::Error | ArgumentError | D::Error
      log("Could not reopen scene #{id}: #{error.message}")
    end
    return unless activate
    active = session["active"]?.try(&.as_s?)
    open_scene(active) if active && active != project.active_id && project.scene_ids.includes?(active)
  end
end
