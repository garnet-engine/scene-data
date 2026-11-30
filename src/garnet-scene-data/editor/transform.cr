require "../transform3d"

module Garnet::Editor
  alias Transform = SceneData::Transform3D

  enum TransformTool
    Select
    Move
    Rotate
    Scale
    Pan
    Orbit
    Place
  end

  # Preview writes to the live component, then publish a single authored transaction on release.
  class TransformGesture
    @entity : Entity
    @world : World
    @revision : UInt64
    @last_write : UInt64?
    @original : Transform
    @saved : SceneComponents::Transform3D
    @value : Transform
    @pivot : Vector
    @normal : Vector
    @anchor : Vector?
    @parent_inverse : Matrix
    @active = true

    def initialize(@document : SceneData::Document, @id : String, @viewport : ViewportProjection,
                   @start : Tuple(Float32, Float32), *, @tool = TransformTool::Move,
                   @axis : Int32? = nil, @snap : Float32? = nil)
      @entity = document.preview[id]
      @world = @entity.world || raise SceneData::Error.new("Transform editing requires a live World")
      @revision = document.revision
      @original = document.configuration(id, Transform::BINDING)
      @saved = @entity[SceneComponents::Transform3D]
      @value = @original
      scene = Scene.new
      matrix = scene.world_transform_3d(@entity)
      @pivot = Vector.new(matrix[0, 3], matrix[1, 3], matrix[2, 3])
      parent = @entity.parent.try { |node| scene.world_transform_3d(node) } || Matrix.identity
      @parent_inverse = parent.inverse_affine_3d? || raise SceneData::Error.new("The parent transform cannot be inverted")
      @normal = viewport.forward
      if @tool.move? && (axis = @axis)
        direction = basis(axis)
        perpendicular = direction.cross(@normal.cross(direction))
        if perpendicular.dot(perpendicular) > 1e-8_f32
          @normal = perpendicular.normalized
        end
      end
      @anchor = viewport.ray(*@start).on_plane(@pivot, @normal)
    end

    def move(point : Tuple(Float32, Float32)) : Nil
      return unless @active && @document.revision == @revision && !@entity.dead?
      if (last = @last_write) && @world.revision?(@entity, SceneComponents::Transform3D) != last
        raise SceneData::Error.new("Transform changed during the drag")
      end
      @value = case @tool
               when .move?   then translated(point)
               when .rotate? then rotated(point)
               when .scale?  then scaled(point)
               else               @original
               end
      @entity << @value.component
      @last_write = @world.revision?(@entity, SceneComponents::Transform3D)
    end

    def commit : Nil
      return unless @active
      cancel
      return if @value == @original
      @document.edit_live(expected_revision: @revision) do |draft|
        if origin = @document.override_origin(@id)
          instance, node = origin
          before = Transform::BINDING.write(@original)
          Transform::BINDING.write(@value).each do |key, value|
            draft.set_override(instance, node, Transform::TYPE, key, value) if before[key] != value
          end
        else
          draft.set_configuration(@id, Transform::BINDING, @value)
        end
      end
    end

    def cancel : Nil
      return unless @active
      @active = false
      if (last = @last_write) && !@entity.dead? && @world.revision?(@entity, SceneComponents::Transform3D) == last
        @entity << @saved
      end
    end

    private def translated(point : Tuple(Float32, Float32)) : Transform
      anchor = @anchor
      target = @viewport.ray(*point).on_plane(@pivot, @normal)
      return @original unless anchor && target
      delta = target - anchor
      if axis = @axis
        direction = basis(axis)
        delta = direction * rounded(delta.dot(direction))
      elsif @snap
        delta = Vector.new(rounded(delta.x), rounded(delta.y), rounded(delta.z))
      end
      x, y, z, _ = @parent_inverse.transform(delta.x, delta.y, delta.z, 0_f32)
      @original.copy_with(position: @original.position + Vector.new(x, y, z))
    end

    private def rotated(point : Tuple(Float32, Float32)) : Transform
      angle = (point[0] - @start[0] + @start[1] - point[1]) * 0.7_f32
      angle = (angle / 15_f32).round * 15 if @snap
      @original.copy_with(rotation: @original.rotation + basis(@axis || 1) * angle)
    end

    private def scaled(point : Tuple(Float32, Float32)) : Transform
      distance = (point[0] - @start[0] + @start[1] - point[1]) * 0.008_f32
      factor = ::Math.exp(distance.clamp(-4_f32, 4_f32))
      factor = ((factor * 4).round / 4).clamp(0.25_f32, 50_f32) if @snap
      scale = @original.scale
      if axis = @axis
        scale[axis] = (scale[axis] * factor).clamp(0.01_f32, 1000_f32)
      else
        3.times { |i| scale[i] = (scale[i] * factor).clamp(0.01_f32, 1000_f32) }
      end
      @original.copy_with(scale: scale)
    end

    private def basis(axis : Int32) : Vector
      vector = Vector.new
      vector[axis] = 1_f32
      vector
    end

    private def rounded(value : Float32) : Float32
      if step = @snap
        (value / step).round * step
      else
        value
      end
    end
  end
end
