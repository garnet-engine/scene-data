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

  @property_trace : D::PropertyTrace?
  @preview_synced : Tuple(D::Instance, UInt64)?
  @preview_stale_revision : UInt64?
  @runtime_seen : Tuple(UInt64, D::Instance?)?
  @runtime_built_at = Time.instant

  # Brings the scene running in Preview up to date with the document after
  # an edit, without restarting it (see `SceneData::Registry#sync_live`).
  # An edit that needs a rebuild is reported once; Preview keeps running.
  private def sync_preview : Nil
    game = viewport.game || return (@preview_synced = nil)
    key = {game, document.revision}
    return if key == @preview_synced
    first = !@preview_synced.try(&.[0].same?(game))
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
    stop_property_trace
    @preview_synced = nil
    @preview_stale_revision = nil
    @inspector_dirty = true
    @runtime_seen = nil
  end

  # Copies values the running scene holds into the authored document as one
  # undoable edit: field *key* of component *type* on node *id*, every field
  # of *type*, or every live field of the node. Returns how many changed.
  def keep_runtime_values(id : String? = selection, type : String? = nil, key : String? = nil) : Int32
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

  # Enables or disables the Preview world's systems named *name* (native or dynamic).
  def set_preview_system(name : String, enabled : Bool) : Nil
    schedule = preview_schedule || raise ArgumentError.new("Start Preview to change its systems")
    found = enabled ? schedule.enable(name) : schedule.disable(name)
    unless found
      found = @dynamic_preview.try(&.set_system(name, enabled)) || false
    end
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
    @dynamic_preview.try &.systems.each do |dyn_sys|
      entry = {"name" => JSON::Any.new(dyn_sys.name), "phase" => JSON::Any.new(dyn_sys.phase), "enabled" => JSON::Any.new(dyn_sys.enabled), "dynamic" => JSON::Any.new(true)}
      dyn_sys.last_ms.try { |duration_ms| entry["last_ms"] = JSON::Any.new(duration_ms.round(3)) }
      systems << JSON::Any.new(entry)
    end
    entities = runtime_rows(game).map do |(entity, depth)|
      entry = {"label" => JSON::Any.new(runtime_label(game, entity)), "depth" => JSON::Any.new(depth.to_i64),
               "components" => JSON.parse(runtime_components(entity).to_json)}
      game.node_id?(entity).try { |node| entry["node"] = JSON::Any.new(node) }
      JSON::Any.new(entry)
    end
    watched = @property_trace.try { |trace| {path: trace.path, value: trace.value, changes: trace.changes} }
    JSON::Any.new({"property_trace" => JSON.parse(watched.to_json), "running" => JSON::Any.new(true), "paused" => JSON::Any.new(viewport.paused?),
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
    dyn_systems = @dynamic_preview.try(&.systems.map { |info| {info.name, info.enabled} })
    seen = { {world.try(&.entity_count), systems, dyn_systems, viewport.paused?, selection}.hash, game }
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
    controls << button("Keep Values", variant: :quiet, enabled: !selection.nil?, test_id: "runtime-keep") { keep_runtime_values }
    panel << controls
    if trace = @property_trace
      controls << button("Stop tracing", test_id: "runtime-stop-probe") { stop_property_trace }
      panel << label("#{trace.path} = #{trace.value}", size: 12_f32)
      trace.changes.last(3).each do |change|
        panel << label("#{change.phase} / #{change.system}   #{change.before} to #{change.after}", size: 11_f32)
        if (file = change.file) && (line = change.line)
          panel << button("#{change.origin} · #{File.basename(file)}:#{line}", variant: :quiet, test_id: "trace-source:#{line}") do
            log("Source unavailable: #{file}") unless open_source(file, line)
          end
        end
      end
    end
    if (id = selection) && (target = game[id]?) && !target.dead? && (animator = target[D::Animator]?)
      runtime_animation(panel, controls, id, animator)
    end
    columns = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, gap: 12_f32)))
    columns << build_runtime_systems_column(schedule)
    columns << build_runtime_entities_column(game)
    panel << columns
  end

  def stop_property_trace : Nil
    @property_trace.try(&.close)
    @property_trace = nil
    @runtime_seen = nil
    @inspector_dirty = true
  end

  def trace_property(id : String, type : String, key : String) : Nil
    entity = viewport.game.try(&.[id]?) || raise ArgumentError.new("Start Preview to trace a property")
    stop_property_trace
    @property_trace = D::PropertyTrace.new(@registry, entity, id, type, key)
  end

  def inspect_animator(id : String, capacity : Int32? = nil, index : Int32? = nil) : JSON::Any
    entity = viewport.game.try(&.[id]?) || raise ArgumentError.new("No running Preview node #{id}")
    raise ArgumentError.new("Removed Preview node #{id}") if entity.dead?
    animator = entity[D::Animator]? || raise ArgumentError.new("No animator on #{id}")
    configure_trace(animator, capacity) if capacity
    evaluator = animator.evaluator
    history = evaluator.try(&.history)
    if index && index != -1 && (index < 0 || !history.try(&.[index]?))
      raise ArgumentError.new("Unknown Preview animation frame")
    end
    frame = index && index >= 0 ? history.try(&.[index]?) : history.try(&.last?)
    trace = frame.try { |entry| AnimationMode.trace_data(entry, evaluator, index) }
    JSON.parse({node: id, graph: animator.graph, clip: animator.clip, playing: animator.playing?,
                capacity: animator.state.trace_capacity, frames: history.try(&.size) || 0,
                issues: animator.state.diagnostics.to_a, trace: trace}.to_json)
  end

  private def configure_trace(animator, capacity)
    raise ArgumentError.new("Trace capacity must be 0–600") unless capacity.in?(0..600)
    animator.record(capacity) unless capacity == animator.state.trace_capacity
    @runtime_seen = nil
  end

  private def runtime_animation(panel, controls, id, animator)
    recording = animator.state.trace_capacity > 0
    unless animator.graph.empty?
      controls << button(recording ? "Stop trace" : "Trace animation", marked: recording, test_id: "runtime-anim-trace") do
        inspect_animator(id, recording ? 0 : 120)
      end
    end
    line = animator.clip
    if evaluator = animator.evaluator
      line = evaluator.graph.layers.map { |layer| "#{layer.name} / #{evaluator.current_state(layer.name)}" }.join(" · ")
      if frame = evaluator.history.last?
        line += " · #{(frame.advance_ns / 1000.0).round(1)} µs"
        frame.decisions.find(&.taken?).try { |decision| line += " · #{decision.from} → #{decision.to}" }
      end
    end
    animator.state.diagnostics.first?.try { |issue| line += " · #{issue}" }
    panel << label("#{id} · #{line}", size: 12_f32)
  end

  private def build_runtime_systems_column(schedule : Garnet::Schedule) : Entity
    systems_col = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, gap: 4_f32)))
    systems_col << label("Systems", size: 14_f32)
    systems_list = U::Widgets.scroll_view(L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, gap: 2_f32))
    @dynamic_preview.try &.systems.each do |dyn_sys|
      systems_list << build_dynamic_system_row(dyn_sys)
    end
    native_systems = schedule.systems
    user_native = native_systems.reject { |info| runtime_engine_system?(info.name) }
    engine_native = native_systems.select { |info| runtime_engine_system?(info.name) }
    (user_native + engine_native).each do |info|
      systems_list << build_native_system_row(info)
    end
    systems_col << systems_list
    systems_col
  end

  private def runtime_engine_system?(name : String?) : Bool
    !!name && (name.starts_with?("garnet.") || name.starts_with?("input."))
  end

  private def build_dynamic_system_row(dyn_sys : E::DynamicPreviewClient::SystemInfo) : Entity
    row = inline
    row << label("#{dyn_sys.name} (dynamic)", muted: !dyn_sys.enabled, size: 12_f32)
    row << label(dyn_sys.phase, muted: true, size: 11_f32)
    dyn_sys.last_ms.try { |duration_ms| row << label("#{duration_ms.round(2)} ms", muted: true, size: 11_f32) }
    row << spacer
    sys_name = dyn_sys.name
    sys_enabled = dyn_sys.enabled
    row << button(sys_enabled ? "On" : "Off", variant: :quiet, marked: sys_enabled, test_id: "runtime-system:#{sys_name}") do
      set_preview_system(sys_name, !sys_enabled)
    end
    row
  end

  private def build_native_system_row(info : Garnet::Schedule::SystemInfo) : Entity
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
    row
  end

  private def build_runtime_entities_column(game : D::Instance) : Entity
    entities_col = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, gap: 4_f32)))
    rows = runtime_rows(game)
    entities_col << label("Entities (#{game.root.world.try(&.entity_count) || 0})", size: 14_f32)
    entities_list = U::Widgets.scroll_view(L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, gap: 2_f32))
    rows.each do |(entity, depth)|
      node = game.node_id?(entity)
      text = "#{"  " * depth}#{runtime_label(game, entity)}"
      if node
        entities_list << button(text, variant: :quiet, marked: node == selection, test_id: "runtime-entity:#{node}") { select_node(node) }
      else
        entities_list << label(text, muted: true, size: 12_f32)
      end
    end
    entities_list << label("Showing the first #{RUNTIME_ENTITY_LIMIT} entities", muted: true, size: 11_f32) if rows.size >= RUNTIME_ENTITY_LIMIT
    entities_col << entities_list
    entities_col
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
