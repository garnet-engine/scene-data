require "./workspace"

# Placed scene instances in the editor: override indicators in the
# hierarchy and inspector, applying overrides to the source scene or
# reverting them, creating variants, and following edits of source scenes.
class Garnet::Editor::Workspace
  # The scene, nodes and asset of a `#create_prefab` waiting for its import.
  @pending_prefab : Tuple(String, Array(String), String)?

  # Copies the overrides of *id* (field *key* of component *type*, all of
  # *type*, or all of the node: see `SceneData::Operation.revert`) into the
  # source scene, saves it, and reverts them here as one undoable edit so
  # the instance inherits them. Returns the source scene asset ID.
  def apply_to_source(id : String? = selection, type : String? = nil, key : String? = nil) : String
    node = id || raise ArgumentError.new("Select an instance node to apply its overrides")
    session = @project_session || raise ArgumentError.new("Applying overrides to a source scene needs a project")
    asset, _ = document.source_edits(node, type, key)
    source = session.scene(asset)
    viewport.cancel
    document.apply_to_source(source.document, node, type, key)
    source.save
    refresh_scene_assets
    @inspector_dirty = true
    @hierarchy_dirty = true
    log("Applied #{override_scope(node, type, key)} to #{asset} and saved it")
    asset
  end

  # Drops the overrides of *id* (scoped like `#apply_to_source`) so it
  # inherits its source scene again, as one undoable edit.
  def revert_overrides(id : String? = selection, type : String? = nil, key : String? = nil) : Nil
    node = id || raise ArgumentError.new("Select an instance node to revert its overrides")
    viewport.cancel
    document.apply(D::Operation.revert(node, type, key))
    log("Reverted #{override_scope(node, type, key)}")
  end

  # Writes a variant of the scene placed as *placement*, carrying its
  # current overrides, as scene asset *id* next to the placed scene, then
  # imports it in the background. Returns the new asset path.
  def create_variant(placement : String, id : String) : String
    session = @project_session || raise ArgumentError.new("Creating a variant needs a project")
    base = document.instance_asset(placement) || raise ArgumentError.new("#{placement} is not a placed scene")
    raise ArgumentError.new("Enter an ID for the variant") if id.empty?
    path = Path.posix(session.asset_path(base)).parent.join("#{id.gsub(/[^A-Za-z0-9_.-]/, "_")}.json").to_s
    session.create_variant(id, path, base, document.instance_overrides(placement))
    log("Creating variant #{id} of #{base} at #{path}")
    path
  end

  # Makes the selected nodes (siblings, with their children) a reusable
  # scene: writes it as scene asset *id* next to the scene being edited
  # (or at asset path *path*) and imports it in the background. Once the
  # import finishes the nodes are replaced with a placement of it, as one
  # undo (see `SceneData::Document#replace_with_instance`). The open scenes
  # must be saved first. Returns the asset path.
  def create_prefab(id : String, ids : Enumerable(String) = selected_ids, path : String? = nil) : String
    session = @project_session || raise ArgumentError.new("Making a reusable scene needs a project")
    raise ArgumentError.new("Enter an ID for the reusable scene") if id.empty?
    nodes = ids.to_a
    local = id.split(/[\/.]/).last
    template = document.extract_prefab(nodes, local.empty? ? id : local)
    path ||= Path.posix(session.asset_path(session.active_id)).parent.join("#{local.gsub(/[^A-Za-z0-9_.-]/, "_")}.json").to_s
    session.create_scene_asset(id, path, template)
    @pending_prefab = {session.active_id, nodes, id}
    log("Making #{id} at #{path} from #{nodes.join(", ")}")
    path
  end

  # A scene asset ID for a reusable scene named *name*, in the namespace
  # of the scene being edited (`workshop.crate` next to `workshop.main`),
  # numbered when it is taken.
  def unused_asset_id(name : String) : String
    session = @project_session || return name
    prefix = session.active_id.rpartition('.')[0]
    stem = prefix.empty? ? name : "#{prefix}.#{name}"
    id = stem
    counter = 2
    while session.database.entry?(id)
      id = "#{stem}_#{counter}"
      counter += 1
    end
    id
  end

  # Replaces the nodes `#create_prefab` used with a placement of the new
  # scene once its import is published.
  private def finish_prefab : Nil
    scene, nodes, asset = @pending_prefab || return
    @pending_prefab = nil
    session = @project_session || return
    return unless session.active_id == scene && @registry.scene_asset_source?(asset)
    placement = document.replace_with_instance(nodes, asset)
    select_node(placement)
    log("Placed #{asset} as #{placement}")
  rescue error : D::Error
    report(error)
  end

  # Applies one change of a placed instance's (see
  # `SceneData::Document#instance_changes`) to its source scene.
  def apply_change(change : D::InstanceChange) : String
    apply_to_source(change.node, change.component, change.key)
  end

  # Reverts one change of a placed instance's.
  def revert_change(change : D::InstanceChange) : Nil
    revert_overrides(change.node, change.component, change.key)
  end

  private def override_scope(node : String, type : String?, key : String?) : String
    return "the override of #{type}.#{key} on #{node}" if type && key
    return "the overrides of #{type} on #{node}" if type
    "the overrides of #{node}"
  end

  # Publishes the open scenes' current documents as the scene assets other
  # scenes place, and re-expands the active document when one changed, so
  # edits of a source scene show in the scenes that use it.
  protected def refresh_scene_assets : Nil
    return unless session = @project_session
    session.scene_ids.each do |id|
      next unless @registry.scene_asset_source?(id)
      @registry.replace_scene_asset(id, session[id].document.to_json)
    end
    return unless document.assets_stale?
    document.refresh_assets
    viewport.sync
  rescue error : D::Error
    report(error)
  end

  # The hierarchy label of *node*: `+` marks a node an instance added and
  # `*` a source node it overrides.
  private def hierarchy_label(node : D::DocumentNode) : String
    name = node.name || node.id
    return "+ #{name}" if document.added?(node.id)
    return "#{name} *" if document.override_origin(node.id) && document.modified?(node.id)
    name
  end

  # The inspector part for a node of a placed scene: where it comes from,
  # apply and revert actions, and the nodes and components it removes.
  private def instance_inspector(id : String) : Nil
    origin = document.override_origin(id) || return
    placement = origin[0]
    asset = document.instance_asset(placement)
    modified = document.modified?(id)
    root = document.instance_asset(id)
    text = root ? "Places #{asset}" : "From #{asset}"
    @inspector << label(modified ? "#{text} (overridden)" : text, muted: !modified, size: 12_f32)
    actions = inline
    if @project_session && asset
      actions << button("Open Source Scene", test_id: "open-source") { open_scene(asset) }
      actions << button("Edit in Context", test_id: "edit-in-context") { edit_in_context(placement) }
    end
    if root ? !document.instance_overrides(id).try(&.as_h.empty?) : modified
      actions << button(root ? "Apply All" : "Apply", variant: :primary, test_id: "apply-overrides") { apply_to_source(id) }
      actions << button(root ? "Revert All" : "Revert", variant: :quiet, test_id: "revert-overrides") { revert_overrides(id) }
    end
    @inspector << actions
    document.removed_components(id).each do |type|
      removed_row("Removed #{component_name(type)}", "restore:#{type}") { revert_overrides(id, type) }
    end
    placement_inspector(id, asset) if root
  end

  # The parts of the inspector only a placement's root has.
  private def placement_inspector(id : String, asset : String?) : Nil
    document.removed_nodes(id).each do |removed|
      removed_row("Removed node #{removed}", "restore-node:#{removed}") { revert_overrides(removed) }
    end
    changes_list(id)
    placements_list(asset) if asset
    variant_form(id) if @project_session
  end

  # The other scenes that place source scene *asset*, each a button that
  # opens it.
  private def placements_list(asset : String) : Nil
    session = @project_session || return
    others = session.scenes_placing(asset).reject(&.==(session.active_id))
    return if others.empty?
    @inspector << label("Also placed in", muted: true, size: 12_f32)
    holder, row = wrapping_row(padding: 4_f32, gap: 5_f32)
    others.each do |scene|
      row << button(scene, variant: :quiet, test_id: "placed-in:#{scene}") { open_scene(scene) }
    end
    @inspector << holder
  end

  # The scene and placement a source scene is being edited in the
  # context of (see `#edit_in_context`).
  getter editing_context : Tuple(String, String)?

  # Opens the source scene of placement *placement* for editing in the
  # context of the scene being edited: the Scene view draws that scene,
  # dimmed and without the placement, around the source, lined up where
  # the placement puts it. Edits go to the source scene;
  # `#exit_context` returns to the placing scene.
  def edit_in_context(placement : String) : Nil
    session = @project_session || raise ArgumentError.new("Editing a scene in context needs a project")
    asset = document.instance_asset(placement) || raise ArgumentError.new("#{placement} is not a placed scene")
    scene = session.active_id
    context = session[scene].document
    open_scene(asset)
    @editing_context = {scene, placement}
    viewport.backdrop = WorkshopViewport::Backdrop.new(context.preview, placement)
    build_scene_tools
    log("Editing #{asset} in the context of #{scene}")
  end

  # Leaves `#edit_in_context`: returns to the placing scene with the
  # placement selected.
  def exit_context : Nil
    scene, placement = @editing_context || return
    clear_context
    open_scene(scene)
    select_node(placement) if document.preview[placement]?
  end

  # Drops the context once another scene is being edited.
  protected def sync_context : Nil
    scene, placement = @editing_context || return
    session = @project_session
    source = session.try { |open| open.scene_ids.includes?(scene) ? open[scene].document.instance_asset(placement) : nil }
    clear_context unless session && source == session.active_id
  end

  private def clear_context : Nil
    @editing_context = nil
    viewport.backdrop = nil
    build_scene_tools
  end

  # Every field and component override of placement *id*, each with its
  # own Apply and Revert.
  private def changes_list(placement : String) : Nil
    changes = document.instance_changes(placement).reject(&.kind.removed_node?)
    return if changes.empty?
    @inspector << label("Overrides (#{changes.size})", muted: true, size: 12_f32)
    changes.each do |change|
      key = [change.node, change.component, change.key].compact.join(":")
      row = inline
      row << label(change_text(placement, change), size: 12_f32)
      row << spacer
      if @project_session
        row << button("Apply", variant: :quiet, test_id: "apply-change:#{key}") { apply_change(change) }
      end
      row << button("Revert", variant: :quiet, test_id: "revert-change:#{key}") { revert_change(change) }
      @inspector << row
    end
  end

  private def change_text(placement : String, change : D::InstanceChange) : String
    node = change.node == placement ? "root" : change.node.lchop("#{placement}/")
    type = change.component.try { |component| component_name(component) }
    case change.kind
    when .value?             then "#{node} · #{type}.#{change.key}"
    when .added_component?   then "#{node} · added #{type}"
    when .removed_component? then "#{node} · removed #{type}"
    else                          "added node #{node}"
    end
  end

  private def removed_row(text : String, test_id : String, &restore : ->) : Nil
    row = inline
    row << label(text, muted: true, size: 12_f32)
    row << spacer
    row << button("Restore", variant: :quiet, test_id: test_id, &restore)
    @inspector << row
  end

  private def variant_form(placement : String) : Nil
    row = inline
    name = U::TextField.new("", @font, 13_f32)
    row << field(name, "Variant ID", test_id: "variant-id")
    row << button("Create Variant", test_id: "create-variant") { create_variant(placement, name.buffer.text.strip) }
    @inspector << row
  end

  # Apply and revert buttons for component *type* of an instance node, when
  # the instance adds it or overrides one of its fields.
  private def component_override_actions(heading : Entity, id : String, type : String) : Nil
    added = document.component_added?(id, type)
    overridden = added || @registry.schema(type).fields.any? { |info| document.overridden?(id, type, info.key) }
    heading << label("Added", muted: true, size: 11_f32) if added
    return unless overridden
    heading << button("Apply", variant: :quiet, test_id: "apply:#{type}") { apply_to_source(id, type) }
    heading << button("Revert", variant: :quiet, test_id: "revert:#{type}") { revert_overrides(id, type) }
  end
end
