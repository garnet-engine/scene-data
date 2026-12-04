require "./workspace"

# Material assets in the editor: they are edited as data assets (Data
# mode, `get_data`, `apply_operations`), and every edit reaches the scene
# view and Preview on the next frame through the world's
# `Scene::MaterialLibrary3D`. Extract Materials turns a placed model's
# materials into assets its node uses.
class Garnet::Editor::Workspace
  @material_library = Garnet::Scene::MaterialLibrary3D.new
  @materials_seen : UInt64?
  # The registry the library was last published from. Compared by
  # identity: an `object_id` in the key could match a new registry that
  # reuses a collected one's address.
  @materials_registry : D::Registry?
  @pending_material_slots : Tuple(String, String, Array(String))?

  # The library the scene view and Preview draw `garnet.material3d` with.
  def material_library : Garnet::Scene::MaterialLibrary3D
    @material_library
  end

  # Publishes the project's material assets (unsaved edits included) into
  # `#material_library` when one changed, and makes sure the scene view's
  # and Preview's worlds draw with it.
  protected def sync_materials : Nil
    @world.resource(Garnet::Scene::MaterialLibrary3D) { @material_library }
    viewport.game.try(&.root.world).try &.resource(Garnet::Scene::MaterialLibrary3D) { @material_library }
    session = @project_session || return
    ids = session.database.entries(D::MaterialAssets::KIND).map(&.reference)
    open = session.data_ids
    key = {ids, ids.map { |id| open.includes?(id) ? session.data(id).document.revision : 0_u64 },
           ids.map { |id| session.artifact(id).revision }}.hash
    return if key == @materials_seen && session.registry.same?(@materials_registry)
    @materials_seen = key
    @materials_registry = session.registry
    sources = ids.to_h { |id| {id, open.includes?(id) ? session.data(id).document.to_json : File.read(session.artifact(id).path)} }
    D::MaterialAssets.publish(session.registry, sources, @material_library).each do |id, error|
      log("Material #{id} isn't drawn: #{error.message}")
    end
  rescue error : IO::Error | KeyError | ArgumentError
    report(error)
  end

  # Turns the distinct materials of node *id*'s meshes in the scene view
  # into material assets under *folder* of the asset root, named after the
  # node, and gives the node a `garnet.material3d` using them, one slot per
  # mesh. Saves the open scenes first, since tracking new assets reimports.
  # Returns the new material IDs.
  def extract_materials(id : String? = selection, folder : String = "materials") : Array(String)
    node = id || raise ArgumentError.new("Select a node with meshes to extract its materials")
    session = @project_session || raise ArgumentError.new("Extracting materials needs a project")
    materials = document.preview[node]?.try { |entity| Workspace.mesh_materials(entity) } || [] of Garnet::Graphics::Material3D
    raise ArgumentError.new("#{node} has no loaded meshes to take materials from") if materials.empty?
    session.save_all
    distinct = [] of Garnet::Graphics::Material3D
    slots = [] of String
    base = node.gsub(/[^A-Za-z0-9_.-]/, "-")
    created = [] of String
    materials.each do |material|
      index = distinct.index(material) || begin
        distinct << material
        material_id = "#{base}.#{distinct.size}"
        session.write_material(material_id, File.join(folder, "#{base}-#{distinct.size}.material"), Workspace.material_values(material))
        created << material_id
        distinct.size - 1
      end
      slots << "#{base}.#{index + 1}"
    end
    session.refresh
    @pending_material_slots = {session.active_id, node, slots}
    log("Extracted #{created.size} material#{created.size == 1 ? "" : "s"} from #{node}")
    created
  end

  # Gives the node of a finished extraction its `garnet.material3d` once the
  # new material assets are imported.
  protected def apply_pending_material_slots : Nil
    scene, node, slots = @pending_material_slots || return
    session = @project_session || return
    return if session.refreshing?
    @pending_material_slots = nil
    return unless session.active_id == scene && document.preview[node]?
    type = D::MaterialAssets::MaterialComponent::ID
    operation = if document.component_types(node).includes?(type)
                  D::Operation.set(node, type, "slots", JSON::Any.new(slots.map { |slot| JSON::Any.new(slot) }))
                else
                  D::Operation.add_component(node, type, {"slots" => JSON::Any.new(slots.map { |slot| JSON::Any.new(slot) })})
                end
    document.apply(operation)
  end

  # The materials of *entity*'s meshes in draw order: its `Drawables3D`
  # (such as a loaded model) or its `MeshDrawable3D`.
  def self.mesh_materials(entity : Garnet::Entity) : Array(Garnet::Graphics::Material3D)
    materials = [] of Garnet::Graphics::Material3D
    if draws = entity[Garnet::Scene::Components::Drawables3D]?
      draws.each { |draw| materials << draw.material }
    elsif mesh = entity[Garnet::Scene::Components::MeshDrawable3D]?
      materials << mesh.material
    end
    materials
  end

  # The Extract Materials button for a node whose meshes are loaded.
  private def material_actions(id : String) : Nil
    return unless @project_session && document.preview[id]?.try { |entity| !Workspace.mesh_materials(entity).empty? }
    @inspector << button("Extract Materials", variant: :quiet, test_id: "extract-materials") { extract_materials(id) }
  end

  # The standard material schema values that reproduce *material*'s look.
  def self.material_values(material : Garnet::Graphics::Material3D) : D::Registry::Values
    tint = material.tint
    values = D::Registry::Values.new
    values["tint"] = JSON::Any.new([tint.red, tint.green, tint.blue, tint.alpha].map { |channel| JSON::Any.new(channel.to_f64.round(4)) })
    alpha = D::MaterialAssets::ALPHA.key_for?(material.alpha)
    values["alpha"] = JSON::Any.new(alpha) if alpha && alpha != "opaque"
    values["cutoff"] = JSON::Any.new(material.cutoff.to_f64.round(4)) unless material.cutoff == 0.5_f32
    values["unlit"] = JSON::Any.new(true) if material.unlit?
    values["double_sided"] = JSON::Any.new(false) unless material.double_sided?
    values["casts_shadow"] = JSON::Any.new(false) unless material.casts_shadow?
    values["uv_set"] = JSON::Any.new(material.uv_set.to_i64) unless material.uv_set == 0
    values
  end
end
