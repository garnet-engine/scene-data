module Garnet::SceneData
  # Declares an event source, such as a UI click, that actions with payload `E` can bind to.
  struct EventSlot(E)
    # Returns the stable slot ID.
    getter id : String

    def initialize(@id)
      raise ArgumentError.new("Event slot requires a stable ID") if id.empty?
    end
  end

  # A typed reference to a scene node holding component `T`, resolved per instance.
  struct EntityReference(T)
    # Returns the document node ID.
    getter id : String

    def initialize(@id, @entity : Garnet::Entity? = nil)
    end

    # Returns the live entity while it exists and holds `T`.
    def entity? : Garnet::Entity?
      if (entity = @entity) && !entity.dead? && entity.has_component?(T)
        entity
      end
    end

    # Returns the target's `T` component, or `nil`.
    def component? : T?
      entity?.try { |entity| entity[T]? }
    end
  end

  # Serialized action data, optionally bound to a specific live scene instance.
  struct ActionLink(E)
    # Returns the registered action ID.
    getter id : String

    def initialize(@id, @version : Int32, @values : Registry::Values, @callback : Proc(E, Nil)? = nil)
    end

    # Runs the bound action with *event*. Raises `Error` for an unbound link.
    def call(event : E) : Nil
      callback = @callback || raise Error.new("Action #{id} has not been bound to a scene")
      callback.call(event)
    end

    # Serializes the link as `{"id", "version", "values"}`.
    def to_value : JSON::Any
      JSON::Any.new({
        "id"      => JSON::Any.new(id),
        "version" => JSON::Any.new(@version.to_i64),
        "values"  => JSON::Any.new(@values.dup),
      })
    end
  end

  class Registry
    private abstract class ActionRegistration
      getter schema : Schema, slot : String, event_type : String
      getter migrations = {} of Int32 => Proc(Values, Values)

      def initialize(@schema, @slot, @event_type)
      end
    end

    private class TypedAction(E) < ActionRegistration
      getter bind : Proc(Properties, Proc(E, Nil))

      def initialize(schema : Schema, slot : EventSlot(E), @bind)
        super(schema, slot.id, E.name)
      end
    end

    @actions = {} of String => ActionRegistration

    # Registers a compiled action for *slot* with arguments decoded by *binding*.
    def action(slot : EventSlot(E), binding : Binding(A), &run : E, A -> Nil) : Nil forall E, A
      schema = binding.schema
      raise ArgumentError.new("Already registered action #{schema.id}") if @actions.has_key?(schema.id)
      bind = ->(properties : Properties) do
        arguments = binding.read(properties)
        ->(event : E) { run.call(event, arguments) }
      end
      @actions[schema.id] = TypedAction(E).new(schema, slot, bind)
    end

    # Registers a compiled action whose arguments are the `Authored` type *arguments*.
    def action(slot : EventSlot(E), arguments : A.class, &run : E, A -> Nil) : Nil forall E, A
      action(slot, A.scene_binding, &run)
    end

    # Registers a one-version upgrade of action arguments for *id*.
    def migrate_action(id : String, from : Int32, &block : Values -> Values) : Nil
      action = @actions[id]
      unless 0 < from < action.schema.version && !action.migrations.has_key?(from)
        raise ArgumentError.new("Invalid or duplicate action migration from #{id} version #{from}")
      end
      action.migrations[from] = block
    end

    # Lists the argument schemas of actions compatible with slot ID *slot*.
    def actions(slot : String) : Array(Schema)
      @actions.values.select(&.slot.==(slot)).map(&.schema)
    end

    # Returns the argument schema of action *id*.
    def action_schema(id : String) : Schema
      @actions[id].schema
    end

    # Returns the schema of action *id*, or `nil`.
    def action_schema?(id : String) : Schema?
      @actions[id]?.try(&.schema)
    end

    # Builds a serializable link to a registered action from typed *arguments*.
    def action_link(slot : EventSlot(E), binding : Binding(A), arguments : A) : ActionLink(E) forall E, A
      schema = binding.schema
      action = @actions[schema.id]?.as?(TypedAction(E))
      unless action && action.slot == slot.id && action.schema.same?(schema)
        raise Error.new("Action #{schema.id} is incompatible with slot #{slot.id}")
      end
      ActionLink(E).new(schema.id, schema.version, binding.write(arguments))
    end

    protected def compile_action(slot : EventSlot(E), value : JSON::Any, entities : Hash(String, Garnet::Entity),
                                 location : String) : ActionLink(E) forall E
      action, arguments = read_action(value, slot.id, E.name, location)
      typed = action.as(TypedAction(E))
      callback = typed.bind.call(Properties.new(arguments, entities, self, location))
      ActionLink(E).new(action.schema.id, action.schema.version, arguments, callback)
    end

    private def read_action(value : JSON::Any, slot : String?, type : String?, location : String) : Tuple(ActionRegistration, Values)
      data = object(value, location)
      id = string(data, "id", location)
      action = @actions[id]? || raise Error.new("Unknown action #{id} at #{location}", code: "unknown_action", path: location, actual: id)
      unless action.slot == slot && action.event_type == type
        raise Error.new("Action #{id} is incompatible with event slot #{slot} at #{location}")
      end
      version = data["version"]?.try(&.as_i?) || raise Error.new("Expected action version at #{location}")
      input = data["values"]? || raise Error.new("Missing action arguments at #{location}")
      {action, upgrade_values(action.schema, action.migrations, version, object(input, location), location)}
    end

    private def action_value(id : String, version : Int32, arguments : Values) : JSON::Any
      JSON::Any.new({
        "id"      => JSON::Any.new(id),
        "version" => JSON::Any.new(version.to_i64),
        "values"  => JSON::Any.new(arguments),
      })
    end
  end
end
