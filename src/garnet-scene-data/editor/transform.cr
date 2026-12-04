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

    def_equals_and_hash enabled?, move_step, angle_step, scale_step, surface?, vertex?, grid_size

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
    # The spacing of the Scene view's grid lines, in world units.
    property grid_size : Float32 = 1_f32

    def initialize(@enabled = false, @move_step = 0.25_f32, @angle_step = 15_f32, @scale_step = 0.25_f32,
                   @surface = false, @vertex = false, @grid_size = 1_f32)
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
      {move_step, angle_step, scale_step, grid_size}.each do |step|
        raise ArgumentError.new("Snap steps and the grid size must be finite and positive") unless step.finite? && step > 0
      end
    end
  end

  # Drags the `Transform3D` of a node, and of any other selected nodes with
  # it, with the Move, Rotate or Scale tool.
  #
  # The first node leads: the drag is measured against its axes and origin,
  # and the others follow with the same world move, turn around the same
  # center, or scale by the same factors along their own axes. A node under
  # another dragged node moves with its parent, not again.
  #
  # Each move previews by writing the live components; `#commit` publishes
  # one authored edit (a single undo for every node) and `#cancel` restores
  # the frame.
  class TransformGesture
    alias Point = Tuple(Float32, Float32)

    # One dragged node's starting state and current value.
    private class Subject
      getter id : String, entity : Entity, original : Transform, saved : SceneComponents::Transform3D
      # Its world origin and the unit axes of its world rotation.
      getter origin : Vector, rotation : StaticArray(Vector, 3)
      getter parent_inverse : Matrix
      property value : Transform
      property last_write : UInt64?

      def initialize(@id, @entity, @original, @saved, @origin, @rotation, @parent_inverse)
        @value = @original
      end

      def local_position(world : Vector) : Vector
        x, y, z, _ = @parent_inverse.transform(world.x, world.y, world.z)
        Vector.new(x, y, z)
      end
    end

    @world : World
    @instance : SceneData::Instance
    @revision : UInt64
    @subjects = [] of Subject
    @origin = Vector.new
    @center = Vector.new
    @axes = StaticArray(Vector, 3).new(Vector.new)
    @normal = Vector.new
    @anchor : Vector?
    @active = true

    # Starts a drag of node *id* (and *followers*) at window point *start*.
    # *axis* constrains it to one axis (0 x, 1 y, 2 z) of *space*, and
    # *plane* a move to the plane across that axis (0 the YZ plane, 1 XZ,
    # 2 XY); *center* is the world point rotate and scale turn around (the
    # node's origin when nil). *surface* and *vertex* find the world point a
    # free move snaps to. *instance* is the running build of *document* the
    # drag previews on (the document's own preview when nil), such as a
    # sandbox stage's.
    def initialize(@document : SceneData::Document, @id : String, @viewport : ViewportProjection,
                   @start : Point, *, @tool = TransformTool::Move, @axis : Int32? = nil, @plane : Int32? = nil,
                   @space = TransformSpace::World, center : Vector? = nil, @snap = SnapSettings.new,
                   @surface : Proc(Point, Vector?)? = nil, @vertex : Proc(Point, Vector?)? = nil,
                   followers : Enumerable(String) = [] of String, instance : SceneData::Instance? = nil)
      @instance = instance || document.preview
      entity = @instance[id]
      @world = entity.world || raise SceneData::Error.new("Transform editing requires a live World")
      @revision = document.revision
      validate_constraint
      @subjects = gather(id, entity, followers)
      @origin = @subjects.first.origin
      @center = center || @origin
      @axes = @space.local? ? @subjects.first.rotation : StaticArray[basis(0), basis(1), basis(2)]
      @normal = drag_normal(viewport.forward)
      @anchor = viewport.ray(*@start).on_plane(@origin, @normal)
    end

    # The value the drag would commit now for the leading node.
    def value : Transform
      @subjects.first.value
    end

    # The IDs the drag moves: the leading node first.
    def ids : Array(String)
      @subjects.map(&.id)
    end

    def move(point : Point) : Nil
      return unless @active && @document.revision == @revision && @subjects.none?(&.entity.dead?)
      @subjects.each do |item|
        if (last = item.last_write) && @world.revision?(item.entity, SceneComponents::Transform3D) != last
          raise SceneData::Error.new("Transform changed during the drag")
        end
      end
      case @tool
      when .move?
        delta = move_delta(point)
        @subjects.each { |item| item.value = delta ? item.original.copy_with(position: item.local_position(item.origin + delta)) : item.original }
      when .rotate?
        axis = @axes[@axis || 1]
        turn = TransformGesture.rotation(axis, @snap.angle(drag_angle(point, axis)) * Transform::DEGREES)
        @subjects.each { |item| item.value = rotated(item, turn) }
      when .scale?
        factors = scale_factors(point)
        @subjects.each { |item| item.value = scaled(item, factors) }
      end
      @subjects.each do |item|
        item.entity << item.value.component
        item.last_write = @world.revision?(item.entity, SceneComponents::Transform3D)
      end
    end

    def commit : Nil
      return unless @active
      cancel
      changed = @subjects.reject { |item| item.value == item.original }
      return if changed.empty?
      @document.edit_live(expected_revision: @revision) do |draft|
        changed.each do |item|
          if origin = @document.override_origin(item.id)
            instance, node = origin
            before = Transform::BINDING.write(item.original)
            Transform::BINDING.write(item.value).each do |key, value|
              draft.set_override(instance, node, Transform::TYPE, key, value) if before[key] != value
            end
          else
            draft.set_configuration(item.id, Transform::BINDING, item.value)
          end
        end
      end
    end

    def cancel : Nil
      return unless @active
      @active = false
      @subjects.each do |item|
        if (last = item.last_write) && !item.entity.dead? && @world.revision?(item.entity, SceneComponents::Transform3D) == last
          item.entity << item.saved
        end
      end
    end

    # The unit X, Y and Z axes of *matrix*'s rotation, without scale.
    def self.columns(matrix : Matrix) : StaticArray(Vector, 3)
      StaticArray(Vector, 3).new do |column|
        vector = Vector.new(matrix[0, column], matrix[1, column], matrix[2, column])
        vector.normalized? || Vector.new.tap { |unit| unit[column] = 1_f32 }
      end
    end

    private def validate_constraint : Nil
      raise ArgumentError.new("Transform axis must be 0, 1 or 2") if (axis = @axis) && !(0..2).includes?(axis)
      raise ArgumentError.new("Transform plane must be 0, 1 or 2") if (plane = @plane) && !(0..2).includes?(plane)
      raise ArgumentError.new("Choose an axis or a plane, not both") if @axis && @plane
    end

    # The leading node, then each follower with a transform that isn't
    # under another dragged node (it follows its parent).
    private def gather(id : String, entity : Entity, followers : Enumerable(String)) : Array(Subject)
      scene = Scene.new
      lead = subject(scene, id, entity)
      subjects = [lead]
      followers.each do |other|
        next if other == id || subjects.any?(&.id.==(other))
        node = @instance[other]? || next
        next unless node[SceneComponents::Transform3D]? && @document.component_types(other).includes?(Transform::TYPE)
        subjects << subject(scene, other, node)
      end
      dragged = subjects.map(&.entity)
      subjects.select { |item| item.same?(lead) || !under?(item.entity, dragged) }
    end

    # The plane the pointer is cast onto: facing the camera, turned to hold
    # the dragged axis, or the dragged plane itself unless it is seen
    # edge-on.
    private def drag_normal(forward : Vector) : Vector
      return forward unless @tool.move?
      if axis = @axis
        direction = @axes[axis]
        perpendicular = direction.cross(forward.cross(direction))
        return perpendicular.normalized if perpendicular.dot(perpendicular) > 1e-8_f32
      elsif (plane = @plane) && @axes[plane].dot(forward).abs > 0.08_f32
        return @axes[plane]
      end
      forward
    end

    private def subject(scene : Scene, id : String, entity : Entity) : Subject
      matrix = scene.world_transform_3d(entity)
      parent = entity.parent.try { |node| scene.world_transform_3d(node) } || Matrix.identity
      inverse = parent.inverse_affine_3d? || raise SceneData::Error.new("The parent transform of #{id} cannot be inverted")
      Subject.new(id, entity, @document.configuration(id, Transform::BINDING), entity[SceneComponents::Transform3D],
        Vector.new(matrix[0, 3], matrix[1, 3], matrix[2, 3]), TransformGesture.columns(matrix), inverse)
    end

    private def under?(entity : Entity, others : Array(Entity)) : Bool
      parent = entity.parent
      while parent
        return true if others.any?(&.same?(parent))
        parent = parent.parent
      end
      false
    end

    # The world move the pointer asks for, or nil when it misses the plane.
    private def move_delta(point : Point) : Vector?
      if @axis.nil? && @plane.nil? && @snap.enabled?
        target = (@snap.vertex? ? @vertex.try(&.call(point)) : nil) ||
                 (@snap.surface? ? @surface.try(&.call(point)) : nil)
        return target - @origin if target
      end
      anchor = @anchor
      hit = @viewport.ray(*point).on_plane(@origin, @normal)
      return unless anchor && hit
      constrained(hit - anchor)
    end

    # *delta* along the dragged axis or within the dragged plane, snapped
    # along each axis of the space.
    private def constrained(delta : Vector) : Vector
      if axis = @axis
        direction = @axes[axis]
        return direction * @snap.move(delta.dot(direction))
      end
      result = Vector.new
      3.times do |index|
        next if index == @plane
        result += @axes[index] * @snap.move(delta.dot(@axes[index]))
      end
      result
    end

    private def rotated(item : Subject, turn : StaticArray(Vector, 3)) : Transform
      # The node's own rotation is its world rotation without the parent's.
      local = TransformGesture.columns(item.original.component.matrix)
      parent = StaticArray(Vector, 3).new { |column| mul(item.rotation, column_of_transpose(local, column)) }
      turned = StaticArray(Vector, 3).new { |column| mul_transpose(parent, mul(turn, item.rotation[column])) }
      rotation = Transform.from(SceneComponents::Transform3D.new(matrix_of(turned))).rotation
      origin = @center + mul(turn, item.origin - @center)
      item.original.copy_with(rotation: rotation, position: item.local_position(origin))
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

    # The scale factor along each of a node's own axes: one axis, or all
    # three alike.
    private def scale_factors(point : Point) : Vector
      distance = (point[0] - @start[0] + @start[1] - point[1]) * 0.008_f32
      factor = @snap.scale(::Math.exp(distance.clamp(-4_f32, 4_f32)).to_f32).clamp(0.01_f32, 50_f32)
      if axis = @axis
        Vector.new(1_f32, 1_f32, 1_f32).tap { |factors| factors[axis] = factor }
      else
        Vector.new(factor, factor, factor)
      end
    end

    private def scaled(item : Subject, factors : Vector) : Transform
      scale = item.original.scale
      3.times { |index| scale[index] = (scale[index] * factors[index]).clamp(0.01_f32, 1000_f32) }
      # Scaling about a center moves the origin along the node's own axes.
      offset = item.origin - @center
      axes = item.rotation
      moved = axes[0] * (offset.dot(axes[0]) * factors.x) + axes[1] * (offset.dot(axes[1]) * factors.y) +
              axes[2] * (offset.dot(axes[2]) * factors.z)
      item.original.copy_with(scale: scale, position: item.local_position(@center + moved))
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
