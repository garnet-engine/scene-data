module Garnet::SceneData
  # Opt-in runtime state, captured separately from the authored document.
  #
  # Register runtime components with `Registry#state` (or annotate them with
  # `State` and use `Registry#register_all`). `Registry#snapshot` captures
  # their values keyed by document node ID, and `Registry#restore` writes
  # them back onto a newly built scene, for example after the game process
  # was rebuilt and relaunched. A snapshot never changes the scene document.
  #
  # ```json
  # {"version": 1, "nodes": {"west/gate": [
  #   {"type": "example.gate_state", "version": 1, "values": {"activations": 3}}
  # ]}}
  # ```
  class Registry
    private record StateRegistration, schema : Schema, type_name : String,
      capture : Proc(Garnet::Entity, Values?), restore : Proc(Garnet::Entity, Properties, Proc(Nil)) do
      getter migrations = {} of Int32 => Proc(Values, Values)
    end

    @states = {} of String => StateRegistration

    # Registers the runtime component *type*, encoded by *binding*, for snapshots.
    def state(binding : Binding(T), type : T.class) : Nil forall T
      {% unless T < Garnet::Component %}
        {% raise "Snapshot state must be a Garnet::Component" %}
      {% end %}
      schema = binding.schema
      if @states.has_key?(schema.id) || @states.values.any?(&.type_name.==(type.name))
        raise ArgumentError.new("Already registered state #{schema.id} or #{type}")
      end
      capture = ->(entity : Garnet::Entity) { entity[T]?.try { |value| binding.write(value) } }
      restore = ->(entity : Garnet::Entity, properties : Properties) do
        value = binding.read(properties)
        -> do
          if world = entity.world
            world.set(entity, value)
          else
            entity << value
          end
          nil
        end
      end
      @states[schema.id] = StateRegistration.new(schema, type.name, capture, restore)
    end

    # Whether the runtime component *type* is registered for snapshots.
    def state?(type : T.class) : Bool forall T
      @states.values.any?(&.type_name.==(type.name))
    end

    # Registers an `Authored` runtime component annotated with `State`.
    def state(type : T.class) : Nil forall T
      state(T.scene_binding, T)
    end

    # Registers a one-version upgrade of captured state values for *id*.
    def migrate_state(id : String, from : Int32, &block : Values -> Values) : Nil
      entry = @states[id]
      unless 0 < from < entry.schema.version && !entry.migrations.has_key?(from)
        raise ArgumentError.new("Invalid or duplicate state migration from #{id} version #{from}")
      end
      entry.migrations[from] = block
    end

    # Lists registered state schemas.
    def state_schemas : Array(Schema)
      @states.values.map(&.schema)
    end

    # Captures registered state on the entities of *instance*.
    def snapshot(instance : Instance) : JSON::Any
      nodes = {} of String => JSON::Any
      instance.ids.each do |id|
        entity = instance[id]
        next if entity.dead?
        capture_node(entity).try { |entries| nodes[id] = entries }
      end
      snapshot_value(nodes)
    end

    # Captures registered state on every entity of *world* linked by a `SceneNode`.
    #
    # Raises `Error` if two live scene nodes share an ID.
    def snapshot(world : Garnet::World) : JSON::Any
      nodes = {} of String => JSON::Any
      seen = Set(String).new
      world.query(SceneNode) do |entity, link|
        raise Error.new("Two scene nodes share the ID #{link.id}") unless seen.add?(link.id)
        capture_node(entity).try { |entries| nodes[link.id] = entries }
      end
      snapshot_value(nodes)
    end

    # Writes the state in *snapshot* onto the matching nodes of *instance*.
    #
    # Returns the locations that were skipped because their node or state
    # type no longer exists. Invalid values raise before any write.
    def restore(instance : Instance, snapshot : JSON::Any) : Array(String)
      restore_nodes(snapshot) { |id| instance[id]?.try { |entity| entity.dead? ? nil : entity } }
    end

    # Writes the state in *snapshot* onto the `SceneNode`-linked entities of *world*.
    def restore(world : Garnet::World, snapshot : JSON::Any) : Array(String)
      index = {} of String => Garnet::Entity
      world.query(SceneNode) { |entity, link| index[link.id] = entity }
      restore_nodes(snapshot) { |id| index[id]? }
    end

    # Everything a running scene needs to resume after the editor restarts:
    # the registered runtime state (`#snapshot`) and the live values of each
    # authored component that can be read back and edited live
    # (`#live_values`, `#write_live`), keyed by node ID. Used by the editor's Preview; player builds don't resume.
    def preview_snapshot(instance : Instance) : JSON::Any
      live = {} of String => JSON::Any
      instance.values.each_key do |(node, type)|
        next unless live_readable?(type) && live_editable?(type) && (entity = instance[node]?) && !entity.dead?
        values = live_values(entity, type) || next
        components = (live[node] ||= JSON::Any.new({} of String => JSON::Any)).as_h
        components[type] = JSON::Any.new(values)
      end
      JSON::Any.new({"version" => JSON::Any.new(1_i64), "state" => snapshot(instance), "live" => JSON::Any.new(live)})
    end

    # Writes a `#preview_snapshot` back onto a newly built, running
    # *instance*: its runtime state, then the live values of components that
    # can be edited live. Returns the locations skipped because their node or
    # component no longer exists or rejects the values.
    def restore_preview(instance : Instance, snapshot : JSON::Any) : Array(String)
      skipped = snapshot["state"]?.try { |state| restore(instance, state) } || [] of String
      snapshot["live"]?.try(&.as_h?).try &.each do |node, components|
        components.as_h?.try &.each do |type, values|
          location = "#{node}.#{type}"
          unless instance[node]? && instance.values.has_key?({node, type}) && live_editable?(type) && (data = values.as_h?)
            skipped << location
            next
          end
          begin
            write_live(instance, node, type, data)
          rescue Error
            skipped << location
          end
        end
      end
      skipped
    end

    private def capture_node(entity : Garnet::Entity) : JSON::Any?
      entries = [] of JSON::Any
      @states.each_value do |state|
        if values = state.capture.call(entity)
          entries << JSON::Any.new({
            "type"    => JSON::Any.new(state.schema.id),
            "version" => JSON::Any.new(state.schema.version.to_i64),
            "values"  => JSON::Any.new(values),
          })
        end
      end
      JSON::Any.new(entries) unless entries.empty?
    end

    private def snapshot_value(nodes : Hash(String, JSON::Any)) : JSON::Any
      JSON::Any.new({"version" => JSON::Any.new(1_i64), "nodes" => JSON::Any.new(nodes)})
    end

    private def restore_nodes(snapshot : JSON::Any, & : String -> Garnet::Entity?) : Array(String)
      document = object(snapshot, "Snapshot")
      raise Error.new("Unsupported snapshot version") unless document["version"]?.try(&.as_i?) == 1
      skipped = [] of String
      writes = [] of Proc(Nil)
      object(document["nodes"]? || raise(Error.new("Snapshot requires nodes")), "Snapshot nodes").each do |id, entries|
        entity = yield id
        unless entity
          skipped << id
          next
        end
        (entries.as_a? || raise Error.new("Expected state entries at #{id}")).each do |entry|
          data = object(entry, id)
          type = string(data, "type", id)
          location = "#{id}.#{type}"
          unless state = @states[type]?
            skipped << location
            next
          end
          version = data["version"]?.try(&.as_i?) || raise Error.new("Expected state version at #{location}")
          values = upgrade_values(state.schema, state.migrations, version, object(data["values"]? || JSON::Any.new({} of String => JSON::Any), location), location)
          validate_fields(state.schema.fields, values, location, Hash(String, Set(String)).new, nil, nil)
          properties = Properties.new(values, Hash(String, Garnet::Entity).new, self, location)
          writes << state.restore.call(entity, properties)
        end
      end
      writes.each &.call
      skipped
    end
  end
end
