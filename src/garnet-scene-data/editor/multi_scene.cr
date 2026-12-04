require "./workspace"

# Several open scenes in one hierarchy: the scene being edited first, then
# every other open scene with its nodes. Choosing a node in another scene
# makes that scene the one being edited and selects the node, so two scenes
# are edited side by side without switching tabs.
class Garnet::Editor::Workspace
  @collapsed_scenes = Set(String).new

  # The open scenes other than the active one, in open order.
  private def other_scene_ids : Array(String)
    session = @project_session || return [] of String
    session.scene_ids.reject(&.==(session.active_id))
  end

  # Makes open scene *scene* the one being edited and selects node *id* in it.
  def select_in_scene(scene : String, id : String) : Nil
    session = @project_session || raise ArgumentError.new("Several scenes need a project")
    open_scene(scene) unless session.active_id == scene
    select_node(id)
  end
end
