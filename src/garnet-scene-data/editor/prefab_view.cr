require "./workspace"

# Placed scene instances in the editor: override indicators in the
# hierarchy and inspector, applying overrides to the source scene or
# reverting them, creating variants, and following edits of source scenes.
class Garnet::Editor::Workspace
  # Copies the overrides of *id* (field *key* of component *type*, all of
  # *type*, or all of the node: see `SceneData::Operation.revert`) into the
  # source scene, saves it, and reverts them here as one undoable edit so
  # the instance inherits them. Returns the source scene asset ID.
  def apply_to_source(id : String? = selection.get, type : String? = nil, key : String? = nil) : String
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
  def revert_overrides(id : String? = selection.get, type : String? = nil, key : String? = nil) : Nil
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
    end
    if root ? !document.instance_overrides(id).try(&.as_h.empty?) : modified
      actions << button(root ? "Apply All" : "Apply", variant: :primary, test_id: "apply-overrides") { apply_to_source(id) }
      actions << button(root ? "Revert All" : "Revert", variant: :quiet, test_id: "revert-overrides") { revert_overrides(id) }
    end
    @inspector << actions
    document.removed_components(id).each do |type|
      removed_row("Removed #{component_name(type)}", "restore:#{type}") { revert_overrides(id, type) }
    end
    return unless root
    document.removed_nodes(id).each do |removed|
      removed_row("Removed node #{removed}", "restore-node:#{removed}") { revert_overrides(removed) }
    end
    variant_form(id) if @project_session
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
