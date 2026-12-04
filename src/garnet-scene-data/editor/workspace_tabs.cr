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

  @close_prompt : Entity?

  # Closes open scene *id*. A scene with unsaved changes asks first:
  # Save, Don't Save (*discard* skips the question) or Cancel. The last
  # open scene can't be closed.
  def close_scene(id : String, *, discard : Bool = false) : Nil
    session = @project_session || raise ArgumentError.new("Closing a scene needs a project")
    raise ArgumentError.new("#{id} is the only open scene") if session.scene_ids.size == 1
    scene = session[id]
    dirty = scene.dirty?
    return ask_to_close(id) if dirty && !discard
    saved = scene.saved_source if dirty
    was_active = session.active_id == id
    session.close_scene(id, discard: discard)
    dismiss_close_prompt
    viewport.cancel if was_active
    load_scene(session.active) if was_active
    if saved && @registry.scene_asset_source?(id)
      # Scenes that place this one show it as saved again.
      @registry.replace_scene_asset(id, saved)
      refresh_scene_assets
    end
    @hierarchy_dirty = true
    build_toolbar
    log(dirty ? "Closed #{id} without saving" : "Closed #{id}")
  end

  # Whether the Save / Don't Save / Cancel question for closing an
  # unsaved scene is showing.
  def close_prompt_open? : Bool
    @close_prompt.try { |prompt| prompt[U::Shown]?.try(&.value) } || false
  end

  private def ask_to_close(id : String) : Nil
    dismiss_close_prompt
    prompt = U::Widgets.dialog(view.entity, 400_f32, 150_f32, label: "Unsaved changes", alert: true, open: true)
    prompt << U::BoxStyle.new(fill: :surface, radius: 6_f32, border: U::Border.new(1_f32, :border))
    body = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, padding: 14_f32, gap: 10_f32)))
    body << label("Save changes to #{id} before closing it?", size: 14_f32)
    body << label("Your changes are lost if you don't save them.", muted: true, size: 12_f32)
    buttons = inline
    buttons << spacer
    buttons << button("Cancel", variant: :quiet, test_id: "close-cancel") { dismiss_close_prompt }
    buttons << button("Don't Save", test_id: "close-discard") { close_scene(id, discard: true) }
    buttons << button("Save", variant: :primary, test_id: "close-save") do
      @project_session.try(&.[id].save)
      close_scene(id)
    end
    body << buttons
    prompt << body
    @close_prompt = prompt
  end

  private def dismiss_close_prompt : Nil
    @close_prompt.try &.kill!
    @close_prompt = nil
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
    c.register("scene.close_discard", "Close Scene Without Saving", category: "File", mode: scenes, enabled: several) do
      @project_session.try { |session| close_scene(session.active_id, discard: true) }
    end
    c.register("scene.next_tab", "Next Scene Tab", category: "View", mode: scenes, enabled: several) { cycle_scene(1) }
    c.register("scene.previous_tab", "Previous Scene Tab", category: "View", mode: scenes, enabled: several) { cycle_scene(-1) }
  end
end
