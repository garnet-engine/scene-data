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

  # A header naming the scene being edited, shown when several are open.
  private def active_scene_header : Nil
    session = @project_session || return
    return if session.scene_ids.size < 2
    row = inline
    title = session.active.dirty? ? "#{session.active_id} *" : session.active_id
    row << label(title, size: 13_f32)
    row << spacer
    row << label("Editing", muted: true, size: 11_f32)
    row << Garnet::UI::Semantics.new(:text, title, test_id: "scene-section:#{session.active_id}")
    @hierarchy << row
  end

  # The other open scenes and their nodes. *query* filters node names and IDs.
  private def build_other_scenes(query : String) : Nil
    session = @project_session || return
    other_scene_ids.each do |scene_id|
      file = session[scene_id]
      collapsed = @collapsed_scenes.includes?(scene_id)
      header = inline
      title = file.dirty? ? "#{scene_id} *" : scene_id
      header << button(title, variant: :quiet, test_id: "scene-section:#{scene_id}") do
        @collapsed_scenes.delete(scene_id) unless @collapsed_scenes.add?(scene_id)
        @hierarchy_dirty = true
      end
      header << spacer
      header << button("Edit", variant: :quiet, test_id: "scene-edit:#{scene_id}") { open_scene(scene_id) }
      @hierarchy << header
      next if collapsed
      file.document.nodes.each do |node|
        name = node.name || node.id
        next unless query.empty? || name.downcase.includes?(query) || node.id.downcase.includes?(query)
        row = inline
        indent = Garnet::Layout::Length.points({node.depth, 8}.min * 11_f32 + 6_f32)
        row << Garnet::UI::Widgets.panel(Garnet::UI::Style.new(layout: Garnet::Layout::Style.new(width: indent, shrink: 0_f32)))
        row << button(name, variant: :quiet, test_id: "scene-node:#{scene_id}:#{node.id}") { select_in_scene(scene_id, node.id) }
        @hierarchy << row
      end
    end
  end
end
