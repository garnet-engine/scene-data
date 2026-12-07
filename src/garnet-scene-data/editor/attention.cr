require "./workspace"

# How the editor's UI keeps up with values that change elsewhere, and draws
# attention to them, all by looking (see `Garnet::UI::Attention` and
# `Garnet::UI::ValueBinding`).
#
# * Inspector fields are bound to their value's source: the scene running
#   in Preview while there is one (read back from its component through
#   `Garnet::ComponentRef` revisions), else the authored document. Game
#   code, agents, undo and the user all change values the same way, and
#   the inspector follows, without anyone reporting a change.
# * Elements that show values carry an element id and a fingerprint, so
#   those that changed since the user last saw them glow when next shown.
# * Mode and panel tabs carry badges: a dot while what they show has
#   changed since the user last looked.
class Garnet::Editor::Workspace
  # The hierarchy row of entity *id*.
  def self.node_element(id : String) : String
    "node:#{id}"
  end

  # The inspector heading of entity *id*.
  def self.entity_element(id : String) : String
    "entity:#{id}"
  end

  # The inspector section of component *type* on entity *id*.
  def self.component_element(id : String, type : String) : String
    "component:#{id}/#{type}"
  end

  # The inspector control of property *key* of component *type* on entity *id*.
  def self.field_element(id : String, type : String, key : String) : String
    "field:#{id}/#{type}/#{key}"
  end

  # The controls that run command *id*.
  def self.command_element(id : String) : String
    "command:#{id}"
  end

  # The top bar button that switches to mode *id*.
  def self.mode_tab_element(id : String) : String
    "mode-tab:#{id}"
  end

  # The area showing mode *id*.
  def self.mode_element(id : String) : String
    "mode:#{id}"
  end

  # How a bound inspector control shows a new value, and whether the user
  # is editing it (then new values wait).
  private class FieldHooks
    property show : Proc(JSON::Any?, Nil) = ->(_value : JSON::Any?) { nil }
    property editing : Proc(Bool) = -> { false }
  end

  @fingerprint_cache = {} of String => Tuple(UInt64, UInt64)

  # A two-way binding for property *key* of component *type* on entity *id*.
  private def field_binding(id : String, type : String, key : String, property : E::Property,
                            hooks : FieldHooks) : U::ValueBinding(JSON::Any?)
    U::ValueBinding(JSON::Any?).new(
      revision: -> { field_revision(id, type) },
      read: -> { field_value(id, type, key, property) },
      show: ->(value : JSON::Any?) { hooks.show.call(value) }, editing: -> { hooks.editing.call },
      write: ->(value : JSON::Any?) { write_field(id, type, key, property, value); nil })
  end

  # The entity *id* of the scene running in Preview, if its *type*
  # component can be read back there.
  private def live_entity(id : String, type : String) : Garnet::Entity?
    entity = viewport.game.try(&.[id]?) || return
    entity if @registry.live_readable?(type)
  end

  @live_game : D::Instance?
  @live_game_generation = 0_u64
  @live_values_cache = {} of Tuple(Garnet::Entity, String) => Tuple(UInt64, D::Registry::Values?)

  # Counts the Preview scenes seen so far. Component revisions only grow
  # within one World, so this plus the revision tells sources apart without
  # an address-derived key, which a freed scene's successor could reuse.
  private def live_game_generation : UInt64
    game = viewport.game
    unless @live_game.same?(game)
      @live_game = game
      @live_game_generation &+= 1
      @live_values_cache.clear
    end
    @live_game_generation
  end

  # Changes whenever the field's source may have: the running component's
  # World revision, or the document's.
  private def field_revision(id : String, type : String) : UInt64
    if docks.active?(:inspector) && (entity = live_entity(id, type)) && (revision = @registry.live_revision(entity, type))
      {1, revision, live_game_generation}.hash
    else
      {0, document.revision}.hash
    end
  end

  private def field_value(id : String, type : String, key : String, property : E::Property) : JSON::Any?
    if docks.active?(:inspector) && (entity = live_entity(id, type))
      if revision = @registry.live_revision(entity, type)
        cache_key = {entity, type}
        cached = @live_values_cache[cache_key]?
        values = if cached && cached[0] == revision
                   cached[1]
                 else
                   fresh = @registry.live_values(entity, type)
                   @live_values_cache[cache_key] = {revision, fresh}
                   fresh
                 end
        return values[key]? if values
      end
    end
    property.value
  rescue D::Error
    nil # the component went; the inspector rebuilds without this field
  end

  # Writes a field: to the running scene while Preview runs (keeping its
  # runtime state), and to the authored document as an undoable edit.
  private def write_field(id : String, type : String, key : String, property : E::Property, value : JSON::Any?) : Nil
    value ||= JSON::Any.new(nil)
    view.attention.acknowledge(Workspace.field_element(id, type, key))
    view.attention.acknowledge(Workspace.component_element(id, type))
    if (game = viewport.game) && (entity = game[id]?) && @registry.live_editable?(type)
      values = @registry.live_values(entity, type) || authored_values(id, type)
      values[key] = value
      @registry.write_live(game, id, type, values)
    end
    submit_property(property, value)
  end

  private def authored_values(id : String, type : String) : D::Registry::Values
    values = D::Registry::Values.new
    @registry.schema(type).fields.each do |info|
      document.property?(id, type, info.key, local_references: true).try { |value| values[info.key] = value }
    end
    values
  end

  # The badges on the panel tabs: what each panel shows, as a fingerprint.
  private def install_badges : Nil
    docks.badge(:hierarchy) { cached_fingerprint("hierarchy") { document.nodes.map { |node| {node.id, node.name, node.parent} }.hash } }
    docks.badge(:inspector) do
      selected = selection
      cached_fingerprint("inspector:#{selected}") { selected.try { |id| authored_entity(id) }.hash }
    end
    docks.badge(:console) { @log_buffer.error_sequence }
  end

  # What mode *id* shows, as a fingerprint for its tab's badge.
  private def mode_fingerprint(id : String) : UInt64
    return 0_u64 unless id == "scenes"
    {document.revision, @project_session.try(&.active_id), viewport.tool, viewport.show_grid?, viewport.live_scene?,
     !viewport.game.nil?}.hash
  end

  # Every authored value of entity *id*, by component.
  private def authored_entity(id : String) : Array(Tuple(String, D::Registry::Values))
    document.component_types(id).map { |type| {type, authored_values(id, type)} }
  end

  # *compute*'s result, recomputed only when the document changed.
  private def cached_fingerprint(key : String, & : -> UInt64) : UInt64
    revision = document.revision
    if (cached = @fingerprint_cache[key]?) && cached[0] == revision
      return cached[1]
    end
    @fingerprint_cache.clear if @fingerprint_cache.size > 64
    value = yield
    @fingerprint_cache[key] = {revision, value}
    value
  end
end
