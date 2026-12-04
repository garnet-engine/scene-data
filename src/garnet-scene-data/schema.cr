module Garnet::SceneData
  # The serialized shape of a schema field.
  #
  # Each kind has one JSON form:
  #
  # | Kind         | JSON                                     |
  # |--------------|------------------------------------------|
  # | `Boolean`    | `true`                                   |
  # | `Number`     | `1.5`                                    |
  # | `Text`       | `"label"`                                |
  # | `Asset`      | `"logical-id"` checked against its kind  |
  # | `Entity`     | `"document-node-id"`                     |
  # | `Action`     | `{"id": ..., "version": ..., "values": {...}}` |
  # | `Vector2`    | `[x, y]`                                 |
  # | `Vector3`    | `[x, y, z]`                              |
  # | `Color`      | `[r, g, b, a]` (or `[r, g, b]`)          |
  # | `Quaternion` | `[x, y, z, w]`, finite and nonzero       |
  # | `Enum`       | `"option"`, one of `Field#options`       |
  # | `Array`      | `[item, ...]`, each matching `Field#element` |
  # | `Record`     | `{"key": value, ...}` matching `Field#fields` |
  enum FieldKind
    Boolean
    Number
    Text
    Asset
    Entity
    Action
    Vector2
    Vector3
    Color
    Quaternion
    Enum
    Array
    Record
    DataReference

    # Returns the fixed component count of a vector-like kind, or `nil`.
    def components : Int32?
      case self
      when .vector2?    then 2
      when .vector3?    then 3
      when .color?      then 4
      when .quaternion? then 4
      end
    end

    # Returns the lowercase name used in protocols and tool output.
    def label : String
      to_s.underscore
    end
  end

  # Describes one serialized property of a `Schema`.
  #
  # Construct simple kinds with `Field.new(key, :number, ...)` and the others
  # with the class constructors such as `Field.vector3`, `Field.choice`,
  # `Field.array` and `Field.record`. Annotated Crystal types generate their
  # fields automatically; see `SceneData::Property`.
  struct Field
    # Returns the stable serialized key and the value kind.
    getter key : String, kind : FieldKind
    # Returns the inclusive numeric bounds. Vector kinds apply them per component.
    getter minimum : Float64?, maximum : Float64?
    # Reports whether a value (or a default) must be present.
    getter? required : Bool
    # Returns the value used when the document omits this field.
    getter default : JSON::Any?
    # Returns the component type (entity), asset kind (asset) or event type (action) this field references.
    getter reference_type : String?
    # Returns the event slot ID of an action field.
    getter event_slot : String?
    # Returns an optional human-readable label for inspectors.
    getter label : String?
    # A longer explanation, shown as the field's tooltip.
    getter doc : String?
    # The inspector group the field is shown under (fields without one come first).
    getter group : String?
    # Shows the field only while the sibling field named first holds the
    # value second, such as `{"kind", JSON::Any.new("spot")}`.
    getter visible_if : Tuple(String, JSON::Any)?
    # The increment numeric controls move in.
    getter step : Float64?
    # Whether inspectors show the value without letting it be edited.
    getter? read_only : Bool = false
    # A unit shown after numeric values, such as `"m"` or `"°"`.
    getter units : String?
    # Optional enum table reference backing a text choice field without rebuild.
    getter enum_table : String?
    @options : ::Array(String)?
    @children : ::Array(Field)?

    # Creates a field. *options*, *element* and *fields* configure `Enum`,
    # `Array` and `Record` kinds respectively.
    #
    # Raises `ArgumentError` for an empty key, invalid bounds or a missing
    # kind-specific configuration.
    def initialize(@key, @kind, @required = true, @minimum = nil, @maximum = nil, *,
                   default : JSON::Any? = nil, @reference_type = nil, @event_slot = nil,
                   options : Enumerable(String)? = nil, element : Field? = nil,
                   fields : Enumerable(Field)? = nil, @label = nil)
      raise ArgumentError.new("Field key cannot be empty") if @key.empty?
      if (@minimum || @maximum) && !(@kind.number? || @kind.vector2? || @kind.vector3?)
        raise ArgumentError.new("Numeric bounds require a number or vector field")
      end
      low, high = @minimum, @maximum
      if (low && !low.finite?) || (high && !high.finite?) || (low && high && low > high)
        raise ArgumentError.new("Invalid bounds for #{@key}")
      end
      case @kind
      when .enum?
        names = options.try(&.to_a) || raise ArgumentError.new("Enum field #{@key} requires options")
        if names.empty? || names.uniq.size != names.size || names.any?(&.empty?)
          raise ArgumentError.new("Enum field #{@key} requires unique, nonempty options")
        end
        @options = names
      when .array?
        item = element || raise ArgumentError.new("Array field #{@key} requires an element field")
        raise ArgumentError.new("Array elements cannot be actions") if item.kind.action?
        @children = [item] of Field
      when .record?
        entries = fields.try(&.to_a) || raise ArgumentError.new("Record field #{@key} requires fields")
        if entries.map(&.key).uniq.size != entries.size
          raise ArgumentError.new("Record field #{@key} requires unique field keys")
        end
        @children = entries
      end
      @default = default || (@kind.record? ? record_default : nil)
    end

    # Creates an entity reference that requires component *type* on its target.
    def self.entity(key : String, type : T.class, *, required = true, default : JSON::Any? = nil,
                    label : String? = nil) : self forall T
      {% unless T < Garnet::Component %}
        {% raise "A scene entity reference requires a Garnet component type" %}
      {% end %}
      new(key, :entity, required, default: default, reference_type: type.name, label: label)
    end

    # Creates a logical asset reference of *kind*.
    def self.asset(key : String, kind : String, *, required = true, default : JSON::Any? = nil,
                   label : String? = nil) : self
      new(key, :asset, required, default: default, reference_type: kind, label: label)
    end

    # Creates a link to a registered action compatible with *slot*.
    def self.action(key : String, slot : EventSlot(E), *, required = true, label : String? = nil) : self forall E
      new(key, :action, required, reference_type: E.name, event_slot: slot.id, label: label)
    end

    # Creates an `[x, y]` field.
    def self.vector2(key : String, *, required = true, minimum : Float64? = nil, maximum : Float64? = nil,
                     default : JSON::Any? = nil, label : String? = nil) : self
      new(key, :vector2, required, minimum, maximum, default: default, label: label)
    end

    # Creates an `[x, y, z]` field.
    def self.vector3(key : String, *, required = true, minimum : Float64? = nil, maximum : Float64? = nil,
                     default : JSON::Any? = nil, label : String? = nil) : self
      new(key, :vector3, required, minimum, maximum, default: default, label: label)
    end

    # Creates an `[r, g, b, a]` color field.
    def self.color(key : String, *, required = true, default : JSON::Any? = nil, label : String? = nil) : self
      new(key, :color, required, default: default, label: label)
    end

    # Creates an `[x, y, z, w]` rotation field.
    def self.quaternion(key : String, *, required = true, default : JSON::Any? = nil, label : String? = nil) : self
      new(key, :quaternion, required, default: default, label: label)
    end

    # Creates a field that stores one of the named *options*.
    def self.choice(key : String, options : Enumerable(String), *, required = true, default : JSON::Any? = nil,
                    label : String? = nil) : self
      new(key, :enum, required, default: default, options: options, label: label)
    end

    # Creates a list whose items each match *element*. The element's key names items in diagnostics.
    def self.array(key : String, element : Field, *, required = true, default : JSON::Any? = nil,
                   label : String? = nil) : self
      new(key, :array, required, default: default, element: element, label: label)
    end

    # Creates a nested object with its own *fields*.
    def self.record(key : String, fields : Enumerable(Field), *, required = true, default : JSON::Any? = nil,
                    label : String? = nil) : self
      new(key, :record, required, default: default, fields: fields, label: label)
    end

    # Creates a typed reference to a row in another data table (`{"table": "...", "row": "..."}`).
    def self.data_reference(key : String, schema_id : String? = nil, *, required = true, default : JSON::Any? = nil,
                            label : String? = nil) : self
      new(key, :data_reference, required, default: default, reference_type: schema_id, label: label)
    end

    # Creates a typed reference to a row in a data table of `Authored` data type *type*.
    def self.data_reference_of(key : String, type : T.class, *, required = true, default : JSON::Any? = nil,
                               label : String? = nil) : self forall T
      new(key, :data_reference, required, default: default, reference_type: T.scene_binding.schema.id, label: label)
    end

    # Creates a text field backed by an enum table (a table whose schema is `id` + `label`).
    def self.enum_table(key : String, table : String, *, required = true, default : JSON::Any? = nil,
                        label : String? = nil) : self
      new(key, :text, required, default: default, label: label).describe(enum_table: table)
    end

    # A copy with inspector metadata: *doc*, *group*, *visible_if* (a
    # sibling key and the value it must hold), *step*, *read_only* and
    # *units*, *enum_table*, and a *label*. Arguments left nil keep the current value.
    def describe(*, doc : String? = nil, group : String? = nil, visible_if : Tuple(String, JSON::Any)? = nil,
                 step : Number? = nil, read_only : Bool? = nil, units : String? = nil, label : String? = nil,
                 enum_table : String? = nil) : self
      if step && !(step.to_f64.finite? && step > 0)
        raise ArgumentError.new("Field #{@key} needs a positive step")
      end
      copy = self
      doc.try { |value| copy.doc = value }
      group.try { |value| copy.group = value }
      visible_if.try { |value| copy.visible_if = value }
      step.try { |value| copy.step = value.to_f64 }
      copy.read_only = read_only unless read_only.nil?
      units.try { |value| copy.units = value }
      label.try { |value| copy.label = value }
      enum_table.try { |value| copy.enum_table = value }
      copy
    end

    protected setter doc : String?, group : String?, visible_if : Tuple(String, JSON::Any)?, step : Float64?,
      read_only : Bool, units : String?, label : String?, enum_table : String?

    # Whether the field shows when its sibling values are *values* (see `#visible_if`).
    def visible?(values : Hash(String, JSON::Any)) : Bool
      condition = @visible_if || return true
      values[condition[0]]? == condition[1]
    end

    # Returns the option names of an `Enum` field.
    def options : ::Array(String)?
      @options.try(&.dup)
    end

    # Returns the item field of an `Array` field.
    def element : Field?
      @children.try(&.first?) if kind.array?
    end

    # Returns the nested fields of a `Record` field, or an empty array for other kinds.
    def fields : ::Array(Field)
      kind.record? ? @children.not_nil!.dup : [] of Field
    end

    # Writes this field's description for tools and inspection protocols.
    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "key", key
        json.field "kind", kind.label
        json.field "required", required?
        minimum.try { |value| json.field "minimum", value }
        maximum.try { |value| json.field "maximum", value }
        default.try { |value| json.field "default", value }
        reference_type.try { |value| json.field "reference_type", value }
        event_slot.try { |value| json.field "event_slot", value }
        label.try { |value| json.field "label", value }
        doc.try { |value| json.field "doc", value }
        group.try { |value| json.field "group", value }
        visible_if.try { |(sibling, value)| json.field("visible_if") { json.object { json.field "field", sibling; json.field "equals", value } } }
        step.try { |value| json.field "step", value }
        json.field "read_only", true if read_only?
        units.try { |value| json.field "units", value }
        enum_table.try { |value| json.field "enum_table", value }
        @options.try { |value| json.field "options", value }
        element.try { |value| json.field "element", value }
        json.field "fields", fields if kind.record?
      end
    end

    private def record_default : JSON::Any?
      values = {} of String => JSON::Any
      fields.each do |field|
        if value = field.default
          values[field.key] = value
        elsif field.required?
          return nil
        end
      end
      JSON::Any.new(values)
    end

    # Checks the JSON shape of *value* without resolving references.
    protected def validate(value : JSON::Any, location : String) : Nil
      case kind
      when .boolean?
        raise invalid(location, "a boolean", value) if value.as_bool?.nil?
      when .number?
        number = Properties.number(value)
        raise invalid(location, "a finite number", value) unless number && number.finite?
        check_number(number, location)
      when .text?, .asset?, .entity?
        text = value.as_s?
        if text.nil? || (!kind.text? && text.empty?)
          raise invalid(location, kind.text? ? "text" : "a nonempty ID", value)
        end
      when .action?
        raise invalid(location, "an action link", value) unless value.as_h?
      when .vector2?, .vector3?, .color?, .quaternion?
        items = value.as_a?
        count = kind.components.not_nil!
        unless items && (items.size == count || (kind.color? && items.size == 3))
          raise invalid(location, "#{count} numbers", value)
        end
        numbers = items.map_with_index do |item, index|
          number = Properties.number(item)
          raise invalid("#{location}[#{index}]", "a finite number", item) unless number && number.finite?
          check_number(number, "#{location}[#{index}]") unless kind.color? || kind.quaternion?
          number
        end
        if kind.quaternion? && numbers.sum { |part| part * part } <= 0
          raise invalid(location, "a nonzero quaternion", value)
        end
      when .enum?
        text = value.as_s?
        unless text && @options.not_nil!.includes?(text)
          raise invalid(location, "one of #{@options.not_nil!.join(", ")}", value)
        end
      when .array?
        raise invalid(location, "an array", value) unless value.as_a?
      when .record?
        raise invalid(location, "an object", value) unless value.as_h?
      when .data_reference?
        entry = value.as_h?
        unless entry && (entry.keys - %w[table row]).empty? &&
               entry["table"]?.try(&.as_s?).presence && entry["row"]?.try(&.as_s?).presence
          raise invalid(location, %(a data reference {"table": "...", "row": "..."}), value)
        end
      end
    end

    private def check_number(number : Float64?, location : String) : Nil
      raise Error.new("#{location} requires a finite number", code: "invalid_value", path: location, expected: "a finite number", actual: number.to_s) unless number && number.finite?
      if (low = minimum) && number < low
        raise Error.new("#{location} is below its minimum #{low}", code: "out_of_range", path: location, expected: ">= #{low}", actual: number.to_s)
      end
      if (high = maximum) && number > high
        raise Error.new("#{location} is above its maximum #{high}", code: "out_of_range", path: location, expected: "<= #{high}", actual: number.to_s)
      end
    end

    private def invalid(location : String, expected : String, value : JSON::Any) : Error
      Error.new("#{location} requires #{expected}", code: "invalid_value", path: location, expected: expected, actual: Error.describe(value))
    end
  end

  # A stable component or action ID, its current version and its fields.
  class Schema
    # Returns the stable namespaced ID and the current version.
    getter id : String, version : Int32
    # Optional editor display metadata.
    getter label : String?, category : String?, description : String?
    @fields : Array(Field)

    # Raises `ArgumentError` for an empty ID, a nonpositive version or duplicate field keys.
    def initialize(@id, @version, fields : Enumerable(Field), *,
                   @label = nil, @category = nil, @description = nil)
      @fields = fields.to_a.dup
      if @id.empty? || @version < 1 || @fields.map(&.key).uniq.size != @fields.size
        raise ArgumentError.new("Schema requires a stable ID, a positive version and unique field keys")
      end
    end

    # Returns a copy of the fields in declaration order.
    def fields : Array(Field)
      @fields.dup
    end

    # Returns the field with *key*, or `nil`.
    def field?(key : String) : Field?
      @fields.find(&.key.==(key))
    end

    # Whether this schema defines an enum table (`id` row key + a single `label` text field,
    # or `id` and `label` text fields), usable to back choice fields without a rebuild.
    def enum_table? : Bool
      return true if @fields.size == 1 && @fields[0].key == "label" && @fields[0].kind.text?
      @fields.size == 2 && @fields.all?(&.kind.text?) && @fields.map(&.key).sort == %w[id label]
    end

    # Writes this schema's description for tools and inspection protocols.
    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "id", id
        json.field "version", version
        label.try { |value| json.field "label", value }
        category.try { |value| json.field "category", value }
        description.try { |value| json.field "description", value }
        json.field "fields", @fields
      end
    end
  end

  # The inspector schema and the codec for an ordinary Crystal value.
  class Binding(T)
    # Returns the schema describing the encoded fields.
    getter schema : Schema

    # Couples *schema* with a decoder and an encoder.
    def initialize(@schema, *, @read : Proc(Properties, T), @write : Proc(T, Hash(String, JSON::Any)))
    end

    # Decodes validated *properties*.
    def read(properties : Properties) : T
      @read.call(properties)
    end

    # Encodes *value* as serialized field values.
    def write(value : T) : Hash(String, JSON::Any)
      @write.call(value)
    end
  end

  # Validated, versioned data passed to a code-owned component constructor.
  class Properties
    # Wraps validated *values*. *entities* resolves entity reference IDs.
    def initialize(@values : Hash(String, JSON::Any), @entities : Hash(String, Garnet::Entity),
                   @registry : Registry? = nil, @location : String = "Component")
      @values = @values.dup
    end

    # Reports whether *key* has a value (after defaults are applied).
    def has?(key : String) : Bool
      @values.has_key?(key)
    end

    # Returns the raw JSON value of *key*, or `nil` when absent.
    def []?(key : String) : JSON::Any?
      @values[key]?
    end

    # Returns the raw JSON value of *key*, or JSON `null` when absent.
    def raw(key : String) : JSON::Any
      @values[key]? || JSON::Any.new(nil)
    end

    # Returns a number field.
    def number(key : String) : Float64
      Properties.number(@values[key]) || raise Error.new("Property #{key} is not a number")
    end

    # Returns a text, asset or enum field.
    def text(key : String) : String
      @values[key].as_s
    end

    # Returns a boolean field.
    def boolean(key : String) : Bool
      @values[key].as_bool
    end

    # Returns a `Vector2` field.
    def vector2(key : String) : Tuple(Float64, Float64)
      items = numbers(key, 2)
      {items[0], items[1]}
    end

    # Returns a `Vector3` field.
    def vector3(key : String) : Tuple(Float64, Float64, Float64)
      items = numbers(key, 3)
      {items[0], items[1], items[2]}
    end

    # Returns a `Color` field as red, green, blue and alpha. A three-number color has alpha 1.
    def color(key : String) : Tuple(Float64, Float64, Float64, Float64)
      items = numbers(key, 3)
      {items[0], items[1], items[2], items[3]? || 1.0}
    end

    # Returns a `Quaternion` field as x, y, z and w.
    def quaternion(key : String) : Tuple(Float64, Float64, Float64, Float64)
      items = numbers(key, 4)
      {items[0], items[1], items[2], items[3]}
    end

    # Returns the option name of an `Enum` field.
    def choice(key : String) : String
      text(key)
    end

    # Returns the items of an `Array` field.
    def array(key : String) : Array(JSON::Any)
      @values[key].as_a
    end

    # Returns a nested `Record` field as properties with the same reference context.
    def record(key : String) : Properties
      nested(@values[key])
    end

    # Wraps a nested record *value* with this instance's reference context.
    def nested(value : JSON::Any) : Properties
      Properties.new(value.as_h, @entities, @registry, @location)
    end

    # Decodes *key* with the `Codec` for *type*.
    def decode(key : String, type : T.class) : T forall T
      Codec.decode(raw(key), type, self)
    end

    # Returns the live entity for an entity reference field.
    def entity(key : String) : Garnet::Entity
      @entities[text(key)]
    end

    # Returns a typed reference for an entity reference field.
    def entity(key : String, _type : T.class) : EntityReference(T) forall T
      EntityReference(T).new(text(key), entity(key))
    end

    # Returns a typed reference to the node *id* in this scene instance.
    def reference(id : String, _type : T.class) : EntityReference(T) forall T
      EntityReference(T).new(id, @entities[id]?)
    end

    # Returns a bound action link.
    def action(key : String, slot : EventSlot(E)) : ActionLink(E) forall E
      registry = @registry || raise Error.new("Action property requires a scene registry")
      registry.compile_action(slot, @values[key], @entities, "#{@location}.#{key}")
    end

    # Returns a bound action link, or `nil` for an absent or `null` value.
    def action?(key : String, slot : EventSlot(E)) : ActionLink(E)? forall E
      if (value = @values[key]?) && !value.raw.nil?
        action(key, slot)
      end
    end

    private def numbers(key : String, minimum : Int32) : Array(Float64)
      items = @values[key].as_a.map { |item| Properties.number(item) || raise Error.new("Property #{key} is not numeric") }
      raise Error.new("Property #{key} requires #{minimum} numbers") if items.size < minimum
      items
    end

    protected def self.number(value : JSON::Any) : Float64?
      value.as_f? || value.as_i64?.try(&.to_f64)
    end
  end
end
