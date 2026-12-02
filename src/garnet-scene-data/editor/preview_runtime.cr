require "./workspace"

# The scene running in Preview, as the editor sees it: the Runtime dock
# (its world's entities and systems, with pause, step and per-system
# enable), edits reaching it without a restart, and keeping values game
# code changed.
class Garnet::Editor::Workspace
  # The Runtime dock lists at most this many entities.
  RUNTIME_ENTITY_LIMIT = 300
  # How often the Runtime dock refreshes system timings while Preview runs.
  RUNTIME_REFRESH = 500.milliseconds

  @preview_synced : Tuple(UInt64, UInt64)?
  @preview_stale_revision : UInt64?
  @runtime_seen : UInt64?
  @runtime_built_at = Time.instant

  # Brings the scene running in Preview up to date with the document after
  # an edit, without restarting it (see `SceneData::Registry#sync_live`).
  # An edit that needs a rebuild is reported once; Preview keeps running.
  private def sync_preview : Nil
    game = viewport.game || return (@preview_synced = nil)
    key = {game.object_id, document.revision}
    return if key == @preview_synced
    first = @preview_synced.try(&.[0]) != game.object_id
    @preview_synced = key
    return if first # Preview was just built from this revision
    return if @registry.sync_live(game, document)
    unless @preview_stale_revision
      log("Preview can't apply this edit while it runs (the scene root changed); restart Preview to see it")
    end
    @preview_stale_revision = document.revision
  rescue error : D::Error
    report(error)
  end

  # Forgets Preview sync state when Preview starts or stops.
  protected def reset_preview_sync : Nil
    @preview_synced = nil
    @preview_stale_revision = nil
    @inspector_dirty = true
    @runtime_seen = nil
  end

  # Copies values the running scene holds into the authored document as one
  # undoable edit: field *key* of component *type* on node *id*, every field
  # of *type*, or every live field of the node. Returns how many changed.
  def keep_runtime_values(id : String? = selection.get, type : String? = nil, key : String? = nil) : Int32
    game = viewport.game || raise ArgumentError.new("Start Preview to keep runtime values")
    node = id || raise ArgumentError.new("Select a node to keep its runtime values")
    entity = game[node]? || raise ArgumentError.new("#{node} isn't in the running scene")
    operations = (type ? [type] : document.component_types(node)).flat_map { |component| runtime_changes(node, entity, component, key) }
    return 0 if operations.empty?
    viewport.cancel
    document.apply(operations)
    log("Kept #{operations.size} runtime value#{operations.size == 1 ? "" : "s"} of #{node}")
    operations.size
  end

  # `set` operations for the fields of *component* on *node* whose running
  # value differs from the authored one (only *key* when given).
  private def runtime_changes(node : String, entity : Garnet::Entity, component : String, key : String?) : Array(D::Operation)
    operations = [] of D::Operation
    return operations unless @registry.live_readable?(component)
    live = @registry.live_values(entity, component) || return operations
    @registry.schema(component).fields.each do |info|
      next if (key && info.key != key) || info.read_only?
      value = live[info.key]? || next
      authored = document.property?(node, component, info.key) || info.default
      operations << D::Operation.set(node, component, info.key, value) unless authored == value
    end
    operations
  end

  # Enables or disables the Preview world's systems named *name*.
  def set_preview_system(name : String, enabled : Bool) : Nil
    schedule = preview_schedule || raise ArgumentError.new("Start Preview to change its systems")
    found = enabled ? schedule.enable(name) : schedule.disable(name)
    raise ArgumentError.new("Preview has no system #{name}") unless found
    log("#{enabled ? "Enabled" : "Disabled"} Preview system #{name}")
    @runtime_seen = nil
  end

  # The running Preview's state: whether it is paused, its systems in
  # dispatch order and its entities (scene nodes by id, others by name or slot).
  def preview_state : JSON::Any
    game = viewport.game
    schedule = preview_schedule
    unless game && schedule
      return JSON::Any.new({"running" => JSON::Any.new(false)})
    end
    systems = schedule.systems.map do |info|
      entry = {"name" => JSON::Any.new(info.name), "phase" => JSON::Any.new(info.phase.to_s.underscore), "enabled" => JSON::Any.new(info.enabled)}
      info.last_duration.try { |span| entry["last_ms"] = JSON::Any.new(span.total_milliseconds.round(3)) }
      JSON::Any.new(entry)
    end
    entities = runtime_rows(game).map do |(entity, depth)|
      entry = {"label" => JSON::Any.new(runtime_label(game, entity)), "depth" => JSON::Any.new(depth.to_i64),
               "components" => JSON.parse(runtime_components(entity).to_json)}
      game.node_id?(entity).try { |node| entry["node"] = JSON::Any.new(node) }
      JSON::Any.new(entry)
    end
    JSON::Any.new({"running" => JSON::Any.new(true), "paused" => JSON::Any.new(viewport.paused?),
                   "systems" => JSON::Any.new(systems), "entities" => JSON::Any.new(entities)})
  end

  private def preview_schedule : Garnet::Schedule?
    viewport.game.try(&.root.world).try(&.schedule)
  end

  # Rebuilds the Runtime dock when Preview's shape changed, and every
  # `RUNTIME_REFRESH` while it runs for the system timings.
  private def refresh_runtime_panel : Nil
    game = viewport.game
    world = game.try(&.root.world)
    systems = world.try(&.schedule.systems.map { |info| {info.name, info.enabled} })
    seen = {game.try(&.object_id), world.try(&.entity_count), systems, viewport.paused?, selection.get}.hash
    stale = !game.nil? && !viewport.paused? && Time.instant - @runtime_built_at > RUNTIME_REFRESH
    return if seen == @runtime_seen && !stale
    @runtime_seen = seen
    @runtime_built_at = Time.instant
    build_runtime_panel
  end

  private def build_runtime_panel : Nil
    panel = @runtime
    panel.children.to_a.each &.kill!
    game = viewport.game
    schedule = preview_schedule
    unless game && schedule
      panel << label("Start Preview to see the running world's entities and systems", muted: true, size: 12_f32)
      panel << button("Start Preview", variant: :primary, test_id: "runtime-play") { play }
      return
    end
    controls = inline
    controls << button(viewport.paused? ? "Resume" : "Pause", test_id: "runtime-pause") do
      viewport.paused = !viewport.paused?
      build_toolbar
    end
    controls << button("Step", enabled: viewport.paused?, test_id: "runtime-step") { viewport.step }
    controls << button("Keep Values", variant: :quiet, enabled: !selection.get.nil?, test_id: "runtime-keep") { keep_runtime_values }
    panel << controls
    panel << label("Systems", size: 14_f32)
    schedule.systems.each do |info|
      row = inline
      name = info.name
      row << label(name || "(unnamed)", muted: !info.enabled, size: 12_f32)
      row << label(info.phase.to_s, muted: true, size: 11_f32)
      info.last_duration.try { |span| row << label("#{span.total_milliseconds.round(2)} ms", muted: true, size: 11_f32) }
      row << spacer
      if name
        row << button(info.enabled ? "On" : "Off", variant: :quiet, marked: info.enabled, test_id: "runtime-system:#{name}") do
          set_preview_system(name, !info.enabled)
        end
      end
      panel << row
    end
    rows = runtime_rows(game)
    panel << label("Entities (#{game.root.world.try(&.entity_count) || 0})", size: 14_f32)
    rows.each do |(entity, depth)|
      node = game.node_id?(entity)
      text = "#{"  " * depth}#{runtime_label(game, entity)}"
      if node
        panel << button(text, variant: :quiet, marked: node == selection.get, test_id: "runtime-entity:#{node}") { select_node(node) }
      else
        panel << label(text, muted: true, size: 12_f32)
      end
    end
    panel << label("Showing the first #{RUNTIME_ENTITY_LIMIT} entities", muted: true, size: 11_f32) if rows.size >= RUNTIME_ENTITY_LIMIT
  end

  # The Preview world's entities, depth first from each root (the scene
  # root first), with their depth, up to `RUNTIME_ENTITY_LIMIT`.
  private def runtime_rows(game : D::Instance) : Array(Tuple(Garnet::Entity, Int32))
    rows = [] of Tuple(Garnet::Entity, Int32)
    world = game.root.world || return rows
    roots = [game.root] + world.roots.reject(&.same?(game.root))
    pending = roots.reverse.map { |root| {root, 0} }
    while (entry = pending.pop?) && rows.size < RUNTIME_ENTITY_LIMIT
      entity, depth = entry
      next if entity.dead?
      rows << entry
      entity.children.reverse_each { |child| pending << {child, depth + 1} }
    end
    rows
  end

  private def runtime_label(game : D::Instance, entity : Garnet::Entity) : String
    label = game.node_id?(entity) || entity[Garnet::Name]?.try(&.value) || "Entity #{entity.handle.slot}"
    label += " (off)" if entity[Garnet::Disabled]?
    label
  end

  private def runtime_components(entity : Garnet::Entity) : Array(String)
    names = [] of String
    entity.world.try &.each_component(entity) { |name, _| names << name.split("::").last }
    names
  end
end
