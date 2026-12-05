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
    Integer
    Text
    Asset
    Entity
    PersistentRef
    Action
    Vector2
    Vector3
    Vector4
    Vec3d
    IVec2
    Rect
    Color
    Quaternion
    TimeSpan
    Curve
    Gradient
    GameplayTag
    TagContainer
    Expression
    Enum
    BitFlags
    Array
    Map
    Set
    Record
    TaggedUnion

    # Returns the fixed component count of a vector-like kind, or `nil`.
    def components : Int32?
      case self
      when .vector2?, .i_vec2?                      then 2
      when .vector3?, .vec3d?                       then 3
      when .vector4?, .rect?, .color?, .quaternion? then 4
      end
    end

    # Reports whether this kind represents a scalar numeric value.
    def numeric? : Bool
      number? || integer? || time_span?
    end

    # Reports whether this kind accepts numeric bounds.
    def boundable? : Bool
      number? || integer? || time_span? || vector2? || vector3? || vector4? || vec3d? || i_vec2? || rect?
    end

    # Returns the lowercase name used in protocols and tool output.
    def label : String
      to_s.underscore
    end
  end

  # One tagged-union variant inside a `Field` of kind `FieldKind::TaggedUnion`.
  struct VariantField
    getter tag : String
    getter fields : ::Array(Field)

    def initialize(@tag : String, fields : Enumerable(Field))
      @fields = fields.to_a
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "tag", @tag
        json.field "fields", @fields
      end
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
    # Optional `Garnet::Expression` boolean predicate controlling inspector visibility.
    getter visible_if_expr : String?
    # Multi-component requirement for `FieldKind::Entity` or `FieldKind::PersistentRef`.
    getter required_components : ::Array(String)?
    # Discriminator key for `FieldKind::TaggedUnion` (defaults to `"type"`).
    getter tag_field : String?
    # The increment numeric controls move in.
    getter step : Float64?
    # Whether inspectors show the value without letting it be edited.
    getter? read_only : Bool = false
    # A unit shown after numeric values, such as `"m"` or `"°"`.
    getter units : String?
    @options : ::Array(String)?
    @children : ::Array(Field)?
    @variants : ::Array(VariantField)?

    # Creates a field. *options*, *element*, *fields*, and *variants* configure
    # `Enum`/`BitFlags`, `Array`/`Map`/`Set`, `Record`, and `TaggedUnion` kinds.
    #
    # Raises `ArgumentError` for an empty key, invalid bounds or a missing
    # kind-specific configuration.
    def initialize(@key, @kind, @required = true, @minimum = nil, @maximum = nil, *,
                   default : JSON::Any? = nil, @reference_type = nil, @event_slot = nil,
                   options : Enumerable(String)? = nil, element : Field? = nil,
                   fields : Enumerable(Field)? = nil, @label = nil,
                   @required_components = nil, @tag_field = nil,
                   variants : Enumerable(VariantField)? = nil)
      raise ArgumentError.new("Field key cannot be empty") if @key.empty?
      validate_bounds_config
      configure_kind(options, element, fields, variants)
      @default = default || (@kind.record? ? record_default : nil)
    end

    private def validate_bounds_config : Nil
      if (@minimum || @maximum) && !@kind.boundable?
        raise ArgumentError.new("Numeric bounds require a number or vector field")
      end
      low, high = @minimum, @maximum
      if (low && !low.finite?) || (high && !high.finite?) || (low && high && low > high)
        raise ArgumentError.new("Invalid bounds for #{@key}")
      end
    end

    private def configure_kind(options : Enumerable(String)?, element : Field?,
                               fields : Enumerable(Field)?, variants : Enumerable(VariantField)?) : Nil
      case @kind
      when .enum?, .bit_flags?
        names = options.try(&.to_a) || raise ArgumentError.new("#{@kind} field #{@key} requires options")
        if names.empty? || names.uniq.size != names.size || names.any?(&.empty?)
          raise ArgumentError.new("#{@kind} field #{@key} requires unique, nonempty options")
        end
        @options = names
      when .array?, .map?, .set?
        item = element || raise ArgumentError.new("#{@kind} field #{@key} requires an element field")
        @children = [item] of Field
      when .record?
        entries = fields.try(&.to_a) || raise ArgumentError.new("Record field #{@key} requires fields")
        if entries.map(&.key).uniq.size != entries.size
          raise ArgumentError.new("Record field #{@key} requires unique field keys")
        end
        @children = entries
      when .tagged_union?
        list = variants.try(&.to_a) || raise ArgumentError.new("TaggedUnion field #{@key} requires variants")
        if list.empty? || list.map(&.tag).uniq.size != list.size
          raise ArgumentError.new("TaggedUnion field #{@key} requires unique, nonempty variants")
        end
        @tag_field ||= "type"
        @variants = list
      end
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

    # Creates a whole-number integer field.
    def self.integer(key : String, *, required = true, minimum : Float64? = nil, maximum : Float64? = nil,
                     default : JSON::Any? = nil, label : String? = nil) : self
      new(key, :integer, required, minimum, maximum, default: default, label: label)
    end

    # Creates an untyped or multi-component entity reference field.
    def self.entity_ref(key : String, *, required = true, required_components : Enumerable(String)? = nil,
                        default : JSON::Any? = nil, label : String? = nil) : self
      comps = required_components.try(&.to_a)
      new(key, :entity, required, default: default, label: label, required_components: comps)
    end

    # Creates a cross-scene persistent entity GUID reference field.
    def self.persistent_ref(key : String, *, required = true, required_components : Enumerable(String)? = nil,
                            default : JSON::Any? = nil, label : String? = nil) : self
      comps = required_components.try(&.to_a)
      new(key, :persistent_ref, required, default: default, label: label, required_components: comps)
    end

    # Creates a `[x, y, z, w]` 4D vector field.
    def self.vector4(key : String, *, required = true, minimum : Float64? = nil, maximum : Float64? = nil,
                     default : JSON::Any? = nil, label : String? = nil) : self
      new(key, :vector4, required, minimum, maximum, default: default, label: label)
    end

    # Creates a double-precision `[x, y, z]` world-coordinate vector field.
    def self.vec3d(key : String, *, required = true, minimum : Float64? = nil, maximum : Float64? = nil,
                   default : JSON::Any? = nil, label : String? = nil) : self
      new(key, :vec3d, required, minimum, maximum, default: default, label: label)
    end

    # Creates a 2D integer `[x, y]` vector field.
    def self.ivec2(key : String, *, required = true, minimum : Float64? = nil, maximum : Float64? = nil,
                   default : JSON::Any? = nil, label : String? = nil) : self
      new(key, :i_vec2, required, minimum, maximum, default: default, label: label)
    end

    # Creates a `[x, y, width, height]` rectangle field.
    def self.rect(key : String, *, required = true, minimum : Float64? = nil, maximum : Float64? = nil,
                  default : JSON::Any? = nil, label : String? = nil) : self
      new(key, :rect, required, minimum, maximum, default: default, label: label)
    end

    # Creates a duration field serialized in seconds.
    def self.time_span(key : String, *, required = true, minimum : Float64? = nil, maximum : Float64? = nil,
                       default : JSON::Any? = nil, label : String? = nil) : self
      new(key, :time_span, required, minimum, maximum, default: default, label: label)
    end

    # Creates a field that stores one of the named *options*.
    def self.choice(key : String, options : Enumerable(String), *, required = true, default : JSON::Any? = nil,
                    label : String? = nil) : self
      new(key, :enum, required, default: default, options: options, label: label)
    end

    # Creates a bitmask flags field serialized as an array of active flag names.
    def self.bit_flags(key : String, options : Enumerable(String), *, required = true, default : JSON::Any? = nil,
                       label : String? = nil) : self
      new(key, :bit_flags, required, default: default, options: options, label: label)
    end

    # Creates a list whose items each match *element*. The element's key names items in diagnostics.
    def self.array(key : String, element : Field, *, required = true, default : JSON::Any? = nil,
                   label : String? = nil) : self
      new(key, :array, required, default: default, element: element, label: label)
    end

    # Creates a string-keyed map whose values each match *value*.
    def self.map(key : String, value : Field, *, required = true, default : JSON::Any? = nil,
                 label : String? = nil) : self
      new(key, :map, required, default: default, element: value, label: label)
    end

    # Creates a unique set whose items each match *element*.
    def self.set(key : String, element : Field, *, required = true, default : JSON::Any? = nil,
                 label : String? = nil) : self
      new(key, :set, required, default: default, element: element, label: label)
    end

    # Creates a nested object with its own *fields*.
    def self.record(key : String, fields : Enumerable(Field), *, required = true, default : JSON::Any? = nil,
                    label : String? = nil) : self
      new(key, :record, required, default: default, fields: fields, label: label)
    end

    # Creates a tagged sum-type field discriminated by *tag_field*.
    def self.tagged_union(key : String, variants : Enumerable(VariantField), *, tag_field : String = "type",
                          required = true, default : JSON::Any? = nil, label : String? = nil) : self
      new(key, :tagged_union, required, default: default, tag_field: tag_field, variants: variants, label: label)
    end

    # A copy with inspector metadata: *doc*, *group*, *visible_if* (a
    # sibling key and the value it must hold), *visible_if_expr* (a
    # `Garnet::Expression` boolean predicate), *step*, *read_only*,
    # *units*, and a *label*. Arguments left nil keep the current value.
    def describe(*, doc : String? = nil, group : String? = nil, visible_if : Tuple(String, JSON::Any)? = nil,
                 visible_if_expr : String? = nil, step : Number? = nil, read_only : Bool? = nil,
                 units : String? = nil, label : String? = nil) : self
      if step && !(step.to_f64.finite? && step > 0)
        raise ArgumentError.new("Field #{@key} needs a positive step")
      end
      copy = self
      doc.try { |value| copy.doc = value }
      group.try { |value| copy.group = value }
      visible_if.try { |value| copy.visible_if = value }
      visible_if_expr.try { |value| copy.visible_if_expr = value }
      step.try { |value| copy.step = value.to_f64 }
      copy.read_only = read_only unless read_only.nil?
      units.try { |value| copy.units = value }
      label.try { |value| copy.label = value }
      copy
    end

    protected setter doc : String?, group : String?, visible_if : Tuple(String, JSON::Any)?,
      visible_if_expr : String?, step : Float64?, read_only : Bool, units : String?, label : String?

    # Whether the field shows when its sibling values are *values* (see
    # `#visible_if` and `#visible_if_expr`).
    def visible?(values : Hash(String, JSON::Any)) : Bool
      if expr = @visible_if_expr
        return evaluate_visibility_expr(expr, values)
      end
      condition = @visible_if || return true
      values[condition[0]]? == condition[1]
    end

    private def evaluate_visibility_expr(source : String, values : Hash(String, JSON::Any)) : Bool
      schema = Garnet::Expression::Schema.new
      env = Garnet::Expression::HashEnvironment.new
      values.each do |sibling_key, raw_val|
        register_json_value(schema, env, sibling_key, raw_val)
      end
      Garnet::Expression.compile(source, schema).bool(env)
    rescue Garnet::Expression::Error | ArgumentError
      true
    end

    private def register_json_value(schema : Garnet::Expression::Schema,
                                    env : Garnet::Expression::HashEnvironment,
                                    sibling_key : String,
                                    raw_val : JSON::Any) : Nil
      case inner = raw_val.raw
      when Bool
        schema.variable(sibling_key, Garnet::Expression::Type::BOOL)
        env[sibling_key] = inner
      when Int64
        schema.variable(sibling_key, Garnet::Expression::Type::INT)
        env[sibling_key] = inner
      when Float64
        schema.variable(sibling_key, Garnet::Expression::Type::FLOAT)
        env[sibling_key] = inner
      when String
        schema.variable(sibling_key, Garnet::Expression::Type::STRING)
        env[sibling_key] = inner
      when Nil
        schema.variable(sibling_key, Garnet::Expression::Type::STRING.or_null)
        env[sibling_key] = nil
      end
    end

    # Returns the option names of an `Enum` or `BitFlags` field.
    def options : ::Array(String)?
      @options.try(&.dup)
    end

    # Returns the item/value field of an `Array`, `Map`, or `Set` field.
    def element : Field?
      @children.try(&.first?) if kind.array? || kind.map? || kind.set?
    end

    # Returns the nested fields of a `Record` field, or an empty array for other kinds.
    def fields : ::Array(Field)
      kind.record? ? @children.not_nil!.dup : [] of Field
    end

    # Returns the variants of a `TaggedUnion` field, or `nil`.
    def variants : ::Array(VariantField)?
      @variants.try(&.dup)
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
        required_components.try { |value| json.field "required_components", value }
        event_slot.try { |value| json.field "event_slot", value }
        label.try { |value| json.field "label", value }
        doc.try { |value| json.field "doc", value }
        group.try { |value| json.field "group", value }
        visible_if.try { |(sibling, value)| json.field("visible_if") { json.object { json.field "field", sibling; json.field "equals", value } } }
        visible_if_expr.try { |value| json.field "visible_if_expr", value }
        step.try { |value| json.field "step", value }
        json.field "read_only", true if read_only?
        units.try { |value| json.field "units", value }
        @options.try { |value| json.field "options", value }
        element.try { |value| json.field "element", value }
        json.field "fields", fields if kind.record?
        tag_field.try { |value| json.field "tag_field", value }
        @variants.try { |value| json.field "variants", value }
      end
    end

    private def record_default : JSON::Any?
      values = {} of String => JSON::Any
      fields.each do |field|
        if value = field.default
          values[field.key] = value
        elsif field.required?
          return
        end
      end
      JSON::Any.new(values)
    end

    # Checks the JSON shape of *value* without resolving references.
    protected def validate(value : JSON::Any, location : String) : Nil
      if kind.components
        validate_vector(value, location)
      elsif kind.array? || kind.set? || kind.map? || kind.record? || kind.tagged_union? || kind.bit_flags? || kind.tag_container?
        validate_structured(value, location)
      else
        validate_scalar(value, location)
      end
    end

    private def validate_scalar(value : JSON::Any, location : String) : Nil
      case kind
      when .boolean?
        raise invalid(location, "a boolean", value) if value.as_bool?.nil?
      when .integer?
        validate_integer(value, location)
      when .number?, .time_span?
        number = Properties.number(value)
        raise invalid(location, "a finite number", value) unless number && number.finite?
        check_number(number, location)
      when .text?, .expression?
        raise invalid(location, "text", value) if value.as_s?.nil?
      when .asset?, .entity?, .persistent_ref?, .gameplay_tag?
        text = value.as_s?
        raise invalid(location, "a nonempty ID", value) if text.nil? || text.empty?
      when .action?, .gradient?
        raise invalid(location, "an object", value) unless value.as_h?
      when .curve?
        raise invalid(location, "a curve object or key array", value) unless value.as_h? || value.as_a?
      when .enum?
        text = value.as_s?
        unless text && @options.not_nil!.includes?(text)
          raise invalid(location, "one of #{@options.not_nil!.join(", ")}", value)
        end
      end
    end

    private def validate_integer(value : JSON::Any, location : String) : Nil
      if int_val = value.as_i64?
        check_number(int_val.to_f64, location)
      elsif float_val = value.as_f?
        raise invalid(location, "an integer", value) unless float_val.finite? && float_val.trunc == float_val
        check_number(float_val, location)
      else
        raise invalid(location, "an integer", value)
      end
    end

    private def validate_vector(value : JSON::Any, location : String) : Nil
      items = value.as_a?
      count = kind.components.not_nil!
      unless items && (items.size == count || (kind.color? && items.size == 3))
        raise invalid(location, "#{count} numbers", value)
      end
      numbers = items.map_with_index do |item, index|
        item_loc = "#{location}[#{index}]"
        if kind.i_vec2?
          validate_integer(item, item_loc)
          Properties.number(item).not_nil!
        else
          number = Properties.number(item)
          raise invalid(item_loc, "a finite number", item) unless number && number.finite?
          check_number(number, item_loc) unless kind.color? || kind.quaternion?
          number
        end
      end
      if kind.quaternion? && numbers.sum { |number| number * number } <= 0
        raise invalid(location, "a nonzero quaternion", value)
      end
    end

    private def validate_structured(value : JSON::Any, location : String) : Nil
      case kind
      when .array?, .set?
        raise invalid(location, "an array", value) unless value.as_a?
      when .map?, .record?
        raise invalid(location, "an object", value) unless value.as_h?
      when .bit_flags?
        items = value.as_a? || raise invalid(location, "an array of flag names", value)
        allowed = @options.not_nil!
        items.each_with_index do |item, idx|
          name = item.as_s?
          unless name && allowed.includes?(name)
            raise invalid("#{location}[#{idx}]", "one of #{allowed.join(", ")}", item)
          end
        end
      when .tag_container?
        items = value.as_a? || raise invalid(location, "an array of gameplay tags", value)
        items.each_with_index do |item, idx|
          name = item.as_s?
          raise invalid("#{location}[#{idx}]", "a nonempty tag string", item) if name.nil? || name.empty?
        end
      when .tagged_union?
        obj = value.as_h? || raise invalid(location, "a tagged union object", value)
        disc = @tag_field || "type"
        tag = obj[disc]?.try(&.as_s?)
        allowed = @variants.not_nil!.map(&.tag)
        unless tag && allowed.includes?(tag)
          raise invalid("#{location}.#{disc}", "one of #{allowed.join(", ")}", obj[disc]? || JSON::Any.new(nil))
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
