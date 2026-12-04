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
    sync_material_graph_schemas(session)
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
    if phys = material.physical
      write_physical_values(values, phys)
    end
    values
  end

  private def self.write_physical_values(values : D::Registry::Values, phys : Garnet::Graphics::PhysicalMaterial3D) : Nil
    values["metallic"] = JSON::Any.new(phys.metallic.to_f64.round(4)) unless phys.metallic == 0_f32
    values["roughness"] = JSON::Any.new(phys.roughness.to_f64.round(4)) unless phys.roughness == 0.5_f32
    write_emission_values(values, phys.emission)
    values["normal_scale"] = JSON::Any.new(phys.normal_scale.to_f64.round(4)) unless phys.normal_scale == 1_f32
    values["occlusion_strength"] = JSON::Any.new(phys.occlusion_strength.to_f64.round(4)) unless phys.occlusion_strength == 1_f32
    write_map_uv_sets(values, phys)
  end

  private def self.write_emission_values(values : D::Registry::Values, em : Garnet::Color) : Nil
    return unless em.red > 0_f32 || em.green > 0_f32 || em.blue > 0_f32
    max_c = {em.red, em.green, em.blue}.max
    scale = max_c > 1_f32 ? max_c : 1_f32
    values["emission"] = JSON::Any.new([em.red / scale, em.green / scale, em.blue / scale, 1_f32].map { |channel| JSON::Any.new(channel.to_f64.round(4)) })
    values["emission_strength"] = JSON::Any.new(max_c.to_f64.round(4)) if max_c > 1_f32
  end

  private def self.write_map_uv_sets(values : D::Registry::Values, phys : Garnet::Graphics::PhysicalMaterial3D) : Nil
    {
      {"normal_uv_set", phys.normal_map},
      {"orm_uv_set", phys.metallic_roughness_map},
      {"occlusion_uv_set", phys.occlusion_map},
      {"emissive_uv_set", phys.emissive_map},
    }.each do |(key, map)|
      map.try { |entry| values[key] = JSON::Any.new(entry.uv_set.to_i64) unless entry.uv_set == 0 }
    end
  end

  # Keeps dynamic `garnet.material_asset.<graph>` schemas synchronized with
  # live open `.matgraph.json` and `.slang` documents.
  protected def sync_material_graph_schemas(session : ProjectSession) : Nil
    session.database.entries(D::MaterialGraphDocument::KIND).each do |entry|
      open = session.open_document?(entry.reference)
      doc = open.try(&.asset_document.as?(D::MaterialGraphDocument))
      next unless doc
      compiled = D::MaterialGraphCompiler.compile(doc, id: entry.reference)
      D::MaterialAssets.register_graph_schema(session.registry, entry.reference, compiled.schema_fields,
        label: "#{entry.reference} Material")
    end
    session.database.entries(D::ShaderDocument::KIND).each do |entry|
      open = session.open_document?(entry.reference)
      doc = open.try(&.asset_document.as?(D::ShaderDocument))
      next unless doc
      compiled = D::MaterialGraphCompiler.compile_slang(doc.source, id: entry.reference, domain: doc.domain)
      D::MaterialAssets.register_graph_schema(session.registry, entry.reference, compiled.schema_fields,
        label: "#{entry.reference} Shader Material")
    end
  end

  # Compiles a `.matgraph.json`, `.slang`, or `.material.json` asset for MCP
  # (`compile_material`) and the editor UI.
  def compile_material_asset(asset : String) : D::MaterialGraphCompiler::CompileResult
    session = asset_session
    entry = session.database.entry(asset)
    case entry.kind
    when D::MaterialGraphDocument::KIND
      doc = session.document(entry.reference).asset_document.as(D::MaterialGraphDocument)
      compiled = D::MaterialGraphCompiler.compile(doc, id: entry.reference)
      D::MaterialAssets.register_graph_schema(session.registry, entry.reference, compiled.schema_fields,
        label: "#{entry.reference} Material")
      compiled
    when D::ShaderDocument::KIND
      doc = session.document(entry.reference).asset_document.as(D::ShaderDocument)
      compiled = D::MaterialGraphCompiler.compile_slang(doc.source, id: entry.reference, domain: doc.domain)
      D::MaterialAssets.register_graph_schema(session.registry, entry.reference, compiled.schema_fields,
        label: "#{entry.reference} Shader Material")
      compiled
    when D::MaterialAssets::KIND
      file = session.data(entry.reference)
      schema_id = file.document.schema.id
      if schema_id.starts_with?(D::MaterialAssets::PREFIX)
        target = schema_id.lchop(D::MaterialAssets::PREFIX)
        if session.database.entry?(target)
          return compile_material_asset(target)
        end
      end
      synth = D::MaterialGraphDocument.blank("surface")
      D::MaterialGraphCompiler.compile(synth, id: entry.reference)
    else
      raise ArgumentError.new("#{asset} (kind #{entry.kind}) cannot be compiled as a material or shader")
    end
  end

  # Renders a material or material graph preview to PNG bytes and its image
  # dimensions for MCP (`render_material_preview`).
  def render_material_preview_asset(asset : String, *, shape : Symbol = :sphere,
                                    lighting : Symbol = :studio, debug_view : Symbol = :lit,
                                    size : Int32 = 160) : Tuple(Bytes, Int32, Int32)
    session = asset_session
    entry = session.database.entry(asset)
    alu = 18
    material = case entry.kind
               when D::MaterialAssets::KIND
                 sync_materials
                 @material_library[entry.reference]? || begin
                   file = session.data(entry.reference)
                   D::MaterialAssets.build(session.registry, file.document.schema.id, file.document.resolved)
                 end
               when D::MaterialGraphDocument::KIND
                 doc = session.document(entry.reference).asset_document.as(D::MaterialGraphDocument)
                 alu = D::MaterialGraphCompiler.compile(doc, id: entry.reference).stats.alu_estimate
                 D::MaterialGraphPreview.preview_material(doc)
               when D::ShaderDocument::KIND
                 doc = session.document(entry.reference).asset_document.as(D::ShaderDocument)
                 alu = D::MaterialGraphCompiler.compile_slang(doc.source, id: entry.reference, domain: doc.domain).stats.alu_estimate
                 Garnet::Graphics::Material3D.new(physical: Garnet::Graphics::PhysicalMaterial3D.new(0.1_f32, 0.45_f32))
               else
                 raise ArgumentError.new("#{asset} (kind #{entry.kind}) cannot be previewed as a material")
               end
    clamped = size.clamp(16, 1024)
    image = D::MaterialAssets.preview(material, shape: shape, size: clamped,
      lighting: lighting, debug_view: debug_view, alu_estimate: alu)
    {D::MaterialAssets.encode_png(image), image.width, image.height}
  end
end
