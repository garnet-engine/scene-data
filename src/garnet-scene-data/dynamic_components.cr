module Garnet::SceneData
  class Properties
    # Returns a copy of all validated property values.
    def raw_values : Hash(String, JSON::Any)
      @values.dup
    end
  end

  # Plain-data component bag storing values for dynamically registered game
  # components (defined in project source code without compiling them into the
  # editor binary).
  #
  # Multiple dynamic components on the same entity coexist cleanly inside one
  # `DynamicComponents` instance, keyed by component schema ID. Replacing the
  # struct via `world.set` / `entity <<` advances the `Garnet::World` revision
  # just like any compiled component.
  struct DynamicComponents < Garnet::Component
    getter entries : Hash(String, Registry::Values)

    def initialize(@entries : Hash(String, Registry::Values) = {} of String => Registry::Values)
    end

    def has?(schema_id : String) : Bool
      @entries.has_key?(schema_id)
    end

    def get?(schema_id : String) : Registry::Values?
      @entries[schema_id]?.try(&.dup)
    end

    def with_entry(schema_id : String, values : Registry::Values) : self
      copy = @entries.dup
      copy[schema_id] = values.dup
      DynamicComponents.new(copy)
    end

    def without_entry(schema_id : String) : self
      copy = @entries.dup
      copy.delete(schema_id)
      DynamicComponents.new(copy)
    end

    def empty? : Bool
      @entries.empty?
    end
  end

  # Diagnostic reported when an existing scene node holds a dynamic component
  # whose code definition changed or was removed.
  record DynamicDiagnostic,
    node_id : String,
    component_id : String,
    field : String?,
    code : String,
    message : String

  # Summary of changes applied by `Registry#sync_dynamic_schemas`.
  record DynamicSyncResult,
    added : Array(String),
    updated : Array(String),
    removed : Array(String) do
    def changed? : Bool
      !@added.empty? || !@updated.empty? || !@removed.empty?
    end
  end

  class Registry
    # Monotonic revision bumped whenever dynamic component schemas change.
    getter dynamic_revision : UInt64 = 0_u64

    # When `true`, dynamic components preserve unknown/out-of-range/removed
    # fields instead of raising during scene validation so live code edits never
    # break an open scene document.
    property? lenient_dynamic : Bool = false

    # Registers (or replaces) a dynamic component schema backed by
    # `DynamicComponents`. Never overwrites a compiled component registration.
    def register_dynamic(schema : Schema, *, type_name : String? = nil) : Nil
      if existing = @components[schema.id]?
        unless existing.dynamic?
          raise ArgumentError.new("Cannot override compiled scene component #{schema.id} with a dynamic schema")
        end
      end
      resolved_type = type_name || schema.id
      @components[schema.id] = build_dynamic_registration(schema, resolved_type, removed: false)
      @dynamic_revision &+= 1_u64
    end

    # Convenience overload accepting a `Garnet::Reflect::TypeInfo`.
    def register_dynamic(info : Garnet::Reflect::TypeInfo) : Nil
      register_dynamic(Schema.from_reflect(info), type_name: info.type_name)
    end

    # Unregisters a dynamic component schema. When *tombstone* is `true`
    # (default in editor lenient mode), keeps a hidden placeholder so existing
    # scene nodes referencing *id* continue to load and display non-destructively
    # until removed by the user.
    def unregister_dynamic(id : String, *, tombstone : Bool = @lenient_dynamic) : Bool
      existing = @components[id]?
      return false unless existing && existing.dynamic?
      if tombstone
        @components[id] = build_dynamic_registration(existing.schema, existing.type_name, removed: true)
      else
        @components.delete(id)
      end
      @dynamic_revision &+= 1_u64
      true
    end

    # Synchronizes the full set of live dynamic component schemas against
    # *infos*, adding new schemas, updating changed ones, and removing/tombstoning
    # any previously dynamic schemas no longer present.
    #
    # Compiled (built-in) schemas are never modified or removed.
    def sync_dynamic_schemas(infos : Enumerable(Garnet::Reflect::TypeInfo)) : DynamicSyncResult
      pairs = infos.map { |info| {Schema.from_reflect(info), info.type_name} }
      sync_dynamic_schemas(pairs)
    end

    # :ditto:
    def sync_dynamic_schemas(schemas : Enumerable(Tuple(Schema, String))) : DynamicSyncResult
      added = [] of String
      updated = [] of String
      removed = [] of String
      incoming_ids = Set(String).new

      schemas.each do |(schema, type_name)|
        incoming_ids << schema.id
        existing = @components[schema.id]?
        if existing.nil?
          @components[schema.id] = build_dynamic_registration(schema, type_name, removed: false)
          added << schema.id
        elsif existing.dynamic?
          if existing.removed? || existing.schema.to_json != schema.to_json || existing.type_name != type_name
            @components[schema.id] = build_dynamic_registration(schema, type_name, removed: false)
            existing.removed? ? (added << schema.id) : (updated << schema.id)
          end
        end
      end

      retire_missing_schemas(incoming_ids, removed)

      @dynamic_revision &+= 1_u64 unless added.empty? && updated.empty? && removed.empty?
      DynamicSyncResult.new(added, updated, removed)
    end

    private def retire_missing_schemas(incoming_ids : Set(String), removed : Array(String)) : Nil
      @components.keys.each do |id|
        existing = @components[id]
        next if !existing.dynamic? || existing.removed?
        next if incoming_ids.includes?(id)
        if @lenient_dynamic
          @components[id] = build_dynamic_registration(existing.schema, existing.type_name, removed: true)
        else
          @components.delete(id)
        end
        removed << id
      end
    end

    # Reports whether *id* is a dynamically registered component (active or tombstoned).
    def dynamic?(id : String) : Bool
      @components[id]?.try(&.dynamic?) || false
    end

    # Reports whether *id* was a dynamic component that has since been removed in code.
    def removed_dynamic?(id : String) : Bool
      @components[id]?.try { |reg| reg.dynamic? && reg.removed? } || false
    end

    # Lists all active dynamic component schemas.
    def dynamic_schemas : Array(Schema)
      @components.values.compact_map { |reg| reg.schema if reg.dynamic? && !reg.removed? }
    end

    # Inspects *document* and returns non-destructive diagnostics for any
    # dynamic component uses affected by schema edits (removed components,
    # extra/removed fields, missing required fields, or invalid field values).
    def dynamic_diagnostics(document : Document) : Array(DynamicDiagnostic)
      diagnostics = [] of DynamicDiagnostic
      document.nodes.each do |node|
        document.component_types(node.id).each do |type|
          reg = @components[type]?
          if reg.nil? || reg.removed?
            diagnostics << DynamicDiagnostic.new(
              node.id, type, nil, "removed_component",
              "Component '#{type}' is no longer defined in project code"
            )
            next
          end
          next unless reg.dynamic?
          raw = document.raw_component_values(node.id, type) || Values.new
          fields = reg.schema.fields
          raw.each do |key, val|
            field = fields.find { |field_def| field_def.key == key }
            unless field
              diagnostics << DynamicDiagnostic.new(
                node.id, type, key, "unknown_property",
                "Field '#{key}' is no longer defined on #{type}"
              )
              next
            end
            next if !field.required? && val.raw.nil?
            begin
              field.validate(val, "#{node.id}.#{type}.#{key}")
            rescue ex : Error
              diagnostics << DynamicDiagnostic.new(
                node.id, type, key, ex.code, ex.message || "Invalid value for #{key}"
              )
            end
          end
          diagnose_missing_fields(diagnostics, node, type, fields, raw)
        end
      end
      diagnostics
    end

    private def diagnose_missing_fields(diagnostics, node, type, fields, raw) : Nil
      fields.each do |field|
        if !raw.has_key?(field.key) && field.default.nil? && field.required?
          diagnostics << DynamicDiagnostic.new(
            node.id, type, field.key, "missing_property",
            "Required field '#{field.key}' has no value or default"
          )
        end
      end
    end

    private def build_dynamic_registration(schema : Schema, type_name : String, *, removed : Bool) : Registration
      id = schema.id
      make = ->(properties : Properties) do
        DynamicComponents.new({id => properties.raw_values}).as(Garnet::Component)
      end
      prepare = ->(entity : Garnet::Entity, properties : Properties) do
        vals = properties.raw_values
        -> do
          current = entity[DynamicComponents]? || DynamicComponents.new
          updated = current.with_entry(id, vals)
          if world = entity.world
            world.set(entity, updated)
          else
            entity << updated
          end
          nil
        end
      end
      remove = ->(entity : Garnet::Entity) do
        if current = entity[DynamicComponents]?
          updated = current.without_entry(id)
          if updated.empty?
            entity.delete(DynamicComponents)
          elsif world = entity.world
            world.set(entity, updated)
          else
            entity << updated
          end
        end
        nil
      end
      encode = ->(component : Garnet::Component) do
        component.as(DynamicComponents).get?(id) || Values.new
      end
      live = ->(entity : Garnet::Entity) do
        ref = entity.component_ref(DynamicComponents)
        comp = ref.get?
        if comp && comp.has?(id)
          {ref.revision, comp.as(Garnet::Component?)}
        else
          {nil.as(UInt64?), nil.as(Garnet::Component?)}
        end
      end
      Registration.new(schema, type_name, make, prepare, remove, encode, live, dynamic: true, removed: removed)
    end
  end
end
