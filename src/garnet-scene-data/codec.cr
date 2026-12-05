require "garnet-math"
require "garnet-color"

module Garnet::SceneData
  # Marks a type as an authored scene schema.
  #
  # Arguments:
  # * `id` (required): stable, namespaced schema ID.
  # * `version` (default 1): current schema version. Register migrations for older versions.
  # * `live` (default `true`): whether a document edit updates the component in place.
  #
  # Combine with `include Garnet::SceneData::Authored`. See `Authored`.
  annotation Component
  end

  # Opts an instance variable of an `Authored` type into the schema.
  #
  # Arguments, all optional:
  # * `key`: serialized key. Defaults to the variable name. Pin it before renaming the variable.
  # * `min`, `max`: inclusive numeric bounds (per component for vectors).
  # * `default`: value used when the document omits the field. Defaults to the
  #   variable's initializer, if any.
  # * `asset`: makes a `String` field a typed asset reference of that kind.
  # * `slot`: makes an `ActionLink(E)` field an action link compatible with that `EventSlot(E)`.
  # * `label`: inspector label.
  # * `doc`: a longer explanation, shown as the field's tooltip.
  # * `group`: the inspector group the field is shown under.
  # * `visible_if`: `{"sibling_key", value}`; the field shows only while
  #   that sibling holds that value.
  # * `step`: the increment numeric controls move in.
  # * `read_only`: shows the value without letting it be edited.
  # * `units`: shown after numeric values, such as `"m"`.
  annotation Property
  end

  # Marks a runtime component whose values a `Snapshot` captures and restores.
  #
  # Takes `id` and `version` like `Component`. State is separate from authored
  # configuration: it is never written to the scene document.
  annotation State
  end

  # Marks an `Authored` struct as a declarative scene event action bound to an `EventSlot`.
  #
  # Arguments:
  # * `slot` (required): an `EventSlot(E)` constant (for example `Garnet::SceneData::Triggers::EVENT`).
  # * `id` (required): stable, namespaced action ID.
  # * `version` (default 1): current argument schema version.
  # * `label`, `category`, `description`: optional editor metadata.
  #
  # Combine with `include Garnet::SceneData::Authored` and define `def call(event : E) : Nil`.
  # Register via `registry.register_action(MyAction)` or `registry.register_all(MyNamespace)`.
  annotation Action
  end

  # Marks an `Authored` type as the schema of data assets: typed JSON
  # documents (one record) and tables (rows of records) that the editor
  # edits and games load with `Registry#load_data` and `Registry#load_table`.
  #
  # Arguments:
  # * `id` (required): stable, namespaced schema ID.
  # * `version` (default 1): current schema version. Register migrations
  #   for older versions with `Registry#migrate_data`.
  # * `label`, `category`, `description`: optional editor metadata.
  #
  # Data fields can't be entity references or action links: data assets
  # live outside any scene. See `DataDocument`.
  annotation Data
  end

  # Generates the schema, decoder and encoder of an annotated type.
  #
  # ```
  # @[Garnet::SceneData::Component(id: "example.gate", version: 2)]
  # struct Gate < Garnet::Component
  #   include Garnet::SceneData::Authored
  #
  #   @[Garnet::SceneData::Property(min: 24, max: 144)]
  #   getter width : Float64 = 64.0
  #
  #   def initialize(@width = 64.0)
  #   end
  # end
  #
  # registry.register(Gate) # or registry.register_all(MyGame)
  # ```
  #
  # Decoding calls `new` with one named argument per annotated variable, so
  # the constructor keeps ownership of validation. Variables without
  # `Property` stay runtime-owned: a live edit replaces only annotated fields
  # (with `copy_with`) and leaves the rest untouched.
  #
  # Types without `Component` or `State` can still include `Authored` to act as
  # nested `Record` fields of another type.
  #
  # Field kinds follow the Crystal type of each variable; see `Codec`.
  module Authored
    macro included
      # Returns the generated schema fields of this type.
      def self.scene_fields : ::Array(::Garnet::SceneData::Field)
        fields = [] of ::Garnet::SceneData::Field
        \{% for ivar in @type.instance_vars %}
          \{% if ann = ivar.annotation(::Garnet::SceneData::Property) %}
            \{% key = ann[:key] || ivar.name.stringify %}
            \{% nilable = ivar.type.nilable? %}
            \{% if ann[:slot] %}
              field = ::Garnet::SceneData::Field.action(\{{key}}, \{{ann[:slot]}}, required: !\{{nilable}}, label: \{{ann[:label]}})
            \{% else %}
              \{% default = ann[:default] %}
              \{% if default.is_a?(NilLiteral) && ivar.has_default_value? %}
                \{% default = ivar.default_value %}
              \{% end %}
              field = ::Garnet::SceneData::Codec.field(\{{key}}, \{{ivar.type}},
                minimum: \{{ann[:min]}}.try(&.to_f64), maximum: \{{ann[:max]}}.try(&.to_f64),
                default: \{% if default.is_a?(NilLiteral) %}nil\{% else %}::Garnet::SceneData::Codec.default((\{{default}}), \{{ivar.type}})\{% end %},
                asset: \{{ann[:asset]}}, label: \{{ann[:label]}})
            \{% end %}
            fields << field.describe(doc: \{{ann[:doc]}}, group: \{{ann[:group]}},
              visible_if: \{% if ann[:visible_if] %}{ \{{ann[:visible_if][0]}}, JSON.parse((\{{ann[:visible_if][1]}}).to_json) }\{% else %}nil\{% end %},
              step: \{{ann[:step]}}, read_only: \{{ann[:read_only]}}, units: \{{ann[:units]}})
          \{% end %}
        \{% end %}
        fields
      end

      # Decodes validated *properties* by calling `new` with each annotated field.
      def self.scene_read(properties : ::Garnet::SceneData::Properties) : self
        \{% begin %}
          new(
            \{% for ivar in @type.instance_vars %}
              \{% if ann = ivar.annotation(::Garnet::SceneData::Property) %}
                \{% key = ann[:key] || ivar.name.stringify %}
                \{% if ann[:slot] %}
                  \{{ivar.name}}: \{% if ivar.type.nilable? %}properties.action?(\{{key}}, \{{ann[:slot]}})\{% else %}properties.action(\{{key}}, \{{ann[:slot]}})\{% end %},
                \{% else %}
                  \{{ivar.name}}: ::Garnet::SceneData::Codec.decode(properties.raw(\{{key}}), \{{ivar.type}}, properties),
                \{% end %}
              \{% end %}
            \{% end %}
          )
        \{% end %}
      end

      # Encodes the annotated fields of this value.
      def scene_write : ::Hash(::String, ::JSON::Any)
        values = {} of ::String => ::JSON::Any
        \{% for ivar in @type.instance_vars %}
          \{% if ann = ivar.annotation(::Garnet::SceneData::Property) %}
            values[\{{ann[:key] || ivar.name.stringify}}] = ::Garnet::SceneData::Codec.encode(@\{{ivar.name}})
          \{% end %}
        \{% end %}
        values
      end

      # Returns a copy of `self` whose annotated fields come from *config*.
      # Runtime-owned variables keep their current values.
      def scene_update(config : self) : self
        \{% if @type < ::Garnet::Component && @type.instance_vars.any? { |ivar| !ivar.annotation(::Garnet::SceneData::Property) } %}
          copy_with(
            \{% for ivar in @type.instance_vars %}
              \{% if ivar.annotation(::Garnet::SceneData::Property) %}
                \{{ivar.name}}: config.@\{{ivar.name}},
              \{% end %}
            \{% end %}
          )
        \{% else %}
          config
        \{% end %}
      end

      @@__scene_binding : ::Garnet::SceneData::Binding(self)?

      # Returns the `Binding` generated from the `Component`, `State`, or `Action` annotation.
      def self.scene_binding : ::Garnet::SceneData::Binding(self)
        @@__scene_binding ||= begin
          \{% begin %}
          \{% ann = @type.annotation(::Garnet::SceneData::Component) || @type.annotation(::Garnet::SceneData::State) || @type.annotation(::Garnet::SceneData::Action) || @type.annotation(::Garnet::SceneData::Data) %}
          \{% unless ann %}
            \{% raise "#{@type} needs @[Garnet::SceneData::Component(id: ..., version: ...)], @[Garnet::SceneData::Data(id: ...)] or @[Garnet::SceneData::Action(slot: ..., id: ...)] to have a schema" %}
          \{% end %}
          ::Garnet::SceneData::Binding(self).new(
            ::Garnet::SceneData::Schema.new(\{{ann[:id]}}, \{{ann[:version] || 1}}, scene_fields,
              label: \{{ann[:label]}}, category: \{{ann[:category]}}, description: \{{ann[:description]}}),
            read: ->(properties : ::Garnet::SceneData::Properties) { scene_read(properties) },
            write: ->(value : self) { value.scene_write })
          \{% end %}
        end
      end

      # Reports whether the `Component` annotation allows live edits.
      def self.scene_live? : Bool
        \{% begin %}
          \{% ann = @type.annotation(::Garnet::SceneData::Component) %}
          \{% if ann && ann[:live] == false %} false \{% else %} true \{% end %}
        \{% end %}
      end
    end
  end

  # Returns the generated binding of an `Authored` type.
  def self.binding(type : T.class) : Binding(T) forall T
    type.scene_binding
  end

  # Maps Crystal types to field kinds and JSON values.
  #
  # Built in: `Bool`, numbers, `String` (text, or an asset with `asset:`),
  # `Garnet::Math::Vec2`, `Garnet::Math::Vec3`, `Garnet::Color`,
  # `Garnet::Math::Quaternion`, enums (option names in snake case),
  # `Array(T)`, nilable types (optional fields), `EntityReference(T)`,
  # `ActionLink(E)` (with `slot:`) and `Authored` records.
  #
  # Support another type by reopening this module with three overloads:
  #
  # ```
  # module Garnet::SceneData::Codec
  #   def self.kind(type : Angle.class) : FieldKind
  #     FieldKind::Number
  #   end
  #
  #   def self.decode(value : JSON::Any, type : Angle.class, context : Properties) : Angle
  #     Angle.degrees(value.as_f)
  #   end
  #
  #   def self.encode(value : Angle) : JSON::Any
  #     JSON::Any.new(value.degrees)
  #   end
  # end
  # ```
  module Codec
    # Returns the field kind of a scalar or vector type.
    def self.kind(type : Bool.class) : FieldKind
      FieldKind::Boolean
    end

    # :ditto:
    def self.kind(type : Number.class) : FieldKind
      FieldKind::Number
    end

    # :ditto:
    def self.kind(type : String.class) : FieldKind
      FieldKind::Text
    end

    # :ditto:
    def self.kind(type : Garnet::Math::Vec2.class) : FieldKind
      FieldKind::Vector2
    end

    # :ditto:
    def self.kind(type : Garnet::Math::Vec3.class) : FieldKind
      FieldKind::Vector3
    end

    # :ditto:
    def self.kind(type : Garnet::Color.class) : FieldKind
      FieldKind::Color
    end

    # :ditto:
    def self.kind(type : Garnet::Math::Quaternion.class) : FieldKind
      FieldKind::Quaternion
    end

    # :ditto:
    def self.kind(type : Garnet::Math::Vec4.class) : FieldKind
      FieldKind::Vector4
    end

    # :ditto:
    def self.kind(type : Garnet::Math::Vec3d.class) : FieldKind
      FieldKind::Vec3d
    end

    # :ditto:
    def self.kind(type : Garnet::Math::IVec2.class) : FieldKind
      FieldKind::IVec2
    end

    # :ditto:
    def self.kind(type : Garnet::Math::Rect.class) : FieldKind
      FieldKind::Rect
    end

    # :ditto:
    def self.kind(type : Time::Span.class) : FieldKind
      FieldKind::TimeSpan
    end

    # :ditto:
    def self.kind(type : Garnet::Animation::Curve.class) : FieldKind
      FieldKind::Curve
    end

    # Describes a field of Crystal *type*. Used by `Authored`.
    def self.field(key : String, type : T.class, *, minimum : Float64? = nil, maximum : Float64? = nil,
                   default : JSON::Any? = nil, asset : String? = nil, label : String? = nil,
                   required : Bool = true) : Field forall T
      {% if T.union? %}
        {% types = T.union_types.reject { |member| member == Nil } %}
        {% raise "Scene-data fields support only `T?` unions, not #{T}" unless types.size == 1 && T.nilable? %}
        field(key, {{types[0]}}, minimum: minimum, maximum: maximum, default: default, asset: asset,
          label: label, required: false)
      {% elsif T < ::Enum %}
        {% if T.annotation(::Flags) %}
          Field.bit_flags(key, T.names.reject { |name| name == "None" || name == "All" }.map(&.underscore),
            required: required, default: default, label: label)
        {% else %}
          Field.choice(key, T.names.map(&.underscore), required: required, default: default, label: label)
        {% end %}
      {% elsif T < ::Array %}
        Field.array(key, field("item", {{T.type_vars[0]}}, minimum: minimum, maximum: maximum, asset: asset),
          required: required, default: default, label: label)
      {% elsif T < ::Set %}
        Field.set(key, field("item", {{T.type_vars[0]}}, minimum: minimum, maximum: maximum, asset: asset),
          required: required, default: default, label: label)
      {% elsif T < ::Hash %}
        Field.map(key, field("value", {{T.type_vars[1]}}, minimum: minimum, maximum: maximum, asset: asset),
          required: required, default: default, label: label)
      {% elsif T.name.starts_with?("Garnet::SceneData::EntityReference(") %}
        Field.entity(key, {{T.type_vars[0]}}, required: required, default: default, label: label)
      {% elsif T < Garnet::Reflect::TaggedUnion %}
        Field.tagged_union(key, T.reflect_variants.map { |variant| Field.variant_from_reflect(variant) },
          tag_field: T.reflect_tag_field, required: required, default: default, label: label)
      {% elsif T < Authored %}
        Field.record(key, T.scene_fields, required: required, default: default, label: label)
      {% elsif T < Garnet::Reflect::Object %}
        Field.record(key, T.reflect_type_info.fields.map { |info| Field.from_reflect(info) },
          required: required, default: default, label: label)
      {% else %}
        kind = asset ? FieldKind::Asset : kind(T)
        Field.new(key, kind, required, minimum, maximum, default: default, reference_type: asset, label: label)
      {% end %}
    end

    # Converts an annotation default to JSON for a field of *type*.
    def self.default(value, type : T.class) : JSON::Any forall T
      {% if T.union? %}
        value.nil? ? JSON::Any.new(nil) : default(value, {{T.union_types.reject { |member| member == Nil }[0]}})
      {% elsif T < ::Number %}
        encode(T.new(value))
      {% elsif T < ::Enum %}
        encode(value.is_a?(Symbol) ? T.parse(value.to_s) : value.as(T))
      {% else %}
        encode(value.as(T))
      {% end %}
    end

    # Decodes a validated JSON *value* as *type*.
    def self.decode(value : JSON::Any, type : Bool.class, context : Properties) : Bool
      value.as_bool
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : String.class, context : Properties) : String
      value.as_s
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : Garnet::Math::Vec2.class, context : Properties) : Garnet::Math::Vec2
      items = floats(value)
      Garnet::Math::Vec2.new(items[0], items[1])
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : Garnet::Math::Vec3.class, context : Properties) : Garnet::Math::Vec3
      items = floats(value)
      Garnet::Math::Vec3.new(items[0], items[1], items[2])
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : Garnet::Color.class, context : Properties) : Garnet::Color
      items = floats(value)
      Garnet::Color.new(items[0], items[1], items[2], items[3]? || 1_f32)
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : Garnet::Math::Quaternion.class, context : Properties) : Garnet::Math::Quaternion
      items = floats(value)
      Garnet::Math::Quaternion.new(items[0], items[1], items[2], items[3])
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : Garnet::Math::Vec4.class, context : Properties) : Garnet::Math::Vec4
      items = floats(value)
      Garnet::Math::Vec4.new(items[0], items[1], items[2], items[3])
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : Garnet::Math::Vec3d.class, context : Properties) : Garnet::Math::Vec3d
      items = value.as_a.map { |item| Properties.number(item) || raise Error.new("Expected a number") }
      Garnet::Math::Vec3d.new(items[0], items[1], items[2])
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : Garnet::Math::IVec2.class, context : Properties) : Garnet::Math::IVec2
      items = value.as_a.map { |item| (Properties.number(item) || raise Error.new("Expected an integer")).to_i32 }
      Garnet::Math::IVec2.new(items[0], items[1])
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : Garnet::Math::Rect.class, context : Properties) : Garnet::Math::Rect
      items = floats(value)
      Garnet::Math::Rect.new(items[0], items[1], items[2], items[3])
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : Time::Span.class, context : Properties) : Time::Span
      seconds = Properties.number(value) || raise Error.new("Expected seconds")
      Time::Span.new(nanoseconds: (seconds * 1_000_000_000.0).round.to_i64)
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : Garnet::Animation::Curve.class, context : Properties) : Garnet::Animation::Curve
      Garnet::Reflect::Codec.from_json_any(value, Garnet::Animation::Curve)
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : EntityReference(C).class, context : Properties) : EntityReference(C) forall C
      context.reference(value.as_s, C)
    end

    # :ditto:
    def self.decode(value : JSON::Any, type : T.class, context : Properties) : T forall T
      {% if T.union? %}
        value.raw.nil? ? nil : decode(value, {{T.union_types.reject { |member| member == Nil }[0]}}, context)
      {% elsif T < ::Number %}
        T.new(Properties.number(value) || raise Error.new("Expected a number"))
      {% elsif T < ::Enum %}
        {% if T.annotation(::Flags) %}
          acc = T::None
          value.as_a.each { |item| acc |= T.parse(item.as_s) }
          acc
        {% else %}
          T.parse(value.as_s)
        {% end %}
      {% elsif T < ::Array %}
        value.as_a.map { |item| decode(item, {{T.type_vars[0]}}, context) }
      {% elsif T < ::Set %}
        result = Set({{T.type_vars[0]}}).new
        value.as_a.each { |item| result << decode(item, {{T.type_vars[0]}}, context) }
        result
      {% elsif T < ::Hash %}
        result = {} of String => {{T.type_vars[1]}}
        value.as_h.each { |k, v| result[k] = decode(v, {{T.type_vars[1]}}, context) }
        result
      {% elsif T < Garnet::Reflect::TaggedUnion %}
        Garnet::Reflect::Codec.from_json_any(value, T)
      {% elsif T < Authored %}
        T.scene_read(context.nested(value))
      {% elsif T < Garnet::Reflect::Object %}
        Garnet::Reflect::Codec.from_json_any(value, T)
      {% else %}
        {% raise "No Garnet::SceneData::Codec.decode for #{T}. Define kind, decode and encode overloads." %}
      {% end %}
    end

    # Encodes *value* as JSON.
    def self.encode(value : Nil) : JSON::Any
      JSON::Any.new(nil)
    end

    # :ditto:
    def self.encode(value : Bool | String) : JSON::Any
      JSON::Any.new(value)
    end

    # :ditto:
    def self.encode(value : Int) : JSON::Any
      JSON::Any.new(value.to_i64)
    end

    # :ditto:
    def self.encode(value : Float32) : JSON::Any
      JSON::Any.new(value.to_f64)
    end

    # :ditto:
    def self.encode(value : Float64) : JSON::Any
      JSON::Any.new(value)
    end

    # :ditto:
    def self.encode(value : ::Enum) : JSON::Any
      Garnet::Reflect::Codec.to_json_any(value)
    end

    # :ditto:
    def self.encode(value : ::Array) : JSON::Any
      JSON::Any.new(value.map { |item| encode(item) })
    end

    # :ditto:
    def self.encode(value : ::Set) : JSON::Any
      JSON::Any.new(value.map { |item| encode(item) })
    end

    # :ditto:
    def self.encode(value : ::Hash(String, _)) : JSON::Any
      result = {} of String => JSON::Any
      value.each { |k, v| result[k] = encode(v) }
      JSON::Any.new(result)
    end

    # :ditto:
    def self.encode(value : Garnet::Math::Vec2) : JSON::Any
      numbers(value.x, value.y)
    end

    # :ditto:
    def self.encode(value : Garnet::Math::Vec3) : JSON::Any
      numbers(value.x, value.y, value.z)
    end

    # :ditto:
    def self.encode(value : Garnet::Math::Vec4) : JSON::Any
      numbers(value.x, value.y, value.z, value.w)
    end

    # :ditto:
    def self.encode(value : Garnet::Math::Vec3d) : JSON::Any
      JSON::Any.new([JSON::Any.new(value.x), JSON::Any.new(value.y), JSON::Any.new(value.z)])
    end

    # :ditto:
    def self.encode(value : Garnet::Math::IVec2) : JSON::Any
      JSON::Any.new([JSON::Any.new(value.x.to_i64), JSON::Any.new(value.y.to_i64)])
    end

    # :ditto:
    def self.encode(value : Garnet::Math::Rect) : JSON::Any
      numbers(value.x, value.y, value.width, value.height)
    end

    # :ditto:
    def self.encode(value : Time::Span) : JSON::Any
      JSON::Any.new(value.total_seconds)
    end

    # :ditto:
    def self.encode(value : Garnet::Animation::Curve) : JSON::Any
      Garnet::Reflect::Codec.to_json_any(value)
    end

    # :ditto:
    def self.encode(value : Garnet::Reflect::TaggedUnion) : JSON::Any
      Garnet::Reflect::Codec.to_json_any(value)
    end

    # :ditto:
    def self.encode(value : Garnet::Reflect::Object) : JSON::Any
      Garnet::Reflect::Codec.to_json_any(value)
    end

    # :ditto:
    def self.encode(value : Garnet::Color) : JSON::Any
      numbers(value.red, value.green, value.blue, value.alpha)
    end

    # :ditto:
    def self.encode(value : Garnet::Math::Quaternion) : JSON::Any
      numbers(value.x, value.y, value.z, value.w)
    end

    # :ditto:
    def self.encode(value : EntityReference) : JSON::Any
      JSON::Any.new(value.id)
    end

    # :ditto:
    def self.encode(value : ActionLink) : JSON::Any
      value.to_value
    end

    # :ditto:
    def self.encode(value : T) : JSON::Any forall T
      {% if T.union? %}
        case value
        {% for member in T.union_types %}
          when {{member}} then encode(value.as({{member}}))
        {% end %}
        else
          raise Error.new("Unencodable value #{value.class}")
        end
      {% elsif T < Authored %}
        JSON::Any.new(value.scene_write)
      {% else %}
        {% raise "No Garnet::SceneData::Codec.encode for #{T}. Define kind, decode and encode overloads." %}
      {% end %}
    end

    private def self.floats(value : JSON::Any) : Array(Float32)
      value.as_a.map { |item| (Properties.number(item) || raise Error.new("Expected a number")).to_f32 }
    end

    private def self.numbers(*values : Float32) : JSON::Any
      JSON::Any.new(values.map { |item| encode(item) }.to_a)
    end
  end
end
