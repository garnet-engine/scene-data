module Garnet::SceneData
  private alias NodeShape = Tuple(String, String?, String?)
  private alias ComponentKey = Tuple(String, String)
  private alias ComponentValues = Hash(ComponentKey, Hash(String, JSON::Any))

  # Links an entity built from a scene document back to its document node.
  #
  # Every entity a `Registry` builds carries one, so tools can map a live
  # selection to a node ID (`Instance#node_id?`) and a node ID to an entity
  # (`Instance#[]`). *scene* is the `Instance#serial` of the owning instance.
  struct SceneNode < Garnet::Component
    getter id : String
    getter scene : UInt64

    def initialize(@id : String, @scene : UInt64)
    end
  end

  # Holds one built scene graph and resolves its authored entity IDs.
  #
  # `Registry#build` returns an instance with a detached root. The caller owns
  # publication of that subtree to a world and its eventual removal.
  class Instance
    @@serials = Atomic(UInt64).new(0_u64)

    # Returns the root of the built scene tree.
    getter root : Garnet::Entity
    # Identifies this instance in the `SceneNode` links of its entities.
    getter serial : UInt64
    protected property entities : Hash(String, Garnet::Entity)
    protected property shape : Array(NodeShape)
    protected property values : ComponentValues

    # Creates an instance around an existing *root* and its ID index *entities*.
    def initialize(@root, @entities : Hash(String, Garnet::Entity))
      @shape = [] of NodeShape
      @values = ComponentValues.new
      @serial = Instance.next_serial
    end

    protected def initialize(@root, @entities, @shape, @values, @serial)
    end

    protected def self.next_serial : UInt64
      @@serials.add(1_u64) + 1_u64
    end

    # Returns the entity named *id*, raising `KeyError` if the ID is absent.
    def [](id : String) : Garnet::Entity
      @entities[id]
    end

    # Returns the entity named *id*, or `nil` if the ID is absent.
    def []?(id : String) : Garnet::Entity?
      @entities[id]?
    end

    # Returns the document node ID of *entity* in this instance, or `nil`.
    def node_id?(entity : Garnet::Entity) : String?
      if link = entity[SceneNode]?
        return link.id if link.scene == serial && @entities[link.id]?.same?(entity)
      end
      @entities.key_for?(entity)
    end

    # Lists the node IDs of this instance in document order.
    def ids : Array(String)
      @shape.empty? ? @entities.keys : @shape.map(&.[0])
    end
  end

  # Maps authored scene schemas to component construction and reference resolution.
  class Registry
    # Maps serialized component property names to JSON values.
    alias Values = Hash(String, JSON::Any)

    private class Registration
      getter schema : Schema
      getter type_name : String
      getter make : Proc(Properties, Garnet::Component)
      getter prepare : Proc(Garnet::Entity, Properties, Proc(Nil))?
      getter remove : Proc(Garnet::Entity, Nil)
      getter encode : Proc(Garnet::Component, Values)?
      getter live : Proc(Garnet::Entity, Tuple(UInt64?, Garnet::Component?))
      getter migrations = {} of Int32 => Proc(Values, Values)
      getter override_migrations = {} of Int32 => Proc(Values, Values)
      getter? dynamic : Bool
      getter? removed : Bool
      property write_binary : Proc(Properties, Garnet::Reflect::BinaryWriter, Nil)?
      property make_binary : Proc(Garnet::Reflect::BinaryReader, Garnet::Component)?

      def initialize(@schema, @type_name, @make, @prepare, @remove, @encode, @live, *,
                     @dynamic : Bool = false, @removed : Bool = false)
      end
    end

    private record Initialization, registration : Registration, values : Values, location : String do
      getter references = Set(String).new
    end

    private record NodePlan, shape : NodeShape, entity : Garnet::Entity, factory : Proc(Garnet::Entity, Nil)?, active : Bool = true do
      getter initializers = [] of Initialization
    end

    private record Plan, root : Garnet::Entity, entities : Hash(String, Garnet::Entity), drafts : Array(NodePlan) do
      def shape : Array(NodeShape)
        drafts.map(&.shape)
      end

      def values : ComponentValues
        values = ComponentValues.new
        drafts.each do |draft|
          draft.initializers.each do |entry|
            values[{draft.shape[0], entry.registration.schema.id}] = entry.values
          end
        end
        values
      end
    end

    @components = {} of String => Registration
    @types = Set(String).new
    @schema_ids = {} of String => String
    # Schemas sharing one component type (see `#register_variant`), by type
    # name, with the test that picks the schema of a live component.
    @variants = {} of String => Array(Tuple(String, Proc(Garnet::Component, Bool)))
    @factories = {} of String => Proc(Garnet::Entity, Nil)
    @assets = {} of String => String

    # Validates `Field.asset` references against this catalog in addition to
    # IDs registered with `#asset`. See `Content::AssetDatabase`.
    property asset_database : Content::AssetDatabase?

    # Registers *schema* and a factory that creates the concrete component *type*.
    #
    # Supports structural builds. Use the `Binding` overload to opt in to live editing.
    def register(schema : Schema, type : T.class, &create : Properties -> T) : Nil forall T
      register_component(schema, type, create, nil, nil)
    end

    # Registers *binding* to decode configuration for the concrete component *type*.
    #
    # With *live*, changes can replace the component on the existing entity.
    # Supply *update* to compute a replacement using the current component as input.
    # Keep that computation free of mutation so a rejected edit leaves the preview intact.
    # Supply *read_back* to turn a live component back into its configuration,
    # so tools can show the values a running scene holds (see `#live_values`);
    # it isn't needed when the configuration is the component itself.
    def register(binding : Binding(C), type : T.class, *, live = true, update : Proc(T, C, T)? = nil,
                 read_back : Proc(T, C)? = nil, &create : C -> T) : Nil forall C, T
      if update && !live
        raise ArgumentError.new("An update adapter requires live editing")
      end
      load = ->(properties : Properties) { create.call(binding.read(properties)) }
      replacement = if live
                      ->(entity : Garnet::Entity, properties : Properties) do
                        config = binding.read(properties)
                        update ? update.call(entity[T], config) : create.call(config)
                      end
                    end
      encode = nil
      {% if C == T %}
        encode = ->(component : Garnet::Component) { binding.write(component.as(T)) }
      {% else %}
        if back = read_back
          encode = ->(component : Garnet::Component) { binding.write(back.call(component.as(T))) }
        end
      {% end %}
      register_component(binding.schema, type, load, replacement, encode)
    end

    # Registers *binding* as one of several schemas that build the same
    # component *type*, such as one schema per shader program for
    # `Scene::Components::ShaderMaterial3D`. *owns* tells which schema a live
    # component belongs to, so `#encode?` picks the right one. A type
    # registered this way cannot also be registered with `#register`.
    def register_variant(binding : Binding(T), type : T.class, *, owns : Proc(T, Bool)) : Nil forall T
      name = type.name
      if @types.includes?(name) && !@variants.has_key?(name)
        raise ArgumentError.new("#{type} is already registered as a single scene component")
      end
      raise ArgumentError.new("Already registered scene component #{binding.schema.id}") if @components.has_key?(binding.schema.id)
      load = ->(properties : Properties) { binding.read(properties) }
      replacement = ->(_entity : Garnet::Entity, properties : Properties) { binding.read(properties) }
      encode = ->(component : Garnet::Component) { binding.write(component.as(T)) }
      @types.delete(name)
      register_component(binding.schema, type, load, replacement, encode)
      @schema_ids.delete(name)
      (@variants[name] ||= [] of Tuple(String, Proc(Garnet::Component, Bool))) << {binding.schema.id, ->(component : Garnet::Component) { owns.call(component.as(T)) }}
    end

    # Registers an `Authored` component that is its own configuration.
    #
    # Live edits replace annotated fields and keep runtime-owned fields (see
    # `Authored#scene_update`). Pass *live* to override the annotation's `live:`.
    def register(type : T.class, *, live : Bool? = nil) : Nil forall T
      {% if T.union? || T.abstract? %}
        {% raise "register needs one concrete component type but received #{T}, usually from iterating a tuple of types (`{A, B}.each { |t| registry.register(t) }`), which merges them. Pass them together instead: `registry.register(A, B, C)`." %}
      {% end %}
      {% unless T < Authored && T < Garnet::Component %}
        {% raise "#{T} must be a Garnet::Component that includes Garnet::SceneData::Authored" %}
      {% end %}
      enabled = live.nil? ? T.scene_live? : live
      update = enabled ? ->(current : T, config : T) { current.scene_update(config) } : nil
      register(T.scene_binding, T, live: enabled, update: update) { |config| config }
    end

    # Registers several `Authored` components, in order, with the same *live*
    # override.
    #
    # ```
    # registry.register(Frontage, Footprint, Rotor, Part)
    # ```
    #
    # Prefer this to iterating a tuple of types: a block parameter would be a
    # union of the types, which cannot select one registration.
    def register(first : A.class, second : B.class, *rest : *R, live : Bool? = nil) : Nil forall A, B, R
      register(first, live: live)
      register(second, live: live)
      {% for index in 0...R.size %}
        register(rest[{{index}}], live: live)
      {% end %}
    end

    # Registers an `Authored` configuration type *config* and a block that
    # constructs the component *type* from it.
    def register(config : C.class, type : T.class, *, live = true, update : Proc(T, C, T)? = nil,
                 &create : C -> T) : Nil forall C, T
      {% unless C < Authored %}
        {% raise "#{C} must include Garnet::SceneData::Authored" %}
      {% end %}
      register(C.scene_binding, type, live: live, update: update, &create)
    end

    # Registers an `Authored` action type annotated with `Garnet::SceneData::Action`.
    #
    # The type must define `def call(event : E) : Nil` matching the event type of its
    # annotation's `slot:` argument.
    def register_action(type : A.class) : Nil forall A
      {% begin %}
        {% if A.union? || A.abstract? %}
          {% raise "register_action needs one concrete action type but received #{A}" %}
        {% end %}
        {% unless A < Authored %}
          {% raise "#{A} must include Garnet::SceneData::Authored" %}
        {% end %}
        {% ann = A.annotation(::Garnet::SceneData::Action) %}
        {% unless ann && ann[:slot] %}
          {% raise "#{A} needs @[Garnet::SceneData::Action(slot: ..., id: ...)]" %}
        {% end %}
        action({{ann[:slot]}}, A) { |event, args| args.call(event) }
      {% end %}
    end

    # Registers every `Authored` component annotated with `Component`, every
    # component annotated with `State`, and every `Authored` action annotated
    # with `Action`, and data schemas with `Data`, whose name is inside *namespace*.
    #
    # Types are collected at compile time. Without *namespace*, all annotated
    # types in the program register. Types that are already registered (by an
    # engine set such as `Standard3D`, or by hand) are skipped, so a project
    # can call this after the editor or runtime registered its own sets;
    # registering one type twice with `#register` still raises.
    def register_all(namespace : M.class) : Nil forall M
      {% begin %}
        {% prefix = "#{M}::" %}
        {% for type in Authored.includers %}
          {% if type.name.starts_with?(prefix) && !type.abstract? %}
            {% if type < ::Garnet::Component %}
              {% if type.annotation(::Garnet::SceneData::Component) %}
                register({{type}}) unless registered?({{type}})
              {% end %}
              {% if type.annotation(::Garnet::SceneData::State) %}
                state({{type}}) unless state?({{type}})
              {% end %}
            {% end %}
            {% if type.annotation(::Garnet::SceneData::Action) %}
              register_action({{type}}) unless action_schema?({{type}}.scene_binding.schema.id)
            {% end %}
            {% if type.annotation(::Garnet::SceneData::Data) %}
              register_data({{type}}) unless data_schema?({{type}}.scene_binding.schema.id)
            {% end %}
          {% end %}
        {% end %}
      {% end %}
    end

    # :ditto:
    def register_all : Nil
      {% begin %}
        {% for type in Authored.includers %}
          {% if !type.abstract? %}
            {% if type < ::Garnet::Component %}
              {% if type.annotation(::Garnet::SceneData::Component) %}
                register({{type}}) unless registered?({{type}})
              {% end %}
              {% if type.annotation(::Garnet::SceneData::State) %}
                state({{type}}) unless state?({{type}})
              {% end %}
            {% end %}
            {% if type.annotation(::Garnet::SceneData::Action) %}
              register_action({{type}}) unless action_schema?({{type}}.scene_binding.schema.id)
            {% end %}
            {% if type.annotation(::Garnet::SceneData::Data) %}
              register_data({{type}}) unless data_schema?({{type}}.scene_binding.schema.id)
            {% end %}
          {% end %}
        {% end %}
      {% end %}
    end

    # Whether the component *type* is registered (by any schema).
    def registered?(type : T.class) : Bool forall T
      @types.includes?(type.name)
    end

    private def register_component(schema : Schema, type : T.class, create : Proc(Properties, T),
                                   replacement : Proc(Garnet::Entity, Properties, T)?,
                                   encode : Proc(Garnet::Component, Values)?) : Nil forall T
      {% unless T < Garnet::Component %}
        {% raise "Scene data supports concrete Garnet::Component types" %}
      {% end %}
      if @components.has_key?(schema.id) || !@types.add?(type.name)
        raise ArgumentError.new("Already registered scene component #{schema.id} or #{type}")
      end
      make = ->(properties : Properties) { create.call(properties).as(Garnet::Component) }
      prepare = if replacement
                  ->(entity : Garnet::Entity, properties : Properties) do
                    component = replacement.call(entity, properties)
                    -> do
                      if world = entity.world
                        world.set(entity, component)
                      else
                        entity << component
                      end
                      nil
                    end
                  end
                end
      remove = ->(entity : Garnet::Entity) { entity.delete(T); nil }
      live = ->(entity : Garnet::Entity) do
        ref = entity.component_ref(T)
        {ref.revision, ref.get?.as(Garnet::Component?)}
      end
      @components[schema.id] = Registration.new(schema, type.name, make, prepare, remove, encode, live)
      @schema_ids[type.name] = schema.id
    end

    # Registers a one-version upgrade of authored values for *id* starting at *from*.
    def migrate(id : String, from : Int32, &block : Values -> Values) : Nil
      add_migration(id, from, false, block)
    end

    # Registers a one-version upgrade of sparse instance overrides for *id*.
    #
    # The block receives only explicitly overridden fields, with inherited fields absent.
    def migrate_override(id : String, from : Int32, &block : Values -> Values) : Nil
      add_migration(id, from, true, block)
    end

    private def add_migration(id : String, from : Int32, override : Bool, block : Proc(Values, Values)) : Nil
      entry = @components[id]
      migrations = override ? entry.override_migrations : entry.migrations
      unless 0 < from < entry.schema.version && !migrations.has_key?(from)
        raise ArgumentError.new("Invalid or duplicate migration from #{id} version #{from}")
      end
      migrations[from] = block
    end

    # Registers code to configure builder nodes authored with factory ID *id*.
    #
    # The block runs after validation and before registered authored components are attached.
    def factory(id : String, &block : Garnet::Entity ->) : Nil
      if id.empty? || @factories.has_key?(id)
        raise ArgumentError.new("Invalid or duplicate factory ID #{id}")
      end
      @factories[id] = block
    end

    # Lists registered factory IDs.
    def factories : Array(String)
      @factories.keys
    end

    # Returns the schema registered as *id*, raising `KeyError` if absent.
    def schema(id : String) : Schema
      @components[id].schema
    end

    # Returns the schema registered as *id*, or `nil`.
    def schema?(id : String) : Schema?
      @components[id]?.try(&.schema)
    end

    # Lists the registered component schemas for discovery by tools.
    def schemas : Array(Schema)
      @components.values.compact_map { |reg| reg.schema unless reg.removed? }
    end

    # Reports whether a change to component *id* updates the existing entity.
    def live_editable?(id : String) : Bool
      !@components[id].prepare.nil?
    end

    # Registers a typed asset reference for validation and editor discovery.
    #
    # *id* and *kind* must be nonempty. Duplicate IDs raise `ArgumentError`.
    def asset(id : String, kind : String) : Nil
      if id.empty? || kind.empty? || @assets.has_key?(id)
        raise ArgumentError.new("Invalid or duplicate typed asset #{id}")
      end
      @assets[id] = kind
    end

    # Lists asset IDs whose kind equals *kind*, from `#asset` and the `#asset_database`.
    def asset_ids(kind : String) : Array(String)
      ids = @assets.select { |_, type| type == kind }.keys
      @asset_database.try { |database| ids.concat(database.ids(kind).reject { |id| ids.includes?(id) }) }
      ids
    end

    # Returns the kind of asset *id*, or `nil` if it is unknown.
    def asset_kind?(id : String) : String?
      @assets[id]? || @asset_database.try(&.kind?(id))
    end

    # Returns the fully qualified Crystal type name registered as component *id*.
    def component_type(id : String) : String
      @components[id].type_name
    end

    # Returns the schema ID registered for the Crystal type named *type_name*,
    # or `nil` (also for types with several `#register_variant` schemas).
    def schema_id?(type_name : String) : String?
      @schema_ids[type_name]?
    end

    # The schema ID of a live *component*, resolving `#register_variant` schemas.
    def schema_id?(component : Garnet::Component) : String?
      if variants = @variants[component.class.name]?
        variants.find(&.[1].call(component)).try(&.[0])
      else
        @schema_ids[component.class.name]?
      end
    end

    # Encodes a live *component* as `{schema ID, values}` when its registered
    # configuration is the component itself (for example an `Authored` component).
    def encode?(component : Garnet::Component) : Tuple(String, Values)?
      return unless id = schema_id?(component)
      return unless encode = @components[id].encode
      {id, encode.call(component)}
    end

    # The World revision of component *id* on a live *entity* (see
    # `Garnet::ComponentRef`): it changes whenever game code writes the
    # component. Nil while the entity has none or is outside a World.
    def live_revision(entity : Garnet::Entity, id : String) : UInt64?
      registration = @components[id]? || return
      registration.live.call(entity)[0]
    end

    # Whether component *id*'s values can be read back from a live entity
    # (see `#live_values`).
    def live_readable?(id : String) : Bool
      !@components[id]?.try(&.encode).nil?
    end

    # The values of component *id* on a live *entity*, read back from the
    # component when its registration can encode it (see `#encode?`).
    def live_values(entity : Garnet::Entity, id : String) : Values?
      registration = @components[id]? || return
      if registration.dynamic?
        return entity[DynamicComponents]?.try(&.get?(id))
      end
      component = registration.live.call(entity)[1] || return
      found = encode?(component) || return
      found[1] if found[0] == id
    end

    # Writes *values* (every property of component *id*) to node *node* of a
    # live *instance*, such as the scene running in Preview, through the
    # component's live update so runtime state it keeps survives. Raises
    # `Error` for unknown components, invalid values and components that
    # can't be edited live.
    def write_live(instance : Instance, node : String, id : String, values : Values) : Nil
      registration = @components[id]? || raise Error.new("Unknown component #{id}", code: "unknown_component", path: id, actual: id)
      prepare = registration.prepare || raise Error.new("#{id} can't be edited while the scene runs", code: "invalid", path: "#{node}.#{id}")
      entity = instance[node]? || raise Error.new("No entity #{node} in the running scene", code: "unknown_entity", path: node, actual: node)
      location = "#{node}.#{id}"
      values = values.dup
      validate_fields(registration.schema.fields, values, location, Hash(String, Set(String)).new, nil, nil)
      prepare.call(entity, Properties.new(values, instance.entities, self, location)).call
    end

    # Applies validated *values* for component *id* directly onto a live *entity*
    # (used by runtime systems like `Animator` to drive arbitrary built-in and
    # custom registered components generically). Returns `false` if *id* is
    # unknown or cannot be updated live.
    def apply_live_entity(
      entity : Garnet::Entity,
      id : String,
      values : Values,
      entities : Hash(String, Garnet::Entity) = {} of String => Garnet::Entity,
    ) : Bool
      registration = @components[id]? || return false
      prepare = registration.prepare || return false
      copy = values.dup
      validate_fields(registration.schema.fields, copy, id, Hash(String, Set(String)).new, nil, nil)
      prepare.call(entity, Properties.new(copy, entities, self, id)).call
      true
    end

    # Validates *values* for component *id* and constructs the component outside any scene.
    #
    # Used for runtime edits of live entities. Entity reference fields are rejected.
    def make(id : String, values : Values) : Garnet::Component
      registration = @components[id]? || raise Error.new("Unknown component #{id}", code: "unknown_component", path: id, actual: id)
      values = values.dup
      validate_fields(registration.schema.fields, values, id, Hash(String, Set(String)).new, nil, nil)
      registration.make.call(Properties.new(values, Hash(String, Garnet::Entity).new, self, id))
    end

    protected def upgrade(type : String, version : Int32, values : Values, location : String, *, override = false) : Values
      registration = @components[type]? || raise Error.new("Unknown component #{type} at #{location}", code: "unknown_component", path: location, actual: type)
      migrations = override ? registration.override_migrations : registration.migrations
      upgrade_values(registration.schema, migrations, version, values, location)
    end

    private def upgrade_values(schema : Schema, migrations : Hash(Int32, Proc(Values, Values)),
                               version : Int32, values : Values, location : String) : Values
      unless 1 <= version <= schema.version
        raise Error.new("Unsupported version at #{location}")
      end
      values = values.dup
      while version < schema.version
        migration = migrations[version]? || raise Error.new("Missing migration for #{schema.id} version #{version} at #{location}")
        values = migration.call(values)
        version += 1
      end
      values
    end

    # Parses JSON *source* and builds a detached scene instance.
    #
    # Invalid JSON and invalid scene data raise `Error`.
    def build(source : String) : Instance
      value = JSON.parse(source)
      build(value)
    rescue ex : JSON::ParseException
      raise Error.new("Invalid scene JSON: #{ex.message}")
    end

    # Validates the parsed document *value* and runs registered code to build the tree.
    #
    # Adopt `Instance#root` into a `Garnet::World` to publish it to simulation and rendering.
    def build(value : JSON::Any) : Instance
      construct(plan(value))
    end

    # Builds a detached scene and lists its resolved references of the given asset kind.
    # Includes defaults, migrated values, instance overrides and action arguments.
    def build_with_assets(source : String, kind : String) : Tuple(Instance, Array(String))
      ids = Set(String).new
      collect = ->(type : String, id : String) { ids << id if type == kind; nil }
      candidate = plan(JSON.parse(source), collect)
      {construct(candidate), ids.to_a}
    rescue ex : JSON::ParseException
      raise Error.new("Invalid scene JSON: #{ex.message}")
    end

    # Validates *source* without running factories or constructors and lists
    # every resolved asset reference as `{kind, id}`, in first-use order.
    #
    # Suitable as a dependency extraction hook for scene assets in a
    # `Content::AssetDatabase` (see `SceneImporter`).
    def asset_references(source : String | JSON::Any) : Array(Tuple(String, String))
      found = [] of Tuple(String, String)
      seen = Set(Tuple(String, String)).new
      collect = ->(type : String, id : String) { found << {type, id} if seen.add?({type, id}); nil }
      plan(source.is_a?(String) ? JSON.parse(source) : source, collect)
      found
    rescue ex : JSON::ParseException
      raise Error.new("Invalid scene JSON: #{ex.message}")
    end

    private def construct(candidate : Plan, serial : UInt64 = Instance.next_serial) : Instance
      candidate.drafts.each do |draft|
        if parent = draft.shape[1]
          candidate.entities[parent] << draft.entity
        end
      end
      build_nodes(candidate.drafts, candidate.entities, serial)
      Instance.new(candidate.root, candidate.entities, candidate.shape, candidate.values, serial)
    end

    private def build_nodes(drafts : Array(NodePlan), entities : Hash(String, Garnet::Entity), serial : UInt64) : Nil
      drafts.each { |draft| draft.entity << SceneNode.new(draft.shape[0], serial) }
      drafts.each { |draft| draft.factory.try(&.call(draft.entity)) }
      drafts.each do |draft|
        draft.initializers.each do |entry|
          attach_built_component(draft.entity, entry, entities)
        end
        draft.entity << Garnet::Disabled.new unless draft.active
      end
    end

    private def attach_built_component(entity : Garnet::Entity, entry : Initialization,
                                       entities : Hash(String, Garnet::Entity)) : Nil
      if entry.registration.dynamic?
        current = entity[DynamicComponents]? || DynamicComponents.new
        entity << current.with_entry(entry.registration.schema.id, entry.values)
      else
        entity << entry.registration.make.call(Properties.new(entry.values, entities, self, entry.location))
      end
    end

    # Applies the validated document *value* to an existing *instance*.
    #
    # For an instance attached to a World, node and component additions,
    # removals, moves and value changes are applied to the live entities by
    # diffing against the instance's last published shape. Nodes whose
    # factory changed, or whose non-live components changed, are rebuilt in
    # place with their kept children moved over. Returns `false` without
    # changing anything when the edit needs a full rebuild instead: the
    # instance is detached, the root itself must be rebuilt, or the structure
    # changed outside a World boundary.
    protected def patch(instance : Instance, value : JSON::Any) : Bool
      candidate = plan(value)
      world = instance.root.world
      old_shapes = instance.shape.to_h { |shape| {shape[0], shape} }
      new_drafts = candidate.drafts.to_h { |draft| {draft.shape[0], draft} }
      root_id = candidate.drafts.first.shape[0]
      fresh = Set(String).new
      candidate.drafts.each do |draft|
        old = old_shapes[draft.shape[0]]?
        fresh << draft.shape[0] if old.nil? || old[2] != draft.shape[2]
      end
      structural = candidate.shape != instance.shape ||
                   candidate.values.keys.to_set != instance.values.keys.to_set
      return false if instance.shape.empty? || instance.shape.first[0] != root_id

      updates = [] of Tuple(String, Initialization)
      additions = [] of Tuple(String, Initialization)
      loop do
        updates.clear
        additions.clear
        grew = false
        candidate.drafts.each do |draft|
          id = draft.shape[0]
          next if fresh.includes?(id)
          draft.initializers.each do |entry|
            old = instance.values[{id, entry.registration.schema.id}]?
            if old.nil?
              additions << {id, entry}
            elsif old != entry.values || entry.references.any? { |reference| fresh.includes?(reference) }
              if entry.registration.prepare
                updates << {id, entry}
              else
                grew = true if fresh.add?(id)
              end
            end
          end
        end
        break unless grew
      end
      structural ||= !fresh.empty?
      return false if fresh.includes?(root_id)
      return false if structural && world.nil?
      return false if structural && world && !world.at_boundary?

      check_boundary(world)
      check_live_entity(instance.root, world, "Scene root")
      entities = {} of String => Garnet::Entity
      candidate.drafts.each do |draft|
        id = draft.shape[0]
        entities[id] = fresh.includes?(id) ? draft.entity : instance[id]
      end
      updates.each { |(id, _)| check_live_entity(entities[id], world, id) }
      additions.each { |(id, _)| check_live_entity(entities[id], world, id) }
      candidate.drafts.each do |draft|
        id, parent, _ = draft.shape
        next unless parent
        kept_parent = !fresh.includes?(parent)
        if fresh.includes?(id)
          check_live_entity(entities[parent], world, parent) if kept_parent
        elsif old_shapes[id][1] != parent || !kept_parent
          check_live_entity(entities[id], world, id)
          check_live_entity(entities[parent], world, parent) if kept_parent
        end
      end

      writes = [] of Proc(Nil)
      updates.each do |(id, entry)|
        writes << entry.registration.prepare.not_nil!.call(entities[id], Properties.new(entry.values, entities, self, entry.location))
      end
      inserted = additions.map do |(id, entry)|
        if entry.registration.dynamic?
          {entities[id], entry.registration.schema.id, entry.values.dup, nil.as(Garnet::Component?)}
        else
          {entities[id], nil.as(String?), nil.as(Values?), entry.registration.make.call(Properties.new(entry.values, entities, self, entry.location)).as(Garnet::Component?)}
        end
      end
      removals = [] of Tuple(Garnet::Entity, Registration)
      instance.values.each_key do |(id, type)|
        next unless new_drafts.has_key?(id) && !fresh.includes?(id)
        unless candidate.values.has_key?({id, type})
          if reg = @components[type]?
            removals << {instance[id], reg}
          end
        end
      end
      created = candidate.drafts.select { |draft| fresh.includes?(draft.shape[0]) }
      created.each do |draft|
        if (parent = draft.shape[1]) && fresh.includes?(parent)
          entities[parent] << draft.entity
        end
      end
      build_nodes(created, entities, instance.serial)

      check_boundary(world)
      check_live_entity(instance.root, world, "Scene root")
      writes.each &.call
      inserted.each do |(entity, dyn_id, dyn_vals, component)|
        if dyn_id && dyn_vals
          current = entity[DynamicComponents]? || DynamicComponents.new
          updated = current.with_entry(dyn_id, dyn_vals)
          if w = entity.world
            w.set(entity, updated)
          else
            entity << updated
          end
        elsif comp = component
          entity << comp
        end
      end
      removals.each { |(entity, registration)| registration.remove.call(entity) }
      candidate.drafts.each do |draft|
        id, parent, _ = draft.shape
        next unless parent
        entity = entities[id]
        if fresh.includes?(id)
          entities[parent] << entity unless fresh.includes?(parent)
        else
          old_parent = old_shapes[id][1]
          if old_parent != parent || fresh.includes?(parent)
            move_entity(entity, old_parent.try { |key| instance[key] }, entities[parent])
          end
        end
      end
      instance.shape.each do |(id, parent, _)|
        gone = !new_drafts.has_key?(id) || fresh.includes?(id)
        parent_gone = parent && (!new_drafts.has_key?(parent) || fresh.includes?(parent))
        discard_entity(instance[id], parent.try { |key| instance[key] }) if gone && !parent_gone
      end
      order_children(candidate, entities) if structural
      candidate.drafts.each do |draft|
        next if fresh.includes?(draft.shape[0]) # built with its Disabled already
        entity = entities[draft.shape[0]]
        if draft.active
          entity.enable if entity[Garnet::Disabled]?
        elsif entity[Garnet::Disabled]?.nil?
          entity.disable
        end
      end
      instance.entities = entities
      instance.shape = candidate.shape
      instance.values = candidate.values
      true
    end

    private def move_entity(entity : Garnet::Entity, from : Garnet::Entity?, to : Garnet::Entity) : Nil
      if world = entity.world
        world.reparent(entity, to)
      else
        from.try &.delete(entity)
        to << entity
      end
    end

    private def discard_entity(entity : Garnet::Entity, parent : Garnet::Entity?) : Nil
      if world = entity.world
        world.destroy(entity) unless entity.dead?
      else
        parent.try &.delete(entity)
        entity.kill!
      end
    end

    # Restores document sibling order by moving out-of-order children to the end.
    private def order_children(candidate : Plan, entities : Hash(String, Garnet::Entity)) : Nil
      desired = Hash(String, Array(Garnet::Entity)).new { |hash, key| hash[key] = [] of Garnet::Entity }
      candidate.drafts.each do |draft|
        if parent = draft.shape[1]
          desired[parent] << entities[draft.shape[0]]
        end
      end
      desired.each do |parent_id, wanted|
        parent = entities[parent_id]
        next if parent.dead?
        wanted = wanted.reject(&.dead?)
        members = wanted.to_set
        current = parent.children.select { |child| members.includes?(child) }
        next if current == wanted
        start = current.size == wanted.size ? (current.zip(wanted).index { |(have, want)| !have.same?(want) } || 0) : 0
        wanted[start..].each do |child|
          if world = child.world
            world.reparent(child, nil)
            world.reparent(child, parent)
          else
            parent.delete(child)
            parent << child
          end
        end
      end
    end

    private def check_boundary(world : Garnet::World?) : Nil
      if world && !world.at_boundary?
        raise Error.new("Apply the scene edit at a World boundary")
      end
    end

    private def check_live_entity(entity : Garnet::Entity, world : Garnet::World?, id : String) : Nil
      unless !entity.dead? && entity.world.same?(world)
        raise Error.new("#{id} is no longer active in the scene instance")
      end
    end

    private def plan(value : JSON::Any, collect : Proc(String, String, Nil)? = nil) : Plan
      document = object(value, "Document")
      if document["version"]?.try(&.as_i?) != 1
        raise Error.new("Unsupported scene document version")
      end
      document = expanded(value).as_h
      entities = {} of String => Garnet::Entity
      drafts = [] of NodePlan
      root_node = document["root"]? || raise Error.new("Scene requires a root entity")
      root = node(root_node, entities, drafts, 0, nil)
      component_types = drafts.to_h do |draft|
        {draft.shape[0], draft.initializers.map(&.registration.type_name).to_set}
      end
      drafts.each do |draft|
        draft.initializers.each do |entry|
          if entry.registration.dynamic? && @lenient_dynamic
            validate_dynamic_fields(entry.registration, entry.values, entry.location, component_types, collect, entry.references)
          else
            validate_fields(entry.registration.schema.fields, entry.values, entry.location, component_types, collect, entry.references)
          end
        end
      end
      Plan.new(root, entities, drafts)
    end

    private def node(value : JSON::Any, entities : Hash(String, Garnet::Entity), drafts : Array(NodePlan), depth : Int32,
                     parent : String?) : Garnet::Entity
      if depth > 64 || drafts.size >= 10_000
        raise Error.new("Scene entity limit exceeded")
      end
      data = object(value, "Scene node")
      id = string(data, "id", "Scene node")
      raise Error.new("Duplicate entity ID #{id}") if entities.has_key?(id)
      factory_id = string(data, "factory", id) if data.has_key?("factory")
      factory = if factory_id
                  @factories[factory_id]? || raise Error.new("Unknown scene factory #{factory_id} at #{id}")
                end
      active = true
      if flag = data["active"]?
        value = flag.as_bool?
        if value.nil?
          raise Error.new("Expected true or false at #{id}.active", code: "invalid_value", path: "#{id}.active",
            expected: "boolean", actual: flag.to_json)
        end
        active = value
      end
      entity = Garnet::Entity.new
      entities[id] = entity
      draft = NodePlan.new({id, parent, factory_id}, entity, factory, active)
      drafts << draft
      types = Set(String).new
      array(data, "components", id).each do |entry|
        component = object(entry, "Component on #{id}")
        type = string(component, "type", id)
        raise Error.new("Duplicate component #{type} at #{id}", code: "duplicate", path: "#{id}.#{type}") unless types.add?(type)
        registration = @components[type]? || begin
          if @lenient_dynamic
            placeholder = build_dynamic_registration(Schema.new(type, 1, [] of Field), type, removed: true)
            @components[type] = placeholder
            placeholder
          else
            raise Error.new("Unknown component #{type} at #{id}", code: "unknown_component", path: "#{id}.#{type}", actual: type)
          end
        end
        location = "#{id}.#{type}"
        version = component["version"]?.try(&.as_i?) || raise Error.new("Expected component version at #{location}")
        input = component["values"]? || raise Error.new("Missing values at #{location}")
        values = upgrade(type, version, object(input, location), location)
        draft.initializers << Initialization.new(registration, values, location)
      end
      array(data, "children", id).each do |child|
        node(child, entities, drafts, depth + 1, id)
      end
      entity
    end

    private def validate_dynamic_fields(registration : Registration, values : Values, location : String,
                                        component_types : Hash(String, Set(String)), collect : Proc(String, String, Nil)?,
                                        references : Set(String)?) : Nil
      return if registration.removed?
      registration.schema.fields.each do |field|
        path = "#{location}.#{field.key}"
        if value = values[field.key]? || field.default
          unless !field.required? && value.raw.nil?
            begin
              value = resolve_value(field, value, path, component_types, collect, references)
            rescue Error
              # Preserve existing authored value non-destructively; surfaced via
              # `Registry#dynamic_diagnostics` in the inspector.
            end
          end
          values[field.key] = value
        end
      end
    end

    private def validate_fields(fields : Array(Field), values : Values, location : String,
                                component_types : Hash(String, Set(String)), collect : Proc(String, String, Nil)?,
                                references : Set(String)?) : Nil
      if key = values.keys.find { |name| fields.none? { |field| field.key == name } }
        raise Error.new("Unknown property #{location}.#{key}", code: "unknown_property", path: "#{location}.#{key}",
          expected: "one of #{fields.join(", ", &.key)}", actual: key)
      end
      fields.each do |field|
        path = "#{location}.#{field.key}"
        if value = values[field.key]? || field.default
          unless !field.required? && value.raw.nil?
            value = resolve_value(field, value, path, component_types, collect, references)
          end
          values[field.key] = value
        elsif field.required?
          raise Error.new("Missing property #{path}", code: "missing_property", path: path)
        end
      end
    end

    private def resolve_value(field : Field, value : JSON::Any, path : String, component_types : Hash(String, Set(String)),
                              collect : Proc(String, String, Nil)?, references : Set(String)?) : JSON::Any
      return value if value.raw.nil? && !field.required?
      field.validate(value, path)
      case field.kind
      when .entity?
        resolve_entity_value(field, value, path, component_types, references)
      when .asset?
        resolve_asset_value(field, value, path, collect)
      when .action?
        action, args = read_action(value, field.event_slot, field.reference_type, path)
        validate_fields(action.schema.fields, args, path, component_types, collect, references)
        action_value(action.schema.id, action.schema.version, args)
      when .array?, .set?
        resolve_sequence_value(field, value, path, component_types, collect, references)
      when .map?
        resolve_map_value(field, value, path, component_types, collect, references)
      when .record?
        nested = value.as_h.dup
        validate_fields(field.fields, nested, path, component_types, collect, references)
        JSON::Any.new(nested)
      when .tagged_union?
        resolve_tagged_union_value(field, value, path, component_types, collect, references)
      else
        value
      end
    end

    private def resolve_entity_value(field : Field, value : JSON::Any, path : String,
                                     component_types : Hash(String, Set(String)),
                                     references : Set(String)?) : JSON::Any
      target = component_types[value.as_s]? ||
               raise Error.new("Unknown entity ID #{value.as_s} at #{path}", code: "unknown_entity", path: path, actual: value.as_s)
      if (type = field.reference_type) && !target.includes?(type)
        raise Error.new("#{path} requires component #{type} on #{value.as_s}")
      end
      field.required_components.try do |comps|
        comps.each do |comp|
          unless target.includes?(comp)
            raise Error.new("#{path} requires component #{comp} on #{value.as_s}")
          end
        end
      end
      references.try &.<<(value.as_s)
      value
    end

    private def resolve_asset_value(field : Field, value : JSON::Any, path : String,
                                    collect : Proc(String, String, Nil)?) : JSON::Any
      if type = field.reference_type
        unless asset_kind?(value.as_s) == type
          raise Error.new("#{path} requires an asset of type #{type}: #{value.as_s}")
        end
        collect.try &.call(type, value.as_s)
      end
      value
    end

    private def resolve_sequence_value(field : Field, value : JSON::Any, path : String,
                                       component_types : Hash(String, Set(String)),
                                       collect : Proc(String, String, Nil)?,
                                       references : Set(String)?) : JSON::Any
      element = field.element.not_nil!
      items = value.as_a.map_with_index do |item, index|
        resolve_value(element, item, "#{path}[#{index}]", component_types, collect, references)
      end
      if field.kind.set? && items.uniq.size != items.size
        raise Error.new("#{path} set elements must be unique", code: "duplicate", path: path)
      end
      JSON::Any.new(items)
    end

    private def resolve_map_value(field : Field, value : JSON::Any, path : String,
                                  component_types : Hash(String, Set(String)),
                                  collect : Proc(String, String, Nil)?,
                                  references : Set(String)?) : JSON::Any
      element = field.element.not_nil!
      resolved = {} of String => JSON::Any
      value.as_h.each do |k, v|
        resolved[k] = resolve_value(element, v, "#{path}.#{k}", component_types, collect, references)
      end
      JSON::Any.new(resolved)
    end

    private def resolve_tagged_union_value(field : Field, value : JSON::Any, path : String,
                                           component_types : Hash(String, Set(String)),
                                           collect : Proc(String, String, Nil)?,
                                           references : Set(String)?) : JSON::Any
      disc = field.tag_field || "type"
      nested = value.as_h.dup
      tag = nested[disc].as_s
      variant = field.variants.not_nil!.find { |item| item.tag == tag } ||
                raise Error.new("Unknown variant #{tag.inspect} at #{path}", code: "invalid_value", path: path)
      body = nested.reject(disc)
      validate_fields(variant.fields, body, path, component_types, collect, references)
      body[disc] = JSON::Any.new(tag)
      JSON::Any.new(body)
    end

    private def object(value : JSON::Any, location : String) : Values
      value.as_h? || raise Error.new("Expected object at #{location}")
    end

    private def string(data : Values, key : String, location : String) : String
      value = data[key]?.try(&.as_s?)
      raise Error.new("Expected nonempty #{key} at #{location}") if !value || value.empty?
      value
    end

    private def array(data : Values, key : String, location : String) : Array(JSON::Any)
      return [] of JSON::Any unless value = data[key]?
      value.as_a? || raise Error.new("Expected array for #{key} at #{location}")
    end
  end
end
