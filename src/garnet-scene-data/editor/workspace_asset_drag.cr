# Assets dragged in from other panels (see `Editor::AssetDrag`): scenes and
# models dropped on the Scenes viewport or a hierarchy row, an asset dropped
# on a matching reference field, mode tabs that open under a drag, the drag's
# label beside the pointer, and files dropped from the OS where no panel
# takes them.
class Garnet::Editor::Workspace
  # Components assigned to dropped 3D sounds and models.
  AUDIO_LOOP_COMPONENT = "garnet.audio_loop3d"
  MODEL_COMPONENT      = E::StagePreviewer::MODEL_COMPONENT

  # The drag in progress, if any; the host passes its router's
  # (`UI::Router#drag`), and the workspace draws its label beside the pointer.
  property drag_session : Proc(U::DragSession?)?

  @drag_label : Entity?
  @drag_shown : Tuple(String, Float32, Float32)?

  # Offer only drops that the project's component registry can build.
  def placeable_kinds : Array(String)
    kinds = ["scene"]
    kinds << "sound" if @registry.schema?(AUDIO_LOOP_COMPONENT) && @registry.schema?(E::Transform::TYPE)
    kinds << "model" if @registry.schemas.any?(&.id.==(MODEL_COMPONENT))
    kinds
  end

  # A sprite keeps its animated atlas frame. A mesh assignment replaces all
  # per-draw slots in the same undo step. Subtree effects are always explicit.
  def assign_material(node : String, reference : String, *, post_process : Bool = false) : Nil
    entry = asset_session.database.entry(reference)
    raise ArgumentError.new("Select a material asset") unless entry.kind == D::MaterialAssets::KIND
    raise ArgumentError.new("Select a node in the active scene") if foreign_node(node) || !document.preview[node]?
    type = material_target_type(node, entry.reference, post_process)
    value = JSON::Any.new(entry.reference)
    if document.component_types(node).includes?(type)
      ops = [D::Operation.set(node, type, "material", value)]
      if type == D::MaterialAssets::MaterialComponent::ID
        ops << D::Operation.set(node, type, "slots", JSON::Any.new([] of JSON::Any))
      end
      document.apply(ops)
    else
      document.apply(D::Operation.add_component(node, type, {"material" => value}))
    end
    log("Applied #{entry.reference} to #{node}")
  end

  private def check_projector_material(reference)
    sync_materials
    shared = material_library[reference]?
    # Uncompiled graphs also have no program. Only accept that fallback
    # for assets authored with the standard PBR schema.
    if shared && Garnet::Scene::MaterialLibrary3D.projectable?(shared)
      return if shared.program || asset_session.data(reference).document.schema.id == D::MaterialAssets::STANDARD
    end
    raise ArgumentError.new("Choose a standard PBR material or a compiled Decal graph for a projector")
  end

  private def material_target_type(node, reference, post_process)
    entity = document.preview[node]
    return canvas_target(reference, D::Standard2D::PostProcess::ID) if post_process
    if entity[Garnet::Scene::Components::Camera3D]?
      return canvas_target(reference, D::Standard3D::CameraMaterial3D::ID)
    end
    if entity[Garnet::Scene::Components::Decal3D]?
      check_projector_material(reference)
      return D::MaterialAssets::MaterialComponent::ID
    end
    # Stopped emitters have no drawables until they resume.
    return D::MaterialAssets::MaterialComponent::ID if entity[Garnet::Scene::Components::ParticleEmitter3D]?
    # Terrain drawables may still be on the worker when an asset is dropped.
    return D::MaterialAssets::MaterialComponent::ID if entity[Garnet::Scene::Components::Terrain3D]?
    sprite = entity[G::Components::Sprite]?
    if (!sprite || !viewport.view2d?) && !Workspace.mesh_materials(entity).empty?
      return D::MaterialAssets::MaterialComponent::ID
    end
    raise ArgumentError.new("Select a 3D camera, particle emitter, sprite, mesh, terrain or projected decal in the active scene") unless sprite
    canvas_target(reference, D::Standard2D::SpriteMaterial::ID)
  end

  private def canvas_target(reference, type)
    sync_materials
    unless @canvas_library.ids.includes?(reference)
      raise ArgumentError.new("Choose a compiled Sprite or Post-Process material")
    end
    if type == D::Standard3D::CameraMaterial3D::ID && (sprite = @canvas_library[reference]?)
      type = D::Standard3D::SkyMaterial3D::ID if Garnet::Scene::Components::SkyMaterial3D.basis_field(sprite.pass.fragment)
    end
    raise ArgumentError.new("This project has no #{type} component") unless @registry.schema?(type)
    type
  end

  # Places the assets *payload* drags under node *parent* (the scene root
  # when nil) at *point*, as one undoable edit. Returns the new node ids.
  def drop_assets(payload : U::DragPayload, parent : String? = nil, point : V = V.new) : Array(String)
    entries = E::AssetDrag.entries(@project_session.try(&.database), payload)
    if parent && entries.size == 1 && entries.first.kind == D::MaterialAssets::KIND
      assign_material(parent, entries.first.reference)
      return [parent]
    end
    kinds = placeable_kinds
    entries.select! { |entry| kinds.includes?(entry.kind) }
    return [] of String if entries.empty?
    under = parent || document.nodes.first.id
    ids = entries.map { |entry| fresh_id(entry.reference.split('.').last.gsub(/[^a-zA-Z0-9_-]/, "-")) }
    structure do |draft|
      entries.zip(ids) { |entry, id| place_dropped(draft, under, id, entry, point) }
    end
    select_nodes(ids)
    log("Placed #{entries.map(&.reference).join(", ")}")
    ids
  end

  private def place_dropped(draft : D::Draft, parent : String, id : String, entry : Content::AssetDatabase::Entry, point : V) : Nil
    if entry.kind == "scene"
      draft.instantiate(parent, id, entry.reference)
      if draft.component_types(id).includes?(E::Transform::TYPE) && (source = draft.override_origin(id))
        E::Transform::POSITION.each_with_index do |key, index|
          draft.set_override(id, source[1], E::Transform::TYPE, key, JSON::Any.new(point[index].to_f64))
        end
      end
    else
      draft.append(parent, id)
      draft.rename(id, File.basename(entry.path))
      draft.add_component(id, E::Transform::BINDING, E::Transform.new(position: point))
      if entry.kind == "sound"
        draft.add_component(id, AUDIO_LOOP_COMPONENT, {"sound" => JSON::Any.new(entry.reference)})
      else
        draft.add_component(id, MODEL_COMPONENT, {"asset" => JSON::Any.new(entry.reference)})
      end
    end
  end

  # Whether hierarchy row *row* takes *payload*: a node of the open scene.
  protected def tree_accepts_assets?(row : E::TreeRow, payload : U::DragPayload) : Bool
    return false if row.header || foreign_node(row.key)
    kinds = placeable_kinds
    entries = E::AssetDrag.entries(@project_session.try(&.database), payload)
    if entries.size == 1 && entries.first.kind == D::MaterialAssets::KIND
      return !Workspace.mesh_materials(document.preview[row.key]).empty?
    end
    !entries.empty? && entries.all? { |entry| kinds.includes?(entry.kind) }
  end

  # Adds files dropped from the OS (*paths*) to the project's asset root,
  # imported by the next refresh. Returns the new asset paths.
  def drop_files(paths : Array(String)) : Array(String)
    return [] of String if paths.empty? || @project_session.nil?
    operation = JSON::Any.new({"op" => JSON::Any.new("add_files"), "folder" => JSON::Any.new(""),
                               "files" => JSON::Any.new(paths.map { |path| JSON::Any.new(path) })})
    label = paths.size == 1 ? File.basename(paths.first) : "#{paths.size} files"
    added = mode_context.asset_operations.apply([operation], label: "Add #{label}").first["paths"].as_a.map(&.as_s)
    log("Added #{added.join(", ")}")
    added
  end

  # Drops onto the Scenes viewport place dragged scenes, sounds and models where
  # they land.
  private def wire_viewport_drops : Nil
    panel = viewport.scene_panel
    panel << U::Droppable.new([E::AssetDrag::ASSETS], ->(payload : U::DragPayload) {
      kinds = placeable_kinds
      entries = E::AssetDrag.entries(@project_session.try(&.database), payload)
      (entries.size == 1 && entries.first.kind == D::MaterialAssets::KIND) ||
      !entries.empty? && entries.all? { |entry| kinds.includes?(entry.kind) }
    })
    panel << U::Interactive.new unless panel[U::Interactive]?
    panel[U::Interactive].state.on(:drop) do |event|
      payload = event.payload || next
      entries = E::AssetDrag.entries(@project_session.try(&.database), payload)
      if entries.size == 1 && entries.first.kind == D::MaterialAssets::KIND
        if target = viewport.material_target(event.x, event.y)
          event.defer { command { assign_material(target, entries.first.reference) } }
        else
          log("Drop the material on an unlocked sprite, mesh, terrain or projected decal")
        end
        next
      end
      point = viewport.drop_point(event.x, event.y) || V.new
      event.defer { command { drop_assets(payload, nil, point) } }
    end
  end

  # A reference field takes one dragged asset of its kind.
  private def wire_reference_drop(row : Entity, property : E::Property, kind : String) : Nil
    session = @project_session || return
    row << U::Droppable.new([E::AssetDrag::ASSETS], E::AssetDrag.accepts(-> { session.database.as(Content::AssetDatabase?) }, [kind], single: true))
    row << U::Interactive.new unless row[U::Interactive]?
    row[U::Interactive].state.on(:drop) do |event|
      payload = event.payload || next
      entry = E::AssetDrag.entries(session.database, payload).first? || next
      event.defer { command { submit_property(property, JSON::Any.new(entry.reference)) } }
    end
  end

  # A mode's tab opens its mode when a drag enters it, so a drag can cross
  # modes (spring-loaded tabs). It never takes the drop itself.
  private def wire_mode_tab_drop(tab : Entity, id : String) : Nil
    tab << U::Droppable.new([E::AssetDrag::ASSETS, E::AssetDrag::FOLDER, U::DragPayload::FILES], ->(_payload : U::DragPayload) { @mode_id != id })
    tab[U::Interactive].state.on(:drag_enter) { |event| event.defer { command { set_mode(id) } } }
  end

  # Shows the drag's label beside the pointer while a drag is in progress:
  # pointer moves only move it; a new payload relabels it.
  private def refresh_drag_label : Nil
    session = @drag_session.try(&.call)
    shown = session.try { |drag| {drag.payload.label, drag.x, drag.y} }
    return if shown == @drag_shown
    previous, @drag_shown = @drag_shown, shown
    overlay = @drag_label ||= begin
      node = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 4_f32, absolute: true)))
      node << Garnet::Scene::Components::Z.new(-3_f32)
      node << U::BoxStyle.new(fill: THEME.color(:popover), radius: 4_f32, border: U::Border.new(1_f32, :border))
      view.entity << node
      node
    end
    unless found = shown
      overlay.children.to_a.each &.kill!
      overlay << overlay[U::Style].with_display(false)
      return
    end
    text, x, y = found
    unless previous.try(&.[0]) == text && overlay.children.size > 0
      overlay.children.to_a.each &.kill!
      caption = label(text.empty? ? "Dragging" : text, size: 12_f32)
      caption << U::Semantics.new(:tooltip, caption[U::Caption].label.text, test_id: "drag-label")
      overlay << caption
    end
    overlay << overlay[U::Style].with_layout(L::Style.new(padding: 4_f32, absolute: true, x: x + 14_f32, y: y + 10_f32))
  end
end
