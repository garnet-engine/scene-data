require "./material_build"
require "./workspace"

# Material assets in the editor: they are edited as data assets (Data
# mode, `get_data`, `apply_operations`), and every edit reaches the scene
# view and Preview on the next frame through the world's
# `Scene::MaterialLibrary3D`. Extract Materials turns a placed model's
# materials into assets its node uses.
class Garnet::Editor::Workspace
  @material_library = Garnet::Scene::MaterialLibrary3D.new
  getter canvas_library = Garnet::Scene::MaterialLibrary2D.new
  @materials_seen : UInt64?
  @animation_library = D::AnimationLibrary.new
  @animations_seen : UInt64?
  # Keep disk snapshots separate from open drafts, so closing a document
  # without saving always restores the last imported asset.
  @disk_clips = {} of String => Garnet::Animation::PropertyClip
  @disk_graphs = {} of String => Garnet::Animation::AnimationGraph
  @rig_database_key : UInt64?
  # The registry the library was last published from. Compared by
  # identity: an `object_id` in the key could match a new registry that
  # reuses a collected one's address.
  @materials_registry : D::Registry?
  @pending_material_slots : Tuple(String, String, Array(String))?

  # The library the scene view and Preview draw `garnet.material3d` with.
  def material_library : Garnet::Scene::MaterialLibrary3D
    @material_library
  end

  # The library Preview worlds evaluate `garnet.animator` components against.
  def animation_library : D::AnimationLibrary
    @animation_library
  end

  def self.material_sources(session : ProjectSession) : Hash(String, String)
    open_ids = session.data_ids
    session.database.entries(D::MaterialAssets::KIND).to_h do |entry|
      id = entry.reference
      source = open_ids.includes?(id) ? session.data(id).document.to_json : File.read(session.artifact(id).path)
      {id, source}
    end
  end

  # Publishes the project's animation clips and state machines (including
  # unsaved edits in open documents) into `#animation_library` whenever one
  # changes, and ensures the running Preview world uses it.
  protected def sync_animations : Nil
    @world.resource(D::AnimationLibrary) { @animation_library }
    viewport.game.try(&.root.world).try &.resource(D::AnimationLibrary) { @animation_library }
    session = @project_session || return
    edited = session.document_ids.compact_map do |id|
      doc = session.open_document?(id).try(&.document)
      {id, doc.revision} if doc.is_a?(D::AnimClipDocument) || doc.is_a?(D::AnimGraphDocument)
    end
    key = {session.database.object_id, session.database.revision, edited}.hash
    return if key == @animations_seen
    @animations_seen = key
    database_key = {session.database.object_id, session.database.revision}.hash
    if @rig_database_key != database_key
      @rig_database_key = database_key
      @disk_clips.clear
      @disk_graphs.clear
      @animation_library.rig_source(session.project.root) do |id|
        session.project.resolve_asset_file?(session.database.entry?(id).try(&.path) || id)
      end
    end
    clips = session.database.entries(D::AnimClipDocument::KIND)
    graphs = session.database.entries(D::AnimGraphDocument::KIND)
    @animation_library.replace_documents do
      clips.each do |entry|
        doc = session.open_document?(entry.reference).try(&.document).as?(D::AnimClipDocument)
        clip = if doc
                 @disk_clips.delete(entry.reference)
                 doc.clip
               else
                 @disk_clips[entry.reference] ||= Garnet::Animation::PropertyClip.from_json(File.read(File.join(session.database.root, entry.path)))
               end
        @animation_library.register_clip(entry.reference, clip, path: entry.path)
      rescue error : Exception
        log("Animation #{entry.reference} isn't loaded: #{error.message}")
      end
      graphs.each do |entry|
        doc = session.open_document?(entry.reference).try(&.document).as?(D::AnimGraphDocument)
        graph = if doc
                  @disk_graphs.delete(entry.reference)
                  doc.graph
                else
                  @disk_graphs[entry.reference] ||= Garnet::Animation::AnimationGraph.from_json(File.read(File.join(session.database.root, entry.path)))
                end
        @animation_library.register_graph(entry.reference, graph, path: entry.path)
      rescue error : Exception
        log("Animation #{entry.reference} isn't loaded: #{error.message}")
      end
    end
  rescue error : IO::Error | KeyError | ArgumentError
    report(error)
  end

  # Opens *node_id*'s `garnet.animator` asset (graph or clip) in Animation mode,
  # carrying over the node's model and component schemas/values so any of its
  # properties can be animated directly.
  def open_node_in_animation(node_id : String) : Nil
    return unless @plugins.mode?("animation")
    anim = @plugins.mode("animation").mode.as?(E::AnimationMode) || return
    graph_ref = document.property?(node_id, D::AnimatorData::TYPE, "graph").try(&.as_s?).try(&.presence)
    clip_ref = document.property?(node_id, D::AnimatorData::TYPE, "clip").try(&.as_s?).try(&.presence)
    components = {} of String => D::Registry::Values
    document.component_types(node_id).each do |comp_id|
      next if comp_id == D::AnimatorData::TYPE
      schema = @registry.schema?(comp_id) || next
      vals = D::Registry::Values.new
      schema.fields.each do |field|
        if v = document.property?(node_id, comp_id, field.key)
          vals[field.key] = v
        elsif d = field.default
          vals[field.key] = d
        end
      end
      components[comp_id] = vals
    end
    model_ref = components["garnet.model3d"]?.try(&.["asset"]?.try(&.as_s?)).try(&.presence)
    node_label = document.nodes.find(&.id.==(node_id)).try { |node| node.name || node.id } || node_id
    anim.load_target_node(node_label, model_ref, components)
    if target_ref = graph_ref || clip_ref
      anim.open_asset(target_ref)
    end
    set_mode("animation", switch: true)
  end

  # Publishes the project's material assets (unsaved edits included) into
  # `#material_library` when one changed, and makes sure the scene view's
  # and Preview's worlds draw with it.
  protected def sync_materials : Nil
    @world.resource(Garnet::Scene::MaterialLibrary3D) { @material_library }
    @world.resource(Garnet::Scene::MaterialLibrary2D) { @canvas_library }
    if game = viewport.game.try(&.root.world)
      game.resource(Garnet::Scene::MaterialLibrary3D) { @material_library }
      game.resource(Garnet::Scene::MaterialLibrary2D) { @canvas_library }
    end
    session = @project_session || return
    sync_material_graph_schemas(session)
    ids = session.database.entries(D::MaterialAssets::KIND).map(&.reference)
    open = session.data_ids
    key = {@material_build_revision, ids, ids.map { |id| open.includes?(id) ? session.data(id).document.revision : 0_u64 },
           ids.map { |id| session.artifact(id).revision }}.hash
    return if key == @materials_seen && session.registry.same?(@materials_registry)
    @materials_seen = key
    @materials_registry = session.registry
    sources = Workspace.material_sources(session)
    previous = @canvas_library.ids
    D::MaterialAssets.publish(session.registry, sources, @material_library, @canvas_library).each do |id, error|
      log("Material #{id}: #{error.message}")
    end
    @inspector_dirty = true unless previous == @canvas_library.ids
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

  @material_function_stamp : UInt64?
  @material_build_revision = 0_u64
  @material_sources_seen = {} of String => Tuple(UInt64, UInt64)
  @material_builds = {} of String => Tuple(UInt64, UInt64, D::MaterialGraphCompiler::CompileResult)

  protected def sync_material_graph_schemas(session : ProjectSession) : Nil
    stamp = session.database.entries(D::MaterialFunctionDocument::KIND).map do |entry|
      {entry.reference, entry.revision, session.open_document?(entry.reference).try(&.asset_document.revision)}
    end.hash
    if @material_function_stamp != stamp || !session.registry.same?(@materials_registry)
      @material_function_stamp = stamp
      @material_sources_seen.clear
      @material_builds.clear
    end
    {D::MaterialGraphDocument::KIND, D::ShaderDocument::KIND}.each do |kind|
      session.database.entries(kind).each do |entry|
        doc = session.open_document?(entry.reference).try(&.asset_document) || next
        key = {doc.object_id, doc.revision}
        next if @material_sources_seen[entry.reference]? == key
        @material_sources_seen[entry.reference] = key
        compile_material_asset(entry.reference, native: false)
      end
    end
  end

  # Compiles a `.matgraph.json`, `.slang`, or `.material.json` asset for MCP
  # (`compile_material`) and the editor UI.
  def compile_material_asset(asset : String, *, native : Bool = true) : D::MaterialGraphCompiler::CompileResult
    session = asset_session
    entry = session.database.entry(asset)
    ref = entry.reference
    doc = session.document(ref).asset_document
    if doc.is_a?(D::DataDocument)
      target = doc.schema.id.lchop(D::MaterialAssets::PREFIX)
      source = session.database.entry?(target)
      unless source && source.kind.in?(D::MaterialGraphDocument::KIND, D::ShaderDocument::KIND)
        raise ArgumentError.new("This material uses a built-in program")
      end
      return compile_material_asset(target, native: native)
    end
    return analyze_for_preview(doc, ref, session.registry) unless native
    result = analyze_material(doc, ref)
    if home = MaterialBuild.home
      Garnet::Editor::MaterialBuild.compile(result, session.registry, home)
    end
    publish_analysis(doc, ref, result, session.registry)
  end

  private def analyze_for_preview(doc, ref, registry)
    cached = @material_builds[ref]?
    return cached[2] if cached && cached[0] == doc.object_id && cached[1] == doc.revision
    result = analyze_material(doc, ref)
    # A layout edit has a new document revision but identical shader inputs.
    # Keep fresh diagnostics without running Slang or republishing instances.
    if cached && cached[0] == doc.object_id && reusable_program?(cached[2], result, registry)
      result.backends.replace(cached[2].backends)
      result.compiled_stages.replace(cached[2].compiled_stages)
      result.target_sources.merge!(cached[2].target_sources)
      result.target_bytes.merge!(cached[2].target_bytes)
      @material_builds[ref] = {doc.object_id, doc.revision, result}
      return result
    end
    publish_analysis(doc, ref, result, registry)
  end

  private def reusable_program?(previous, result, registry) : Bool
    result.ok? && previous.ok? && previous.backends.all?(&.ok) &&
      registry.material_programs.has_key?(D::MaterialAssets::PREFIX + result.id) &&
      D::MaterialProgram.stage_key(previous) == D::MaterialProgram.stage_key(result) &&
      previous.schema_fields == result.schema_fields
  end

  private def publish_analysis(doc, ref, result, registry)
    if result.ok? && !registry.material_programs.has_key?(D::MaterialAssets::PREFIX + ref)
      D::MaterialAssets.register_graph_schema(registry, ref, result.schema_fields, render_defaults: result.render_defaults)
    end
    @material_build_revision &+= 1
    @material_builds[ref] = {doc.object_id, doc.revision, result}
    result
  end

  # The worker owns a fresh result and registry. Only the main thread can
  # publish them, and only while the source snapshot is still current.
  def queue_material_build(ref : String, snapshot : D::MaterialGraphCompiler::CompileResult, home : String, &done : ->) : Nil
    session = asset_session
    registry = session.registry
    doc = session.document(ref).asset_document
    revision = doc.revision
    result = analyze_material(doc, ref)
    schema = D::MaterialAssets::PREFIX + ref
    job = job_runner.submit("Compile #{ref}", category: "materials") do |_progress|
      scratch = D::Registry.new
      MaterialBuild.compile(result, scratch, home)
      {scratch.material_programs[schema]?, scratch.material_canvases[schema]?, scratch.material_vertices[schema]?}
    end
    job.on_success do |built|
      program, canvas, vertex = built
      next unless session.same?(@project_session) && registry.same?(session.registry)
      next unless session.open_document?(ref).try(&.asset_document.same?(doc)) && revision == doc.revision
      next unless @material_builds[ref]?.try(&.[2].same?(snapshot))
      if program
        D::MaterialAssets.register_graph_schema(registry, ref, result.schema_fields, render_defaults: result.render_defaults)
        registry.material_samplers[schema] = result.textures
        registry.install_material_program(schema, program, canvas, vertex: vertex, animated: result.canvas_animated?)
      end
      @material_builds[ref] = {doc.object_id, revision, result}
      @material_build_revision &+= 1
    end
    job.on_failure { |error| report(error) }
    job.on_finish { done.call }
  end

  # Compilation, thumbnails and MCP previews must see the same live documents.
  def material_functions(doc) : D::MaterialGraphPreview::Functions
    functions = D::MaterialGraphPreview::Functions.new
    return functions unless doc.nodes.values.any?(&.type.==("function_call"))
    session = asset_session
    session.database.entries(D::MaterialFunctionDocument::KIND).each do |entry|
      fn = session.document(entry.reference).asset_document.as(D::MaterialFunctionDocument)
      functions[entry.path] = functions[entry.reference] = fn
    end
    functions
  end

  private def analyze_material(doc, ref)
    case doc
    when D::MaterialGraphDocument
      D::MaterialGraphCompiler.compile(doc, id: ref, functions: material_functions(doc))
    when D::ShaderDocument
      D::MaterialGraphCompiler.compile_slang(doc.source, id: ref, domain: doc.domain)
    else
      raise ArgumentError.new("Choose a graph or a shader")
    end
  end

  # Renders a material or material graph preview to PNG bytes and its image
  # dimensions for MCP (`render_material_preview`).
  def render_material_preview_asset(asset : String, *, shape : Symbol = :sphere,
                                    lighting : Symbol = :studio, debug_view : Symbol = :lit,
                                    size : Int32 = 160) : Tuple(Bytes, Int32, Int32)
    session = asset_session
    entry = session.database.entry(asset)
    if entry.kind == D::MaterialAssets::KIND
      sync_material_graph_schemas(session)
      resolver = D::MaterialAssets::Resolver.new(session.registry, Workspace.material_sources(session))
      schema, values = resolver.resolve(entry.reference)
      material = D::MaterialAssets.build(session.registry, schema, values)
      source = session.database.entry?(schema.lchop(D::MaterialAssets::PREFIX)) if schema.starts_with?(D::MaterialAssets::PREFIX)
    else
      source = entry
    end
    alu = 18
    if source && source.kind == D::MaterialGraphDocument::KIND
      ref = source.reference
      doc = session.document(ref).asset_document.as(D::MaterialGraphDocument)
      functions = material_functions(doc)
      alu = D::MaterialGraphCompiler.compile(doc, id: ref, functions: functions).stats.alu_estimate if debug_view == :complexity
      material ||= D::MaterialGraphPreview.mesh_defaults(doc)
      surface = D::MaterialGraphPreview::Surface.new(doc, debug_view, functions: functions, values: values,
        textures: D::MaterialGraphPreview::TextureCache.new(session.registry.material_textures))
    elsif source && source.kind == D::ShaderDocument::KIND
      raise ArgumentError.new("Slang previews require the editor GPU viewport")
    end
    raise ArgumentError.new("#{asset} (kind #{entry.kind}) cannot be previewed as a material") unless material
    clamped = size.clamp(16, 1024)
    image = D::MaterialAssets.preview(material, shape: shape, size: clamped,
      lighting: lighting, debug_view: debug_view, alu_estimate: alu, surface: surface)
    {D::MaterialAssets.encode_png(image), image.width, image.height}
  end
end
