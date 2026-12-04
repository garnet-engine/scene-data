require "./document_tabs"

# The Scenes mode's tab strip over the Scene view: one tab per open scene
# of the project, with unsaved changes marked, to switch and close scenes.
class Garnet::Editor::Workspace
  # Feeds the scene tab strip from the project session.
  private class SceneTabs < E::DocumentTabSource
    def initialize(@workspace : Workspace)
    end

    def revision : UInt64
      @workspace.scene_tabs_revision
    end

    def tabs : Array(E::DocumentTab)
      @workspace.scene_tabs
    end

    def activate(id : String) : Nil
      @workspace.command { @workspace.switch_scene(id) }
    end

    def close(id : String) : Nil
      @workspace.command { @workspace.close_scene(id) }
    end
  end

  @scene_tabs : E::DocumentTabs?

  # The strip of open scene tabs (nil without a project).
  def scene_tab_strip : E::DocumentTabs?
    return unless @project_session
    @scene_tabs ||= E::DocumentTabs.new(SceneTabs.new(self), @font, THEME, label: "Open scenes")
  end

  # :nodoc:
  def scene_tabs_revision : UInt64
    session = @project_session || return 0_u64
    session.scene_ids.map { |id| {id, session[id].dirty?} }.push({session.active_id, true}).hash
  end

  # :nodoc:
  def scene_tabs : Array(E::DocumentTab)
    session = @project_session || return [] of E::DocumentTab
    session.scene_ids.map do |id|
      E::DocumentTab.new(id, id, session[id].dirty?, id == session.active_id)
    end
  end

  # Closes open scene *id*. A scene with unsaved changes stays open: save
  # it (or Save All) first. The last open scene can't be closed.
  def close_scene(id : String) : Nil
    session = @project_session || raise ArgumentError.new("Closing a scene needs a project")
    raise ArgumentError.new("#{id} is the only open scene") if session.scene_ids.size == 1
    was_active = session.active_id == id
    session.close_scene(id)
    viewport.cancel if was_active
    load_scene(session.active) if was_active
    @hierarchy_dirty = true
    build_toolbar
    log("Closed #{id}")
  end

  # Makes open scene *id* the one being edited, unless it is already.
  def switch_scene(id : String) : Nil
    open_scene(id) unless @project_session.try(&.active_id) == id
  end

  # Switches to the open scene *offset* tabs away (wrapping around).
  def cycle_scene(offset : Int32) : Nil
    session = @project_session || return
    ids = session.scene_ids
    return if ids.size < 2
    index = ids.index(session.active_id) || 0
    open_scene(ids[(index + offset) % ids.size])
  end

  private def register_tab_commands : Nil
    c = @commands
    scenes = "scenes"
    several = -> { (@project_session.try(&.scene_ids.size) || 0) > 1 }
    c.register("scene.close", "Close Scene", category: "File", mode: scenes, enabled: several) do
      @project_session.try { |session| close_scene(session.active_id) }
    end
    c.register("scene.next_tab", "Next Scene Tab", category: "View", mode: scenes, enabled: several) { cycle_scene(1) }
    c.register("scene.previous_tab", "Previous Scene Tab", category: "View", mode: scenes, enabled: several) { cycle_scene(-1) }
  end
end
