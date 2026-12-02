require "json"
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

  # The axes the transform gizmo shows and drags along: the world's, or the
  # selected node's own. Scale always runs along the node's own axes.
  enum TransformSpace
    World
    Local
  end

  # What rotate and scale turn around: the node's origin, or the center of
  # its bounds in the viewport.
  enum PivotMode
    Pivot
    Center
  end

  # Snap steps for each transform tool, and whether Move snaps onto the
  # surface or the nearest vertex under the pointer. The editor saves them
  # with its layout.
  class SnapSettings
    include JSON::Serializable

    def_equals_and_hash enabled?, move_step, angle_step, scale_step, surface?, vertex?

    # Whether snapping applies at all.
    property? enabled : Bool = false
    # Move step in world units.
    property move_step : Float32 = 0.25_f32
    # Rotate step in degrees.
    property angle_step : Float32 = 15_f32
    # Scale factor step.
    property scale_step : Float32 = 0.25_f32
    # Free moves land on the geometry under the pointer.
    property? surface : Bool = false
    # Free moves land on the nearest mesh vertex under the pointer.
    property? vertex : Bool = false

    def initialize(@enabled = false, @move_step = 0.25_f32, @angle_step = 15_f32, @scale_step = 0.25_f32,
                   @surface = false, @vertex = false)
      validate
    end

    def after_initialize
      validate
    end

    # *value* rounded to the move step when snapping.
    def move(value : Float32) : Float32
      enabled? ? (value / move_step).round * move_step : value
    end

    # *degrees* rounded to the angle step when snapping.
    def angle(degrees : Float32) : Float32
      enabled? ? (degrees / angle_step).round * angle_step : degrees
    end

    # *factor* rounded to the scale step (and at least one step) when snapping.
    def scale(factor : Float32) : Float32
      enabled? ? {(factor / scale_step).round * scale_step, scale_step}.max : factor
    end

    private def validate : Nil
      {move_step, angle_step, scale_step}.each do |step|
        raise ArgumentError.new("Snap steps must be finite and positive") unless step.finite? && step > 0
      end
    end
  end

  # Drags a node's `Transform3D` with the Move, Rotate or Scale tool.
  #
  # Each move previews by writing the live component; `#commit` publishes
  # one authored, undoable edit and `#cancel` restores the frame.
  class TransformGesture
    alias Point = Tuple(Float32, Float32)

    @entity : Entity
    @world : World
    @revision : UInt64
    @last_write : UInt64?
    @original : Transform
    @saved : SceneComponents::Transform3D
    @value : Transform
    @origin : Vector
    @center : Vector
    @axes : StaticArray(Vector, 3)
    @rotation : StaticArray(Vector, 3)
    @normal : Vector
    @anchor : Vector?
    @parent_inverse : Matrix
    @active = true

    # Starts a drag of node *id* at window point *start*. *axis* constrains
    # it to one axis (0 x, 1 y, 2 z) of *space*; *center* is the world point
    # rotate and scale turn around (the node's origin when nil). *surface*
    # and *vertex* find the world point a free move snaps to.
    def initialize(@document : SceneData::Document, @id : String, @viewport : ViewportProjection,
                   @start : Point, *, @tool = TransformTool::Move, @axis : Int32? = nil,
                   @space = TransformSpace::World, center : Vector? = nil, @snap = SnapSettings.new,
                   @surface : Proc(Point, Vector?)? = nil, @vertex : Proc(Point, Vector?)? = nil)
      raise ArgumentError.new("Transform axis must be 0, 1 or 2") if (axis = @axis) && !(0..2).includes?(axis)
      @entity = document.preview[id]
      @world = @entity.world || raise SceneData::Error.new("Transform editing requires a live World")
      @revision = document.revision
      @original = document.configuration(id, Transform::BINDING)
      @saved = @entity[SceneComponents::Transform3D]
      @value = @original
      scene = Scene.new
      matrix = scene.world_transform_3d(@entity)
      @origin = Vector.new(matrix[0, 3], matrix[1, 3], matrix[2, 3])
      @center = center || @origin
      @rotation = TransformGesture.columns(matrix)
      @axes = @space.local? ? @rotation : StaticArray[basis(0), basis(1), basis(2)]
      parent = @entity.parent.try { |node| scene.world_transform_3d(node) } || Matrix.identity
      @parent_inverse = parent.inverse_affine_3d? || raise SceneData::Error.new("The parent transform cannot be inverted")
      @normal = viewport.forward
      if @tool.move? && (axis = @axis)
        direction = @axes[axis]
        perpendicular = direction.cross(@normal.cross(direction))
        @normal = perpendicular.normalized if perpendicular.dot(perpendicular) > 1e-8_f32
      end
      @anchor = viewport.ray(*@start).on_plane(@origin, @normal)
    end

    # The value the drag would commit now.
    getter value : Transform

    def move(point : Point) : Nil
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

    # The unit X, Y and Z axes of *matrix*'s rotation, without scale.
    def self.columns(matrix : Matrix) : StaticArray(Vector, 3)
      StaticArray(Vector, 3).new do |column|
        vector = Vector.new(matrix[0, column], matrix[1, column], matrix[2, column])
        vector.normalized? || Vector.new.tap { |unit| unit[column] = 1_f32 }
      end
    end

    private def translated(point : Point) : Transform
      target = if @axis.nil? && @snap.enabled?
                 (@snap.vertex? ? @vertex.try(&.call(point)) : nil) ||
                   (@snap.surface? ? @surface.try(&.call(point)) : nil)
               end
      delta = if target
                target - @origin
              else
                anchor = @anchor
                hit = @viewport.ray(*point).on_plane(@origin, @normal)
                return @original unless anchor && hit
                constrained(hit - anchor)
              end
      @original.copy_with(position: local_position(@origin + delta))
    end

    # *delta* along the dragged axis, or snapped along each axis of the space.
    private def constrained(delta : Vector) : Vector
      if axis = @axis
        direction = @axes[axis]
        direction * @snap.move(delta.dot(direction))
      else
        @axes[0] * @snap.move(delta.dot(@axes[0])) + @axes[1] * @snap.move(delta.dot(@axes[1])) +
          @axes[2] * @snap.move(delta.dot(@axes[2]))
      end
    end

    private def rotated(point : Point) : Transform
      axis = @axes[@axis || 1]
      degrees = @snap.angle(drag_angle(point, axis))
      turn = TransformGesture.rotation(axis, degrees * Transform::DEGREES)
      # The node's own rotation is its world rotation without the parent's.
      local = TransformGesture.columns(@original.component.matrix)
      parent = StaticArray(Vector, 3).new { |column| mul(@rotation, column_of_transpose(local, column)) }
      turned = StaticArray(Vector, 3).new { |column| mul_transpose(parent, mul(turn, @rotation[column])) }
      rotation = Transform.from(SceneComponents::Transform3D.new(matrix_of(turned))).rotation
      origin = @center + mul(turn, @origin - @center)
      @original.copy_with(rotation: rotation, position: local_position(origin))
    end

    # The drag's angle in degrees around *axis*: the pointer's turn around
    # the projected center, counterclockwise when the axis faces the viewer.
    # Falls back to the horizontal drag when the center is off screen.
    private def drag_angle(point : Point, axis : Vector) : Float32
      center = @viewport.project(@center)
      if center && distance(@start, center) > 4 && distance(point, center) > 4
        start = ::Math.atan2(@start[1] - center[1], @start[0] - center[0])
        current = ::Math.atan2(point[1] - center[1], point[0] - center[0])
        turn = current - start
        turn -= 2 * ::Math::PI if turn > ::Math::PI
        turn += 2 * ::Math::PI if turn < -::Math::PI
        degrees = (turn * 180 / ::Math::PI).to_f32
        axis.dot(@viewport.forward) < 0 ? -degrees : degrees
      else
        (point[0] - @start[0] + @start[1] - point[1]) * 0.7_f32
      end
    end

    private def scaled(point : Point) : Transform
      distance = (point[0] - @start[0] + @start[1] - point[1]) * 0.008_f32
      factor = @snap.scale(::Math.exp(distance.clamp(-4_f32, 4_f32)).to_f32).clamp(0.01_f32, 50_f32)
      scale = @original.scale
      factors = Vector.new(1_f32, 1_f32, 1_f32)
      if axis = @axis
        factors[axis] = factor
      else
        factors = Vector.new(factor, factor, factor)
      end
      3.times { |index| scale[index] = (scale[index] * factors[index]).clamp(0.01_f32, 1000_f32) }
      # Scaling about a center moves the origin along the node's own axes.
      offset = @origin - @center
      moved = @rotation[0] * (offset.dot(@rotation[0]) * factors.x) + @rotation[1] * (offset.dot(@rotation[1]) * factors.y) +
              @rotation[2] * (offset.dot(@rotation[2]) * factors.z)
      @original.copy_with(scale: scale, position: local_position(@center + moved))
    end

    private def local_position(world : Vector) : Vector
      x, y, z, _ = @parent_inverse.transform(world.x, world.y, world.z)
      Vector.new(x, y, z)
    end

    # The rotation by *radians* around unit *axis* (Rodrigues), as columns.
    def self.rotation(axis : Vector, radians : Float32) : StaticArray(Vector, 3)
      c = ::Math.cos(radians).to_f32
      s = ::Math.sin(radians).to_f32
      t = 1_f32 - c
      x, y, z = axis.x, axis.y, axis.z
      StaticArray[
        Vector.new(t*x*x + c, t*x*y + s*z, t*x*z - s*y),
        Vector.new(t*x*y - s*z, t*y*y + c, t*y*z + s*x),
        Vector.new(t*x*z + s*y, t*y*z - s*x, t*z*z + c),
      ]
    end

    private def mul(columns : StaticArray(Vector, 3), vector : Vector) : Vector
      columns[0] * vector.x + columns[1] * vector.y + columns[2] * vector.z
    end

    # Transpose(*columns*) times *vector*.
    private def mul_transpose(columns : StaticArray(Vector, 3), vector : Vector) : Vector
      Vector.new(columns[0].dot(vector), columns[1].dot(vector), columns[2].dot(vector))
    end

    # Column *index* of transpose(*columns*).
    private def column_of_transpose(columns : StaticArray(Vector, 3), index : Int32) : Vector
      Vector.new(columns[0][index], columns[1][index], columns[2][index])
    end

    private def matrix_of(columns : StaticArray(Vector, 3)) : Matrix
      a, b, c = columns[0], columns[1], columns[2]
      Matrix.new(StaticArray[a.x, a.y, a.z, 0_f32, b.x, b.y, b.z, 0_f32, c.x, c.y, c.z, 0_f32, 0_f32, 0_f32, 0_f32, 1_f32])
    end

    private def distance(a : Point, b : Point) : Float32
      ::Math.sqrt((a[0] - b[0]) ** 2 + (a[1] - b[1]) ** 2).to_f32
    end

    private def basis(axis : Int32) : Vector
      vector = Vector.new
      vector[axis] = 1_f32
      vector
    end
  end
end
