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

  # How often the game sources are checked for changes.
  SOURCE_POLL = 1.second
  # Directories of a project that hold no game sources.
  SOURCE_SKIP = %w[lib .garnet .shards bin build build-web spec node_modules]
  # Where a running Preview is saved across a Rebuild Editor restart.
  PREVIEW_RESUME = ".garnet/preview-resume.json"

  @source_stamps : Hash(String, Time)?
  @sources_checked_at = Time.instant
  # Whether game sources changed since this editor was built.
  getter? game_code_changed = false

  # Saves everything and asks `garnet edit` to rebuild the editor (with the
  # project's game code and plugins) and start it again in the same
  # session. A running Preview is saved and resumes after the restart.
  def request_restart : Nil
    raise ArgumentError.new("Rebuilding the editor needs a project started with garnet edit") unless session = @project_session
    session.save_all
    @code_pane.save_all
    save_preview_for_restart(session)
    @restart_requested = true
    log("Rebuilding the editor")
  end

  private def save_preview_for_restart(session : E::ProjectSession) : Nil
    game = viewport.game || return
    path = session.project.local_path(PREVIEW_RESUME)
    Dir.mkdir_p(File.dirname(path))
    data = {"scene" => JSON::Any.new(session.active_id), "snapshot" => @registry.preview_snapshot(game)}
    E.write_atomic(path) { |file| file << data.to_json }
  end

  # Restarts Preview from the state saved by `#request_restart`, if any, when
  # the same scene is active. The saved file is removed either way.
  def resume_preview : Bool
    session = @project_session || return false
    path = session.project.local_path(PREVIEW_RESUME)
    return false unless File.file?(path)
    data = JSON.parse(File.read(path))
    File.delete?(path)
    return false unless data["scene"]?.try(&.as_s?) == session.active_id
    play
    game = viewport.game || return false
    skipped = @registry.restore_preview(game, data["snapshot"])
    log("Preview resumed where it was#{skipped.empty? ? "" : " (#{skipped.size} values no longer apply)"}")
    true
  rescue error : JSON::ParseException | IO::Error | D::Error
    report(error)
    false
  end

  # Checks the project's game sources every `SOURCE_POLL` and, when one
  # changed, says Rebuild Editor runs the new code in Preview.
  protected def poll_game_sources : Nil
    return if Time.instant - @sources_checked_at < SOURCE_POLL
    check_game_sources
  end

  # Checks the game sources now. Returns whether they changed since this
  # editor was built (the first check only records them).
  def check_game_sources : Bool
    session = @project_session || return false
    @sources_checked_at = Time.instant
    stamps = Workspace.source_stamps(session.project.root)
    previous = @source_stamps
    @source_stamps = stamps
    return @game_code_changed if previous.nil? || previous == stamps || @game_code_changed
    @game_code_changed = true
    log("Game code changed: run Rebuild Editor to use it in Preview")
    build_toolbar
    true
  end

  # Modification times of the Crystal sources under *root*, skipping
  # dependencies, build output and specs.
  def self.source_stamps(root : String) : Hash(String, Time)
    stamps = {} of String => Time
    pending = [root]
    while directory = pending.pop?
      Dir.each_child(directory) do |name|
        path = File.join(directory, name)
        if File.directory?(path)
          pending << path unless SOURCE_SKIP.includes?(name) || name.starts_with?('.')
        elsif name.ends_with?(".cr")
          stamps[path] = File.info(path).modification_time
        end
      end
    end
    stamps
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
