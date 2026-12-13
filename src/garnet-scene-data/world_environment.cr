require "garnet-expression"
require "garnet-reflect"

module Garnet::SceneData
  # Zero-allocation `Garnet::Expression::Environment` reading live ECS components
  # on an entity and ECS resources on a `Garnet::World` via `garnet-reflect`.
  #
  # Paths resolve in order:
  # 1. Bound entity components: `"<alias>.<field>"` (e.g. `"stats.hp"` or `"pose.position"`)
  # 2. Bound ECS resources: `"<alias>.<field>"` (e.g. `"game.elapsed"`)
  #
  # Revision tracking queries the underlying `ComponentStore` revision when
  # available, so `Garnet::Expression::Memo` recomputes only when components
  # actually change.
  class WorldEnvironment < Garnet::Expression::Environment
    private struct ComponentBinding
      getter component_id : Int32
      getter field : Garnet::Reflect::FieldInfo

      def initialize(@component_id : Int32, @field : Garnet::Reflect::FieldInfo)
      end
    end

    private struct ResourceBinding
      getter crystal_type_id : Int32
      getter field : Garnet::Reflect::FieldInfo

      def initialize(@crystal_type_id : Int32, @field : Garnet::Reflect::FieldInfo)
      end
    end

    getter world : Garnet::World
    property entity : Garnet::Entity?
    @components = {} of String => ComponentBinding
    @resources = {} of String => ResourceBinding
    @resource_revision = 0_u64

    def initialize(@world : Garnet::World, @entity : Garnet::Entity? = nil)
    end

    # Exposes reflected component *type* under *alias_name* (defaults to its
    # `Reflect::TypeInfo#id`) and optionally registers it on *schema*.
    def bind_component(type : T.class, alias_name : String? = nil, *, schema : Garnet::Expression::Schema? = nil) : self forall T
      info = T.reflect_type_info
      prefix = alias_name || info.id
      comp_id = @world.component_id_for(T)
      info.fields.each do |field|
        next unless field.expose?
        key = prefix.empty? ? field.key : "#{prefix}.#{field.key}"
        @components[key] = ComponentBinding.new(comp_id, field)
      end
      schema.try &.register_reflected(info, prefix)
      self
    end

    # Exposes reflected ECS resource *type* under *alias_name* (defaults to its
    # `Reflect::TypeInfo#id`) and optionally registers it on *schema*.
    def bind_resource(type : T.class, alias_name : String? = nil, *, schema : Garnet::Expression::Schema? = nil) : self forall T
      info = T.reflect_type_info
      prefix = alias_name || info.id
      info.fields.each do |field|
        next unless field.expose?
        key = prefix.empty? ? field.key : "#{prefix}.#{field.key}"
        @resources[key] = ResourceBinding.new(T.crystal_type_id, field)
      end
      schema.try &.register_reflected(info, prefix)
      self
    end

    # Bumps the resource revision counter when a bound ECS resource was mutated
    # so `Garnet::Expression::Memo` invalidates dependent expressions.
    def bump_resource_revision : Nil
      @resource_revision += 1_u64
    end

    def fetch(path : Garnet::Expression::Path) : Garnet::Expression::Value
      key = path.key
      if binding = @components[key]?
        ent = @entity || return
        return read_component_value(ent, binding)
      end
      if binding = @resources[key]?
        slot = @world.resource_slot_by_crystal_type_id?(binding.crystal_type_id) || return
        return read_resource_value(slot, binding.field)
      end
      nil
    end

    def revision(path : Garnet::Expression::Path) : UInt64?
      key = path.key
      if binding = @components[key]?
        ent = @entity || return 0_u64
        return 0_u64 if ent.dead?
        return @world.store_by_id?(binding.component_id).try(&.has?(ent.handle.slot)) ? @world.revision : 0_u64
      end
      return @resource_revision if @resources.has_key?(key)
      nil
    end

    private def read_component_value(ent : Garnet::Entity, binding : ComponentBinding) : Garnet::Expression::Value
      field = binding.field
      cid = binding.component_id
      idx = field.index
      case field.kind
      when .vector2?, .i_vec2?
        Garnet::Math::Vec2.new(
          to_f32(@world.read_reflected_scalar(ent, cid, idx, 0)),
          to_f32(@world.read_reflected_scalar(ent, cid, idx, 1))
        )
      when .vector3?, .vec3d?
        Garnet::Math::Vec3.new(
          to_f32(@world.read_reflected_scalar(ent, cid, idx, 0)),
          to_f32(@world.read_reflected_scalar(ent, cid, idx, 1)),
          to_f32(@world.read_reflected_scalar(ent, cid, idx, 2))
        )
      when .color?
        Garnet::Color.new(
          to_f32(@world.read_reflected_scalar(ent, cid, idx, 0)),
          to_f32(@world.read_reflected_scalar(ent, cid, idx, 1)),
          to_f32(@world.read_reflected_scalar(ent, cid, idx, 2)),
          to_f32(@world.read_reflected_scalar(ent, cid, idx, 3))
        )
      else
        scalar_to_expr(@world.read_reflected_scalar(ent, cid, idx), field)
      end
    end

    private def read_resource_value(slot : Garnet::World::ResourceSlot, field : Garnet::Reflect::FieldInfo) : Garnet::Expression::Value
      idx = field.index
      case field.kind
      when .vector2?, .i_vec2?
        Garnet::Math::Vec2.new(
          to_f32(slot.reflect_read_scalar(idx, 0)),
          to_f32(slot.reflect_read_scalar(idx, 1))
        )
      when .vector3?, .vec3d?
        Garnet::Math::Vec3.new(
          to_f32(slot.reflect_read_scalar(idx, 0)),
          to_f32(slot.reflect_read_scalar(idx, 1)),
          to_f32(slot.reflect_read_scalar(idx, 2))
        )
      when .color?
        Garnet::Color.new(
          to_f32(slot.reflect_read_scalar(idx, 0)),
          to_f32(slot.reflect_read_scalar(idx, 1)),
          to_f32(slot.reflect_read_scalar(idx, 2)),
          to_f32(slot.reflect_read_scalar(idx, 3))
        )
      else
        scalar_to_expr(slot.reflect_read_scalar(idx), field)
      end
    end

    private def scalar_to_expr(raw : Garnet::Reflect::ScalarValue, field : Garnet::Reflect::FieldInfo) : Garnet::Expression::Value
      if field.kind.enum? && raw.is_a?(String)
        enum_name = field.type_name.gsub(/::/, "_").underscore
        return Garnet::Expression::EnumValue.new(enum_name, raw)
      end
      case raw
      when Nil, Bool, Int64, Float64, String then raw
      end
    end

    private def to_f32(val : Garnet::Reflect::ScalarValue) : Float32
      case val
      when Float64 then val.to_f32
      when Int64   then val.to_f32
      else              0_f32
      end
    end
  end
end
