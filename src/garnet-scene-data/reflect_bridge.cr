require "garnet-reflect"

module Garnet::SceneData
  # Maintained O(1) `GUID -> Entity` lookup resource backed by `World#index`.
  #
  # Lazily installed by `PersistentRef#resolve?` so repeated persistent
  # reference lookups avoid linear scans over the `PersistentId` store.
  class PersistentIdIndex
    getter index : Garnet::Index(PersistentId, String)

    def initialize(world : Garnet::World)
      @index = world.index(PersistentId, &.guid)
    end

    def resolve?(guid : String) : Garnet::Entity?
      if entity = @index.first?(guid)
        return entity unless entity.dead?
      end
      nil
    end
  end

  # Cross-scene persistent entity reference resolved against `PersistentId#guid`.
  struct PersistentRef
    getter guid : String

    def initialize(@guid : String)
      raise ArgumentError.new("PersistentRef guid cannot be empty") if @guid.empty?
    end

    # Resolves this reference to a live entity in *world* carrying a matching
    # `PersistentId`, or `nil` when absent or dead.
    def resolve?(world : Garnet::World) : Garnet::Entity?
      world.resource(PersistentIdIndex) { PersistentIdIndex.new(world) }.resolve?(@guid)
    end
  end

  # Untyped or multi-component entity reference resolved during scene instantiation.
  struct EntityRef
    getter id : String
    getter entity : Garnet::Entity?

    def initialize(@id : String, @entity : Garnet::Entity? = nil)
    end

    def resolve? : Garnet::Entity?
      entity = @entity
      return if entity.nil? || entity.dead?
      entity
    end
  end

  module Codec
    def self.kind(type : PersistentRef.class) : FieldKind
      FieldKind::PersistentRef
    end

    def self.decode(value : JSON::Any, type : PersistentRef.class, context : Properties) : PersistentRef
      PersistentRef.new(value.as_s)
    end

    def self.encode(value : PersistentRef) : JSON::Any
      JSON::Any.new(value.guid)
    end

    def self.kind(type : EntityRef.class) : FieldKind
      FieldKind::Entity
    end

    def self.decode(value : JSON::Any, type : EntityRef.class, context : Properties) : EntityRef
      id = value.as_s
      EntityRef.new(id, context.entity?(id))
    end

    def self.encode(value : EntityRef) : JSON::Any
      JSON::Any.new(value.id)
    end
  end

  class Properties
    # Returns the live entity for node *id* in this scene instance, or `nil`.
    def entity?(id : String) : Garnet::Entity?
      @entities[id]?
    end
  end

  struct Field
    # Converts a `Garnet::Reflect::VariantInfo` into a `SceneData::VariantField`.
    def self.variant_from_reflect(variant : Garnet::Reflect::VariantInfo) : VariantField
      VariantField.new(variant.tag, variant.fields.map { |child| from_reflect(child) })
    end

    # Converts a `Garnet::Reflect::FieldInfo` into a `SceneData::Field`,
    # preserving bounds, options, collections, tagged unions, and visibility rules.
    def self.from_reflect(info : Garnet::Reflect::FieldInfo) : Field
      kind = map_reflect_kind(info.kind)
      element = info.element.try { |child| from_reflect(child) }
      children = info.children.try(&.map { |child| from_reflect(child) })
      variants = info.variants.try(&.map { |variant| variant_from_reflect(variant) })
      field = Field.new(
        info.key,
        kind,
        info.required?,
        info.minimum,
        info.maximum,
        default: info.default,
        reference_type: info.reference_type,
        event_slot: info.event_slot,
        options: info.options,
        element: element,
        fields: children,
        label: info.label,
        required_components: info.required_components,
        tag_field: info.tag_field,
        variants: variants
      )
      apply_reflect_metadata(field, info)
    end

    private def self.apply_reflect_metadata(field : Field, info : Garnet::Reflect::FieldInfo) : Field
      vis_pair : Tuple(String, JSON::Any)? = nil
      vis_expr : String? = nil
      if vis = info.visibility
        if expr = vis.expression
          vis_expr = expr
        elsif (sibling = vis.field) && (expected = vis.equals)
          vis_pair = {sibling, expected}
        end
      end
      field.describe(
        doc: info.doc,
        group: info.group,
        visible_if: vis_pair,
        visible_if_expr: vis_expr,
        step: info.step,
        read_only: info.read_only?,
        units: info.units,
        label: info.label
      )
    end

    REFLECT_KIND_MAP = {
      Garnet::Reflect::FieldKind::Boolean       => FieldKind::Boolean,
      Garnet::Reflect::FieldKind::Integer       => FieldKind::Integer,
      Garnet::Reflect::FieldKind::Float         => FieldKind::Number,
      Garnet::Reflect::FieldKind::Text          => FieldKind::Text,
      Garnet::Reflect::FieldKind::Asset         => FieldKind::Asset,
      Garnet::Reflect::FieldKind::Entity        => FieldKind::Entity,
      Garnet::Reflect::FieldKind::PersistentRef => FieldKind::PersistentRef,
      Garnet::Reflect::FieldKind::Action        => FieldKind::Action,
      Garnet::Reflect::FieldKind::TimeSpan      => FieldKind::TimeSpan,
      Garnet::Reflect::FieldKind::Expression    => FieldKind::Expression,
      Garnet::Reflect::FieldKind::GameplayTag   => FieldKind::GameplayTag,
      Garnet::Reflect::FieldKind::Vector2       => FieldKind::Vector2,
      Garnet::Reflect::FieldKind::Vector3       => FieldKind::Vector3,
      Garnet::Reflect::FieldKind::Vector4       => FieldKind::Vector4,
      Garnet::Reflect::FieldKind::Vec3d         => FieldKind::Vec3d,
      Garnet::Reflect::FieldKind::IVec2         => FieldKind::IVec2,
      Garnet::Reflect::FieldKind::Rect          => FieldKind::Rect,
      Garnet::Reflect::FieldKind::Color         => FieldKind::Color,
      Garnet::Reflect::FieldKind::Quaternion    => FieldKind::Quaternion,
      Garnet::Reflect::FieldKind::Curve         => FieldKind::Curve,
      Garnet::Reflect::FieldKind::Gradient      => FieldKind::Gradient,
      Garnet::Reflect::FieldKind::TagContainer  => FieldKind::TagContainer,
      Garnet::Reflect::FieldKind::Enum          => FieldKind::Enum,
      Garnet::Reflect::FieldKind::BitFlags      => FieldKind::BitFlags,
      Garnet::Reflect::FieldKind::Array         => FieldKind::Array,
      Garnet::Reflect::FieldKind::Map           => FieldKind::Map,
      Garnet::Reflect::FieldKind::Set           => FieldKind::Set,
      Garnet::Reflect::FieldKind::Record        => FieldKind::Record,
      Garnet::Reflect::FieldKind::TaggedUnion   => FieldKind::TaggedUnion,
    }

    private def self.map_reflect_kind(kind : Garnet::Reflect::FieldKind) : FieldKind
      REFLECT_KIND_MAP.fetch(kind, FieldKind::Text)
    end
  end

  class Schema
    # Builds a `SceneData::Schema` directly from a `Garnet::Reflect::TypeInfo`.
    def self.from_reflect(info : Garnet::Reflect::TypeInfo) : Schema
      new(
        info.id,
        info.version,
        info.fields.map { |field| Field.from_reflect(field) },
        label: info.label,
        category: info.category,
        description: info.description
      )
    end
  end

  class Registry
    # Builds a `SceneData::Binding(T)` backed by `Garnet::Reflect::Object`.
    def self.reflect_binding(type : T.class) : Binding(T) forall T
      info = T.reflect_type_info
      schema = Schema.from_reflect(info)
      Binding(T).new(
        schema,
        read: ->(props : Properties) do
          raw = Hash(String, JSON::Any).new
          info.fields.each do |field|
            if val = props[field.key]?
              raw[field.key] = val
            end
          end
          T.reflect_from_json_hash(raw)
        end,
        write: ->(value : T) { value.reflect_to_json_hash }
      )
    end

    # Registers a `Garnet::Reflect::Object` component or state type directly
    # using its unified compile-time reflection metadata and streaming JSON codec.
    def register_reflected(type : T.class, *, live : Bool? = nil) : self forall T
      info = T.reflect_type_info
      binding = Registry.reflect_binding(T)
      if info.role.state?
        state(binding, T)
      else
        is_live = live.nil? ? info.live? : live
        register(binding, T, live: is_live) { |value| value }
        if info.fields.size <= 64 && !info.fields.any?(&.kind.entity?)
          if reg = @components[info.id]?
            reg.write_binary = ->(props : Properties, writer : Garnet::Reflect::BinaryWriter) do
              binding.read(props).reflect_write_binary(writer)
              nil
            end
            reg.make_binary = ->(reader : Garnet::Reflect::BinaryReader) do
              T.reflect_read_binary(reader).as(Garnet::Component)
            end
          end
        end
      end
      self
    end

    # Registers every concrete `Garnet::Component` in the program that includes
    # `Garnet::Reflect::Object` and has role `:component` or `:state`.
    def register_all_reflected : self
      {% begin %}
        {% for type in Garnet::Reflect::Object.includers %}
          {% if !type.abstract? && type.type_vars.empty? && type < Garnet::Component %}
            {% ann = type.annotation(Garnet::Reflect::Type) %}
            {% if ann && ann[:role] == :state %}
              register_reflected({{ type }}) unless state?({{ type }})
            {% elsif ann && ann[:role] == :component %}
              register_reflected({{ type }}) unless registered?({{ type }})
            {% end %}
          {% end %}
        {% end %}
      {% end %}
      self
    end
  end
end

module Garnet::Reflect
  module Codec
    def self.kind(type : Garnet::SceneData::PersistentRef.class) : FieldKind
      FieldKind::PersistentRef
    end

    def self.write_binary(writer : BinaryWriter, value : Garnet::SceneData::PersistentRef, quant : Quantization? = nil) : Nil
      writer.write_string(value.guid)
    end

    def self.read_binary(reader : BinaryReader, type : Garnet::SceneData::PersistentRef.class, quant : Quantization? = nil) : Garnet::SceneData::PersistentRef
      Garnet::SceneData::PersistentRef.new(reader.read_string)
    end

    def self.write_json(builder : JSON::Builder, value : Garnet::SceneData::PersistentRef) : Nil
      builder.string(value.guid)
    end

    def self.read_json(parser : JSON::PullParser, type : Garnet::SceneData::PersistentRef.class) : Garnet::SceneData::PersistentRef
      Garnet::SceneData::PersistentRef.new(parser.read_string)
    end
  end
end
