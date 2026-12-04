require "./modes"
require "../material_graph_nodes"

module Garnet::Editor
  # Plugin kind for registering custom Material Graph node types (e.g.
  # `garnet-editor-terrain` adding terrain splat/layer nodes).
  @[PluginKind(mode: "materials")]
  abstract class MaterialNode < EditorPlugin
    abstract def nodes : Array(SceneData::MaterialGraphNodes::NodeSpec)
  end

  # Plugin kind for registering custom Material Graph output domains.
  @[PluginKind(mode: "materials")]
  abstract class MaterialDomain < EditorPlugin
    abstract def domains : Array(SceneData::MaterialGraphNodes::DomainSpec)
  end

  # Plugin kind for contributing extra 3D preview shapes to Materials mode.
  @[PluginKind(mode: "materials")]
  abstract class PreviewShape < EditorPlugin
    record Entry, id : Symbol, label : String, mesh : Graphics::Mesh3D

    abstract def shapes : Array(Entry)
  end
end
