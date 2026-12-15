require "./workspace"
require "./hierarchy_tree"
require "./scene_visibility"

# The Scenes hierarchy: the open scene's nodes, then every other open
# scene's, in one virtualized `HierarchyTree`, with inline rename, range
# and additive selection, drag to reparent, editor-only hide and lock, and
# copy, cut, paste, duplicate and delete of the whole selection.
class Garnet::Editor::Workspace
  # The rows the Scenes hierarchy shows, pulled by its `HierarchyTree`.
  private class SceneTree < E::TreeSource
    def initialize(@workspace : Workspace)
    end

    def revision : UInt64
      @workspace.tree_revision
    end

    def rows : Array(E::TreeRow)
      @workspace.tree_rows
    end

    def selection_revision : UInt64
      @workspace.selection_revision
    end

    def selected?(row : E::TreeRow) : Bool
      @workspace.tree_selected?(row)
    end

    def activate(row : E::TreeRow, range : Bool, toggle : Bool) : Nil
      @workspace.tree_activate(row, range, toggle)
    end

    def open(row : E::TreeRow, tree : E::HierarchyTree) : Nil
      super unless @workspace.tree_open(row)
    end

    def toggle_expanded(row : E::TreeRow) : Nil
      @workspace.tree_toggle_expanded(row)
    end

    def toggle_hidden(row : E::TreeRow) : Nil
      targets = @workspace.tree_targets(row)
      targets.each { |id| @workspace.view.attention.acknowledge(Workspace.node_element(id)) }
      @workspace.visibility.toggle_hidden(targets)
    end

    def toggle_locked(row : E::TreeRow) : Nil
      targets = @workspace.tree_targets(row)
      targets.each { |id| @workspace.view.attention.acknowledge(Workspace.node_element(id)) }
      @workspace.visibility.toggle_locked(targets)
    end

    def rename(row : E::TreeRow, name : String) : Nil
      @workspace.view.attention.acknowledge(Workspace.node_element(row.key))
      @workspace.view.attention.acknowledge(Workspace.entity_element(row.key))
      @workspace.rename_node(row.key, name)
    end

    def drop(row : E::TreeRow, target : E::TreeRow) : Nil
      @workspace.tree_drop(row, target)
    end

    def drop(row : E::TreeRow, target : E::TreeRow, place : E::DropPlace) : Nil
      @workspace.tree_drop(row, target, place)
    end

    def drop_outside(row : E::TreeRow, x : Float32, y : Float32) : Nil
      @workspace.reference_drop(row, x, y)
    end

    def drop_kinds : Array(String)
      [E::AssetDrag::ASSETS]
    end

    def accepts_drop?(row : E::TreeRow, payload : U::DragPayload) : Bool
      @workspace.tree_accepts_assets?(row, payload)
    end

    def drop_payload(row : E::TreeRow, payload : U::DragPayload) : Nil
      @workspace.command { @workspace.drop_assets(payload, row.key) }
    end

    def report(error : Exception) : Nil
      @workspace.report(error)
    end
  end

  private SCENE_ROW = "scene:"

  @tree : E::HierarchyTree?
  @tree_state = 0_u64
  @tree_epoch = 0_u64
  @tree_document : D::Document?
  @tree_anchor : String?
  @visibilities = {} of String => E::SceneVisibility
  # What Copy or Cut put on the editor clipboard (see `Document#copy_nodes`).
  getter node_clipboard : JSON::Any?

  # The Scenes hierarchy's tree.
  def hierarchy_tree : E::HierarchyTree
    @tree ||= E::HierarchyTree.new(SceneTree.new(self), @font, THEME)
  end

  # A reference can point outside the current search or a collapsed branch.
  def reveal_nodes(ids : Array(String)) : Nil
    docks.select(:scene)
    docks.select(:hierarchy)
    @filter.buffer.replace_all("")
    @filtered = ""
    select_nodes(ids)
    @tree_state &+= 1
    ids.last?.try { |id| hierarchy_tree.reveal(id) }
  end

  # What the editor hides and locks in the open scene (editor state, kept
  # per scene with the layout; see `SceneVisibility`).
  def visibility : E::SceneVisibility
    @visibilities[view_key] ||= E::SceneVisibility.new
  end

  # :nodoc:
  def tree_revision : UInt64
    unless @tree_document.same?(document)
      @tree_document = document
      @tree_epoch &+= 1
    end
    session = @project_session
    others = other_scene_ids.map { |id| {id, session.try(&.[id].document.revision), session.try(&.[id].dirty?)} }
    {document.revision, @tree_epoch, @tree_state, visibility.revision, @filtered, others, session.try(&.active.dirty?)}.hash
  end

  # :nodoc:
  # The hierarchy rows: a header for the scene being edited when several
  # are open, its nodes (filtered by the search, collapsed branches left
  # out), then each other open scene under its header.
  def tree_rows : Array(E::TreeRow)
    rows = [] of E::TreeRow
    session = @project_session
    if session && session.scene_ids.size > 1
      title = session.active.dirty? ? "#{session.active_id} *" : session.active_id
      rows << E::TreeRow.new("#{SCENE_ROW}#{session.active_id}", title, "scene-section:#{session.active_id}", header: true)
    end
    query = D::NodeQuery.parse(@filtered)
    scene_rows(rows, query)
    other_scene_rows(rows, session, query) if session
    rows
  end

  private def scene_rows(rows : Array(E::TreeRow), query : D::NodeQuery) : Nil
    nodes = document.nodes
    child_ids = nodes.compact_map(&.parent).to_set
    matches = tree_matches(nodes, query) unless query.empty?
    inactive = inactive_nodes(nodes)
    hidden = visibility.hidden_in(document)
    folded = nil.as(Int32?)
    count = 0
    nodes.each do |node|
      if depth = folded
        next if node.depth > depth && !matches
        folded = nil
      end
      next if matches && !matches.includes?(node.id)
      count += 1
      expandable = child_ids.includes?(node.id)
      expanded = expandable && (!!matches || !@collapsed.includes?(node.id))
      folded = node.depth if expandable && !expanded
      rows << node_row(node, expandable, expanded, inactive.includes?(node.id), hidden.includes?(node.id))
    end
    rows << E::TreeRow.new("#{SCENE_ROW}empty", "No matching entities", "hierarchy-empty", header: true) if count == 0
  end

  private def node_row(node : D::DocumentNode, expandable : Bool, expanded : Bool, off : Bool, hidden : Bool) : E::TreeRow
    shown = hierarchy_label(node)
    E::TreeRow.new(node.id, shown, "node:#{node.id}", depth: node.depth, expandable: expandable, expanded: expanded,
      muted: off || hidden, hidden: visibility.hidden?(node.id), locked: visibility.locked?(node.id),
      renamable: renamable?(node.id), element: Workspace.node_element(node.id), fingerprint: {shown, off}.hash,
      name: node.name || node.id)
  end

  private def other_scene_rows(rows : Array(E::TreeRow), session : E::ProjectSession, query : D::NodeQuery) : Nil
    other_scene_ids.each do |scene_id|
      file = session[scene_id]
      collapsed = @collapsed_scenes.includes?(scene_id)
      rows << E::TreeRow.new("#{SCENE_ROW}#{scene_id}", file.dirty? ? "#{scene_id} *" : scene_id, "scene-section:#{scene_id}",
        header: true, expandable: true, expanded: !collapsed)
      next if collapsed
      other = file.document
      other.nodes.each do |node|
        name = node.name || node.id
        next unless query.empty? || query.matches?(other, node)
        rows << E::TreeRow.new("#{SCENE_ROW}#{scene_id}:#{node.id}", name, "scene-node:#{scene_id}:#{node.id}",
          depth: node.depth + 1)
      end
    end
  end

  # :nodoc:
  def tree_selected?(row : E::TreeRow) : Bool
    !row.header && !row.key.starts_with?(SCENE_ROW) && @nodes.ids.includes?(row.key)
  end

  # :nodoc:
  # A click on a row: a node of the scene being edited selects (Shift
  # extends from the last plain click, ⌘/Ctrl toggles); a node of another
  # open scene makes that scene the one being edited and selects it; a
  # header of another scene folds it.
  def tree_activate(row : E::TreeRow, range : Bool, toggle : Bool) : Nil
    if row.header
      scene = row.key.lchop(SCENE_ROW)
      tree_toggle_expanded(row) if other_scene_ids.includes?(scene)
    elsif foreign = foreign_node(row.key)
      select_in_scene(*foreign)
    else
      select_hierarchy(row.key, range, toggle)
    end
  end

  # :nodoc:
  # A double-click: opens another scene from its header; renames a node.
  def tree_open(row : E::TreeRow) : Bool
    if row.header
      scene = row.key.lchop(SCENE_ROW)
      open_scene(scene) if other_scene_ids.includes?(scene)
      return true
    end
    foreign_node(row.key).nil? ? false : true
  end

  # :nodoc:
  def tree_toggle_expanded(row : E::TreeRow) : Nil
    if row.header
      scene = row.key.lchop(SCENE_ROW)
      @collapsed_scenes.delete(scene) unless @collapsed_scenes.add?(scene)
    else
      @collapsed.delete(row.key) unless @collapsed.add?(row.key)
    end
    @tree_state &+= 1
  end

  # :nodoc:
  # The nodes a row's eye or lock acts on: the selection when the row is
  # part of it, else the row alone.
  def tree_targets(row : E::TreeRow) : Array(String)
    @nodes.ids.includes?(row.key) ? @nodes.ids.dup : [row.key]
  end

  # :nodoc:
  # Drops *row* (with the rest of the selection when it is selected) onto
  # *target*, reparenting them there as one edit.
  def tree_drop(row : E::TreeRow, target : E::TreeRow, place : E::DropPlace = E::DropPlace::Into) : Nil
    return if row.header || target.header || foreign_node(row.key) || foreign_node(target.key)
    ids = top_level(tree_targets(row)).reject { |id| id == target.key }
    ids.reject! { |id| id.includes?('/') || document.nodes.find(&.id.==(id)).try(&.parent).nil? }
    return if ids.empty?
    if place.into?
      structure { |draft| ids.each { |id| draft.reparent(id, target.key) } }
    else
      place_beside(ids, target.key, place.after?)
    end
  end

  # :nodoc:
  # Drops scene node *row* onto the inspector's entity reference field at
  # window point *x*, *y*, if there is one there, pointing it at the node.
  def reference_drop(row : E::TreeRow, x : Float32, y : Float32) : Nil
    return if row.header || foreign_node(row.key) || document.nodes.none?(&.id.==(row.key))
    @reference_drops.each do |(zone, assign)|
      rect = zone[U::Bounds]?.try(&.rect) || next
      next unless rect.x <= x < rect.x + rect.width && rect.y <= y < rect.y + rect.height
      viewport.cancel
      assign.call(row.key)
      return
    end
  end

  # Moves *ids* next to sibling *target*, before or *after* it, as one undo.
  # Before keeps placing in front of the target; after places each node
  # behind the one placed before it, so the selection keeps its order.
  private def place_beside(ids : Array(String), target : String, after : Bool) : Nil
    parent = document.nodes.find(&.id.==(target)).try(&.parent) || return
    anchor = target
    structure do |draft|
      ids.each do |id|
        siblings = draft.nodes.select { |node| node.parent == parent && node.id != id }.map(&.id)
        index = (siblings.index(anchor) || siblings.size) + (after ? 1 : 0)
        draft.apply(D::Operation.move_node(id, parent, index))
        anchor = id if after
      end
    end
  end

  # Renames node *id* to *name* as one undoable edit.
  def rename_node(id : String, name : String) : Nil
    raise ArgumentError.new("#{id} comes from a placed scene; rename it there") unless renamable?(id)
    structure { |draft| draft.rename(id, name.strip.empty? ? nil : name.strip) }
  end

  # Starts renaming the current node in place in the hierarchy.
  def begin_rename : Nil
    return unless id = selection
    return unless renamable?(id)
    reveal(id)
    docks.select(:hierarchy)
    @tree_state &+= 1
    hierarchy_tree.begin_rename(id)
  end

  # Selects every node of the open scene.
  def select_all : Nil
    select_nodes(document.nodes.skip(1).map(&.id))
  end

  # Copies the selected nodes (and their subtrees) to the editor clipboard.
  def copy_nodes : Nil
    ids = top_level(@nodes.ids)
    return if ids.empty?
    @node_clipboard = document.copy_nodes(ids)
    log("Copied #{ids.size == 1 ? ids.first : "#{ids.size} nodes"}")
  end

  # Copies the selected nodes, then deletes them as one undoable edit.
  def cut_nodes : Nil
    ids = top_level(@nodes.ids)
    return if ids.empty?
    @node_clipboard = document.copy_nodes(ids)
    structure { |draft| ids.each { |id| draft.remove(id) } }
    select_node(nil)
    log("Cut #{ids.size == 1 ? ids.first : "#{ids.size} nodes"}")
  end

  # Pastes the editor clipboard after the current node (as its sibling),
  # or under the scene root, as one undoable edit, and selects what it
  # pasted. Works across open scenes.
  def paste_nodes : Nil
    clipboard = @node_clipboard || return
    nodes = document.nodes
    parent, index = nodes.first.id, nil.as(Int32?)
    if (current = selection) && (node = nodes.find(&.id.==(current))) && (owner = node.parent)
      parent = owner
      siblings = nodes.select(&.parent.==(owner))
      index = siblings.index { |sibling| sibling.id == current }.try(&.+(1))
    end
    viewport.cancel
    select_nodes(document.paste(parent, clipboard, index))
  end

  # Duplicates every selected node next to itself as one undoable edit and
  # selects the copies.
  def duplicate_nodes : Nil
    ids = top_level(@nodes.ids)
    return if ids.empty?
    copies = ids.map { |id| {id, fresh_id("#{id.split('/').last}-copy")} }
    structure { |draft| copies.each { |(id, copy)| draft.duplicate(id, copy) } }
    select_nodes(copies.map(&.[1]))
  end

  # Deletes every selected node as one undoable edit.
  def delete_nodes : Nil
    ids = top_level(@nodes.ids)
    return if ids.empty?
    structure { |draft| ids.each { |id| draft.remove(id) } }
    select_node(nil)
  end

  # Hides the selection in the scene view, or shows it when all of it is hidden.
  def toggle_hidden : Nil
    visibility.toggle_hidden(@nodes.ids) unless @nodes.ids.empty?
  end

  # Locks the selection against picking in the scene view, or unlocks it.
  def toggle_locked : Nil
    visibility.toggle_locked(@nodes.ids) unless @nodes.ids.empty?
  end

  # Shows and unlocks every node of the open scene.
  def show_all : Nil
    visibility.clear
  end

  private def register_hierarchy_commands : Nil
    c = @commands
    scenes = "scenes"
    selected = -> { !@nodes.ids.empty? }
    c.register("scene.select_all", "Select All", category: "Scene", keys: ["mod+a"], mode: scenes) { select_all }
    c.register("scene.copy", "Copy", category: "Scene", keys: ["mod+c"], mode: scenes, enabled: selected) { copy_nodes }
    c.register("scene.cut", "Cut", category: "Scene", keys: ["mod+x"], mode: scenes, enabled: selected) { cut_nodes }
    c.register("scene.paste", "Paste", category: "Scene", keys: ["mod+v"], mode: scenes,
      enabled: -> { !@node_clipboard.nil? }) { paste_nodes }
    c.register("scene.hide", "Hide or Show Selection", category: "Scene", keys: ["alt+h"], mode: scenes,
      enabled: selected) { toggle_hidden }
    c.register("scene.lock", "Lock or Unlock Selection", category: "Scene", keys: ["alt+l"], mode: scenes,
      enabled: selected) { toggle_locked }
    c.register("scene.show_all", "Show and Unlock All", category: "Scene", keys: ["alt+shift+h"], mode: scenes) { show_all }
  end

  # The hierarchy's search, add buttons and tree.
  private def build_hierarchy_panel : Nil
    @hierarchy << label("Search scene", muted: true)
    @hierarchy << field(@filter, "Search scene", grow: 0_f32)
    actions = inline
    @hierarchy_actions = actions
    @hierarchy << actions
    build_hierarchy_actions
    @hierarchy << hierarchy_tree.entity
  end

  @hierarchy_actions : Entity?

  # The add buttons, rebuilt when the registry (and so the presets) changes.
  private def build_hierarchy_actions : Nil
    actions = @hierarchy_actions || return
    actions.children.to_a.each &.kill!
    @hierarchy_menus.each &.kill!
    @hierarchy_menus.clear
    actions << button("+ Add Entity", test_id: "add-entity") { create_node }
    presets = entity_preset_actions
    unless presets.empty?
      actions << toolbar_menu("+ Preset", "Add preset entity", "add-preset", presets, menus: @hierarchy_menus)
    end
    actions << spacer
  end

  # Whether node *id* can be renamed: not a node a placed scene supplies,
  # except the placement itself.
  private def renamable?(id : String) : Bool
    document.override_origin(id).nil? || !document.instance_asset(id).nil?
  end

  # The scene and node of a row of another open scene.
  private def foreign_node(key : String) : Tuple(String, String)?
    return unless key.starts_with?(SCENE_ROW)
    rest = key.lchop(SCENE_ROW)
    other_scene_ids.each do |scene|
      return {scene, rest.lchop("#{scene}:")} if rest.starts_with?("#{scene}:")
    end
    nil
  end

  # *ids* without any node whose ancestor is also in *ids*, in document order.
  private def top_level(ids : Array(String)) : Array(String)
    wanted = ids.to_set
    parents = document.nodes.to_h { |node| {node.id, node.parent} }
    document.nodes.compact_map do |node|
      next unless wanted.includes?(node.id) && node.parent
      ancestor = node.parent
      covered = false
      while ancestor
        covered ||= wanted.includes?(ancestor)
        ancestor = parents[ancestor]?
      end
      node.id unless covered
    end
  end

  # Filters the Hierarchy by *query* (see `SceneData::NodeQuery`), as
  # typing in its search box does.
  def hierarchy_search(query : String) : Nil
    @filter.buffer.replace_all(query)
  end

  # The nodes matching *query* with their ancestors, so matches show in
  # place in the tree.
  private def tree_matches(nodes : Array(D::DocumentNode), query : D::NodeQuery) : Set(String)
    parents = nodes.to_h { |node| {node.id, node.parent} }
    matches = Set(String).new
    document.find_nodes(query).each do |found|
      id = found.as(String?)
      while id && matches.add?(id)
        id = parents[id]?
      end
    end
    matches
  end

  # Selects hierarchy row *id*: with *range* (Shift) every row from the
  # last plain click to it, with *toggle* (⌘, or Ctrl elsewhere) adding or
  # removing it, else only it.
  private def select_hierarchy(id : String, range : Bool = false, toggle : Bool = false) : Nil
    visible = hierarchy_tree.rows.reject { |row| row.header || row.key.starts_with?(SCENE_ROW) }.map(&.key)
    anchor = @tree_anchor.try { |key| key if visible.includes?(key) } || selection
    if range && anchor && (start = visible.index(anchor)) && (stop = visible.index(id))
      first, last = start <= stop ? {start, stop} : {stop, start}
      select_nodes(visible[first..last].reject { |item| item == id } + [id])
      @tree_anchor = anchor
    elsif toggle
      ids = @nodes.ids
      select_nodes(ids.includes?(id) ? ids.reject { |item| item == id } : ids + [id])
    else
      select_node(id)
      @tree_anchor = id
    end
  end

  # The hidden and locked nodes of every scene, saved with the layout.
  private def visibility_json : JSON::Any
    entries = {} of String => JSON::Any
    @visibilities.each { |key, value| entries[key] = JSON.parse(value.to_json) unless value.empty? }
    JSON::Any.new(entries)
  end

  private def restore_visibility(layout : JSON::Any) : Nil
    layout["visibility"]?.try(&.as_h?).try &.each do |key, value|
      @visibilities[key] = E::SceneVisibility.from(value)
    end
  end
end
