require "garnet-scene-data/editor/workspace"
require "./project"

# The Workshop host: the reusable `Garnet::Editor::Workspace` with the
# sample project's registry, node template, beacon asset and component labels.
class WorkshopEditor < Garnet::Editor::Workspace
  def initialize(source : String, font : Garnet::Text::FontFamily, output : String, layout : String? = nil,
                 *, registry : Garnet::SceneData::Registry? = nil,
                 extensions = Garnet::Editor::Extensions.new, project_session : Garnet::Editor::ProjectSession? = nil,
                 keymap_path : String? = nil)
    template = ->(draft : Garnet::SceneData::Draft, id : String) do
      transform = Garnet::Editor::Transform.new(position: Garnet::Math::Vec3.new(0_f32, 0.5_f32, 0_f32))
      draft.add_component(id, Garnet::Editor::Transform::BINDING, transform)
      draft.add_component(id, WorkshopProject::MESH, WorkshopProject::MeshSetup.new("Block", 0.34_f32, 0.52_f32, 0.7_f32))
    end
    super(source, font, output, layout, registry: registry || WorkshopProject.open(font)[0],
      extensions: extensions, project_session: project_session, selected: project_session ? nil : "rotor",
      sample_asset: {WorkshopProject::BEACON_ID, "Signal beacon"}, node_template: template,
      component_labels: {WorkshopProject::MESH_TYPE => "Mesh and material", WorkshopProject::VISIBILITY_TYPE => "Visibility"},
      keymap_path: keymap_path)
  end
end
