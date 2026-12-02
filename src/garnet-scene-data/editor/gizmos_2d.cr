require "./gizmos"
require "../standard_2d"

module Garnet::Editor
  alias Transform2D = SceneData::Standard2D::Transform2D

  # Drags a node's 2D transform (`garnet.transform2d`) with the Move, Rotate
  # or Scale tool in the 2D view. Like `TransformGesture`, each move
  # previews on the live component and `#commit` publishes one undoable edit.
  class Transform2DGesture
    alias Point = Tuple(Float32, Float32)
    alias Vec2 = Tuple(Float32, Float32)

    BINDING = Transform2D.scene_binding

    @entity : Entity
    @world : World
    @revision : UInt64
    @last_write : UInt64?
    @original : Transform2D
    @saved : SceneComponents::Transform
    @origin : Vec2
    @center : Vec2
    @axes : StaticArray(Vec2, 2)
    @own_axes : StaticArray(Vec2, 2)
    @parent_inverse : Matrix
    @start_world : Vec2?
    @active = true

    # The value the drag would commit now.
    getter value : Transform2D

    # Starts a drag at window point *start*; *axis* (0 x, 1 y) constrains it
    # to one axis of *space*, and *center* is the world point rotate and
    # scale turn around (the node's origin when nil).
    def initialize(@document : SceneData::Document, @id : String, @viewport : ViewportProjection,
                   @start : Point, *, @tool = TransformTool::Move, @axis : Int32? = nil,
                   @space = TransformSpace::World, center : Vec2? = nil, @snap = SnapSettings.new)
      raise ArgumentError.new("2D transform axis must be 0 or 1") if (axis = @axis) && !(0..1).includes?(axis)
      @entity = document.preview[id]
      @world = @entity.world || raise SceneData::Error.new("Transform editing requires a live World")
      @revision = document.revision
      @original = document.configuration(id, BINDING)
      @saved = @entity[SceneComponents::Transform]
      @value = @original
      scene = Scene.new
      matrix = scene.world_transform(@entity)
      @origin = {matrix[0, 3], matrix[1, 3]}
      @center = center || @origin
      @own_axes = StaticArray[unit({matrix[0, 0], matrix[1, 0]}, {1_f32, 0_f32}), unit({matrix[0, 1], matrix[1, 1]}, {0_f32, 1_f32})]
      @axes = @space.local? ? @own_axes : StaticArray[{1_f32, 0_f32}, {0_f32, 1_f32}]
      parent = @entity.parent.try { |node| scene.world_transform(node) } || Matrix.identity
      @parent_inverse = parent.inverse_affine_2d? || raise SceneData::Error.new("The parent transform cannot be inverted")
      @start_world = world_point(@start)
    end

    def move(point : Point) : Nil
      return if !@active || @document.revision != @revision || @entity.dead?
      if (last = @last_write) && @world.revision?(@entity, SceneComponents::Transform) != last
        raise SceneData::Error.new("Transform changed during the drag")
      end
      @value = case @tool
               when .move?   then translated(point)
               when .rotate? then rotated(point)
               when .scale?  then scaled(point)
               else               @original
               end
      @entity << @value.component
      @last_write = @world.revision?(@entity, SceneComponents::Transform)
    end

    def commit : Nil
      return unless @active
      cancel
      return if @value == @original
      @document.edit_live(expected_revision: @revision) do |draft|
        if origin = @document.override_origin(@id)
          instance, node = origin
          before = BINDING.write(@original)
          BINDING.write(@value).each do |key, value|
            draft.set_override(instance, node, BINDING.schema.id, key, value) if before[key] != value
          end
        else
          draft.set_configuration(@id, BINDING, @value)
        end
      end
    end

    def cancel : Nil
      return unless @active
      @active = false
      if (last = @last_write) && !@entity.dead? && @world.revision?(@entity, SceneComponents::Transform) == last
        @entity << @saved
      end
    end

    # The world point under window *point* in the 2D view.
    private def world_point(point : Point) : Vec2?
      @viewport.ray(*point).on_plane(Vector.new, Vector.new(0_f32, 0_f32, 1_f32)).try { |hit| {hit.x, hit.y} }
    end

    private def translated(point : Point) : Transform2D
      start = @start_world
      current = world_point(point)
      return @original unless start && current
      delta = {current[0] - start[0], current[1] - start[1]}
      moved = if axis = @axis
                scale(@axes[axis], @snap.move(dot(delta, @axes[axis])))
              else
                add(scale(@axes[0], @snap.move(dot(delta, @axes[0]))), scale(@axes[1], @snap.move(dot(delta, @axes[1]))))
              end
      x, y = local_position(add(@origin, moved))
      @original.copy_with(x: x, y: y)
    end

    private def rotated(point : Point) : Transform2D
      degrees = @snap.angle(drag_angle(point))
      radians = degrees * SceneData::Standard2D::DEGREES
      offset = {@origin[0] - @center[0], @origin[1] - @center[1]}
      c, s = ::Math.cos(radians).to_f32, ::Math.sin(radians).to_f32
      turned = {@center[0] + offset[0] * c - offset[1] * s, @center[1] + offset[0] * s + offset[1] * c}
      x, y = local_position(turned)
      @original.copy_with(angle: @original.angle + degrees, x: x, y: y)
    end

    # The pointer's turn in degrees around the center on screen; y grows
    # downwards in both, so a clockwise drag turns clockwise.
    private def drag_angle(point : Point) : Float32
      center = @viewport.project(Vector.new(@center[0], @center[1], 0_f32))
      if center && distance(@start, center) > 4 && distance(point, center) > 4
        turn = ::Math.atan2(point[1] - center[1], point[0] - center[0]) - ::Math.atan2(@start[1] - center[1], @start[0] - center[0])
        turn -= 2 * ::Math::PI if turn > ::Math::PI
        turn += 2 * ::Math::PI if turn < -::Math::PI
        (turn * 180 / ::Math::PI).to_f32
      else
        (point[0] - @start[0]) * 0.7_f32
      end
    end

    private def scaled(point : Point) : Transform2D
      distance = (point[0] - @start[0] + @start[1] - point[1]) * 0.008_f32
      factor = @snap.scale(::Math.exp(distance.clamp(-4_f32, 4_f32)).to_f32).clamp(0.01_f32, 50_f32)
      fx = @axis == 1 ? 1_f32 : factor
      fy = @axis == 0 ? 1_f32 : factor
      offset = {@origin[0] - @center[0], @origin[1] - @center[1]}
      moved = add(scale(@own_axes[0], dot(offset, @own_axes[0]) * fx), scale(@own_axes[1], dot(offset, @own_axes[1]) * fy))
      x, y = local_position(add(@center, moved))
      @original.copy_with(scale_x: (@original.scale_x * fx).clamp(-1000_f32, 1000_f32),
        scale_y: (@original.scale_y * fy).clamp(-1000_f32, 1000_f32), x: x, y: y)
    end

    private def local_position(world : Vec2) : Vec2
      @parent_inverse.transform(world[0], world[1])
    end

    private def unit(vector : Vec2, fallback : Vec2) : Vec2
      length = ::Math.sqrt(vector[0] ** 2 + vector[1] ** 2).to_f32
      length > 1e-6_f32 ? {vector[0] / length, vector[1] / length} : fallback
    end

    private def dot(a : Vec2, b : Vec2) : Float32
      a[0] * b[0] + a[1] * b[1]
    end

    private def add(a : Vec2, b : Vec2) : Vec2
      {a[0] + b[0], a[1] + b[1]}
    end

    private def scale(a : Vec2, factor : Float32) : Vec2
      {a[0] * factor, a[1] * factor}
    end

    private def distance(a : Point, b : Point) : Float32
      ::Math.sqrt((a[0] - b[0]) ** 2 + (a[1] - b[1]) ** 2).to_f32
    end
  end

  # Wraps a `Transform2DGesture` as a gizmo drag.
  class Transform2DDrag < GizmoDrag
    def initialize(@gesture : Transform2DGesture)
    end

    def move(point : Tuple(Float32, Float32)) : Nil
      @gesture.move(point)
    end

    def commit : Nil
      @gesture.commit
    end

    def cancel : Nil
      @gesture.cancel
    end
  end

  # The built-in 2D Move, Rotate and Scale gizmo for nodes with a
  # `garnet.transform2d`, shown in the 2D view. Its handles are `"x"` and
  # `"y"`; `"free"` drags without an axis (a press on the node itself).
  module Transform2DGizmo
    ID     = "transform2d"
    AXES   = %w[x y]
    COLORS = TransformGizmo::COLORS

    def self.gizmo : Gizmo
      Gizmo.new(ID, Transform2D.scene_binding.schema.id, ->(context : GizmoContext) { draw(context) },
        ->(context : GizmoContext, handle : String, start : Tuple(Float32, Float32)) { drag(context, handle, start).as(GizmoDrag?) })
    end

    def self.drag(context : GizmoContext, handle : String, start : Tuple(Float32, Float32)) : GizmoDrag?
      tool = context.tool
      return unless context.view2d? && (tool.move? || tool.rotate? || tool.scale?)
      axis = AXES.index(handle)
      return if axis.nil? && handle != "free"
      center = context.center
      Transform2DDrag.new(Transform2DGesture.new(context.document, context.id, context.projection, start,
        tool: tool, axis: axis, space: context.space, center: {center.x, center.y}, snap: context.snap))
    end

    def self.draw(context : GizmoContext) : Nil
      tool = context.tool
      return unless context.view2d? && (tool.select? || tool.move? || tool.rotate? || tool.scale?)
      center = context.center
      anchor = context.projection.project(center) || return
      axes = context.axes
      size = context.scale
      if tool.rotate?
        context.ring(center, size * 0.85_f32, Vector.new(0_f32, 0_f32, 1_f32), COLORS[2], 1.8_f32, 40)
        # The ring's rightmost point turns the node.
        if handle = context.projection.project(center + axes[0] * (size * 0.85_f32))
          context.handle("x", handle, 13_f32)
          context.dot(handle, COLORS[2], 4.5_f32)
        end
      else
        2.times do |axis|
          tip = center + axes[axis] * size
          endpoint = context.projection.project(tip) || next
          context.handle(AXES[axis], endpoint, 13_f32) unless tool.select?
          context.line(center, tip, COLORS[axis], 2.2_f32)
          context.dot(endpoint, COLORS[axis], tool.scale? ? 4.5_f32 : 3.5_f32)
        end
      end
      context.dot(anchor, Garnet::Color::WHITE, 3.5_f32)
    end
  end
end
