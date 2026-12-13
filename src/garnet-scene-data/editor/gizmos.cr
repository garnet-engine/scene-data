require "./viewport"

module Garnet::Editor
  # A point of a gizmo the user can drag this frame, in viewport pixels.
  record GizmoHandle, gizmo : String, id : String, point : Tuple(Float32, Float32), radius : Float32

  # What a gizmo sees while it draws or starts a drag: the selected node,
  # the viewport projection, the transform tool settings and, while
  # drawing, the canvas.
  #
  # Distances on screen stay steady when the gizmo sizes itself with
  # `#scale`, the world length of a typical handle at the center.
  class GizmoContext
    alias Point = Tuple(Float32, Float32)
    alias Color = Garnet::Color

    getter document : SceneData::Document
    # The current node's id and its live preview entity.
    getter id : String, entity : Entity
    # Every selected node, the current one included. Gizmos that edit many
    # nodes at once (like the transform gizmo) act on all of them.
    getter ids : Array(String)
    getter projection : ViewportProjection
    getter tool : TransformTool, space : TransformSpace, pivot : PivotMode
    getter snap : SnapSettings
    # The node's world transform.
    getter matrix : Matrix
    # The world point rotate and scale turn around (see `PivotMode`).
    getter center : Vector
    # The world length of a typical handle at the center.
    getter scale : Float32
    # Finds the scene surface under a viewport point, ignoring the node.
    getter surface : Proc(Point, Vector?)?
    # Finds the nearest mesh vertex under a viewport point, ignoring the node.
    getter vertex : Proc(Point, Vector?)?
    # The canvas over the viewport; nil when starting a drag.
    getter canvas : Graphics::Recorder?
    getter handles = [] of GizmoHandle
    # Whether the viewport shows the 2D view (nodes with a 2D transform).
    getter? view2d : Bool
    # The gizmo and handle under the pointer, if any.
    getter hovered : Tuple(String, String)?
    # The running build of the document the entity belongs to, when it
    # isn't the document's own preview (a sandbox stage's).
    getter instance : SceneData::Instance?
    # :nodoc:
    property gizmo = ""

    def initialize(@document, @id, @entity, @projection, *, @tool = TransformTool::Move, @space = TransformSpace::World,
                   @pivot = PivotMode::Pivot, @snap = SnapSettings.new, @matrix = Matrix.identity, center : Vector? = nil,
                   @scale = 1_f32, @surface = nil, @vertex = nil, @canvas = nil, @view2d = false,
                   ids : Enumerable(String)? = nil, @hovered = nil, @instance = nil)
      @center = center || origin
      @ids = ids.try(&.to_a) || [@id]
    end

    # The node's world origin.
    def origin : Vector
      Vector.new(matrix[0, 3], matrix[1, 3], matrix[2, 3])
    end

    # The unit axes of the transform space: the world's or the node's own.
    def axes : StaticArray(Vector, 3)
      if space.local?
        TransformGesture.columns(matrix)
      else
        StaticArray[Vector.new(1_f32, 0_f32, 0_f32), Vector.new(0_f32, 1_f32, 0_f32), Vector.new(0_f32, 0_f32, 1_f32)]
      end
    end

    # The authored value of field *key* of component *type* on the node.
    def value(type : String, key : String) : JSON::Any?
      document.property?(id, type, key)
    end

    # Whether this gizmo's handle *handle* is under the pointer, so it can
    # draw it highlighted. The viewport also rings a hovered handle.
    def hovered?(handle : String) : Bool
      @hovered == {gizmo, handle}
    end

    # Registers draggable handle *handle* at viewport *point*.
    def handle(handle : String, point : Point, radius : Float32 = 9_f32) : Point
      @handles << GizmoHandle.new(gizmo, handle, point, radius)
      point
    end

    # Registers draggable handle *handle* at the projection of world point
    # *world*; nil (and no handle) when the point is behind the camera.
    def handle(handle : String, world : Vector, radius : Float32 = 9_f32) : Point?
      projection.project(world).try { |point| self.handle(handle, point, radius) }
    end

    # Where the ray under viewport *point* meets the plane through the
    # center facing the camera.
    def plane_point(point : Point) : Vector?
      projection.ray(*point).on_plane(center, projection.forward)
    end

    # Strokes the segment between world points *a* and *b*.
    def line(a : Vector, b : Vector, color : Color, width : Float32 = 2_f32) : Nil
      canvas = @canvas || return
      pa, pb = projection.project(a), projection.project(b)
      return unless pa && pb
      path = Garnet::Vector::Path.build do |pen|
        pen.move_to(*pa)
        pen.line_to(*pb)
      end
      canvas.stroke(path, color, Garnet::Vector::Stroke.new(width: width))
    end

    # Strokes the circle of *radius* around world point *center* in the
    # plane facing *normal*.
    def ring(center : Vector, radius : Float32, normal : Vector, color : Color, width : Float32 = 1.6_f32, segments : Int32 = 32) : Nil
      points = ring_points(center, radius, normal, segments)
      canvas = @canvas || return
      return if points.size < 3
      path = Garnet::Vector::Path.build do |pen|
        pen.move_to(*points.first)
        points.each_with_index { |point, index| pen.line_to(*point) if index > 0 }
        pen.close
      end
      canvas.stroke(path, color, Garnet::Vector::Stroke.new(width: width))
    end

    # The projected points of the circle `#ring` draws.
    def ring_points(center : Vector, radius : Float32, normal : Vector, segments : Int32 = 32) : Array(Point)
      unit = normal.normalized? || Vector.new(0_f32, 1_f32, 0_f32)
      helper = unit.x.abs < 0.9_f32 ? Vector.new(1_f32, 0_f32, 0_f32) : Vector.new(0_f32, 1_f32, 0_f32)
      u = unit.cross(helper).normalized
      v = unit.cross(u)
      Array(Point).new(segments).tap do |points|
        segments.times do |index|
          angle = 2 * ::Math::PI * index / segments
          offset = u * (::Math.cos(angle).to_f32 * radius) + v * (::Math.sin(angle).to_f32 * radius)
          projection.project(center + offset).try { |point| points << point }
        end
      end
    end

    # Fills a dot of *radius* pixels at viewport *point*.
    def dot(point : Point, color : Color, radius : Float32 = 4_f32) : Nil
      @canvas.try &.fill(Garnet::Vector::Path.circle(point[0], point[1], radius), color)
    end
  end

  # One drag of a gizmo handle. The viewport calls `#move` for each pointer
  # move, then `#commit` on release or `#cancel` when the drag is abandoned.
  # A drag previews its change and commits it as one undoable edit.
  abstract class GizmoDrag
    abstract def move(point : Tuple(Float32, Float32)) : Nil
    abstract def commit : Nil
    abstract def cancel : Nil
  end

  # Drags one number field of a component: each move sets the value the
  # block computes (clamped to the field's range; nil leaves it), and the
  # whole drag is one undoable edit.
  #
  # ```
  # contributions.gizmo("light-range", "garnet.light3d",
  #   draw: ->(c : Editor::GizmoContext) { ... },
  #   drag: ->(c : Editor::GizmoContext, _handle : String, _start : Tuple(Float32, Float32)) {
  #     Editor::FieldDrag.new(c.document, c.id, "garnet.light3d", "range") do |point|
  #       c.plane_point(point).try { |hit| (hit - c.center).length.to_f64 }
  #     end.as(Editor::GizmoDrag?)
  #   })
  # ```
  class FieldDrag < GizmoDrag
    @gesture : SceneData::EditGesture?
    @minimum : Float64?
    @maximum : Float64?

    def initialize(@document : SceneData::Document, id : String, type : String, key : String,
                   &@value : Tuple(Float32, Float32) -> Float64?)
      @property = Property.new(document, id, type, key)
      field = document.registry.schema(type).field?(key) || raise ArgumentError.new("#{type} has no field #{key}")
      @minimum, @maximum = field.minimum, field.maximum
    end

    def move(point : Tuple(Float32, Float32)) : Nil
      value = @value.call(point) || return
      return unless value.finite?
      @minimum.try { |minimum| value = {value, minimum}.max }
      @maximum.try { |maximum| value = {value, maximum}.min }
      gesture = @gesture ||= @document.begin_gesture
      gesture.edit { |draft| @property.assign(draft, JSON::Any.new(value)) }
    end

    def commit : Nil
      @gesture.try &.commit
    end

    def cancel : Nil
      @gesture.try &.cancel
    end
  end

  # A gizmo for nodes with component *component* (every node with a
  # transform when nil): *draw* draws it and registers its handles each
  # frame; *drag* starts a drag of one of them (nil ignores the press).
  record Gizmo, id : String, component : String?, draw : Proc(GizmoContext, Nil),
    drag : Proc(GizmoContext, String, Tuple(Float32, Float32), GizmoDrag?)

  # Moves, rotates and scales a node through a `TransformGesture`.
  class TransformDrag < GizmoDrag
    def initialize(@gesture : TransformGesture)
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

  # The built-in Move, Rotate and Scale gizmo, drawn for every node with a
  # `Transform3D`. Its handles are `"x"`, `"y"` and `"z"`; with Move, also
  # the planes `"yz"`, `"xz"` and `"xy"`; with Scale, `"uniform"` at the
  # center. `"free"` drags without an axis (a press on the node itself).
  # A drag moves every selected node with a transform, as one undo.
  module TransformGizmo
    ID   = "transform"
    AXES = %w[x y z]
    # Each plane handle, by the axis across it.
    PLANES = %w[yz xz xy]
    COLORS = [
      Garnet::Color.new(0.94_f32, 0.27_f32, 0.22_f32, 1_f32),
      Garnet::Color.new(0.29_f32, 0.85_f32, 0.45_f32, 1_f32),
      Garnet::Color.new(0.29_f32, 0.61_f32, 0.99_f32, 1_f32),
    ]

    def self.gizmo : Gizmo
      Gizmo.new(ID, Transform::TYPE, ->(context : GizmoContext) { draw(context) },
        ->(context : GizmoContext, handle : String, start : Tuple(Float32, Float32)) { drag(context, handle, start).as(GizmoDrag?) })
    end

    def self.drag(context : GizmoContext, handle : String, start : Tuple(Float32, Float32)) : GizmoDrag?
      tool = context.tool
      return if context.view2d? || !(tool.move? || tool.rotate? || tool.scale?)
      axis = AXES.index(handle)
      plane = PLANES.index(handle) if tool.move?
      return if axis.nil? && plane.nil? && handle != "free" && !(handle == "uniform" && tool.scale?)
      TransformDrag.new(TransformGesture.new(context.document, context.id, context.projection, start,
        tool: tool, axis: axis, plane: plane, space: context.space, center: context.center, snap: context.snap,
        surface: context.surface, vertex: context.vertex, followers: context.ids, instance: context.instance))
    end

    def self.draw(context : GizmoContext) : Nil
      tool = context.tool
      return if context.view2d? || !(tool.select? || tool.move? || tool.rotate? || tool.scale?)
      center = context.center
      return unless anchor = context.projection.project(center)
      tool.rotate? ? draw_rings(context, center, anchor) : draw_arrows(context, center, anchor)
    end

    private def self.draw_rings(context : GizmoContext, center : Vector, anchor : Tuple(Float32, Float32)) : Nil
      size = context.scale
      axes = context.axes
      3.times do |axis|
        context.ring(center, size * 0.85_f32, axes[axis], COLORS[axis], 1.8_f32, 28)
        if endpoint = context.projection.project(center + axes[axis] * size)
          next if distance(anchor, endpoint) < 3.8_f32
          context.handle(AXES[axis], endpoint, 13_f32)
          context.dot(endpoint, COLORS[axis], context.hovered?(AXES[axis]) ? 6_f32 : 4.5_f32)
        end
      end
      context.dot(anchor, Garnet::Color::WHITE, 3_f32)
    end

    private def self.draw_arrows(context : GizmoContext, center : Vector, anchor : Tuple(Float32, Float32)) : Nil
      tool = context.tool
      size = context.scale
      axes = context.axes
      3.times do |axis|
        endpoint = context.projection.project(center + axes[axis] * size) || next
        length = distance(anchor, endpoint)
        next if length < 3.8_f32
        context.handle(AXES[axis], endpoint, 13_f32) unless tool.select?
        context.line(center, center + axes[axis] * size, COLORS[axis], 2.2_f32)
        canvas = context.canvas || next
        if tool.scale?
          s = 4.2_f32
          box = Garnet::Vector::Path.build do |pen|
            pen.move_to(endpoint[0] - s, endpoint[1] - s)
            pen.line_to(endpoint[0] + s, endpoint[1] - s)
            pen.line_to(endpoint[0] + s, endpoint[1] + s)
            pen.line_to(endpoint[0] - s, endpoint[1] + s)
            pen.close
          end
          canvas.fill(box, COLORS[axis])
        else
          ux, uy = (endpoint[0] - anchor[0]) / length, (endpoint[1] - anchor[1]) / length
          px, py = -uy, ux
          arrow = Garnet::Vector::Path.build do |pen|
            pen.move_to(endpoint[0] + ux * 5_f32, endpoint[1] + uy * 5_f32)
            pen.line_to(endpoint[0] - ux * 4_f32 + px * 3.8_f32, endpoint[1] - uy * 4_f32 + py * 3.8_f32)
            pen.line_to(endpoint[0] - ux * 4_f32 - px * 3.8_f32, endpoint[1] - uy * 4_f32 - py * 3.8_f32)
            pen.close
          end
          canvas.fill(arrow, COLORS[axis])
        end
      end
      draw_planes(context, center) if tool.move?
      if tool.scale?
        context.handle("uniform", anchor, 10_f32)
        square(context, anchor, 5.5_f32, Garnet::Color::WHITE)
      else
        context.dot(anchor, Garnet::Color::WHITE, 3.5_f32)
      end
    end

    # A small square in each plane, between its two axes, that drags in
    # that plane.
    private def self.draw_planes(context : GizmoContext, center : Vector) : Nil
      size = context.scale * 0.28_f32
      axes = context.axes
      3.times do |normal|
        a, b = (normal + 1) % 3, (normal + 2) % 3
        # A plane seen edge-on is hard to aim at; leave it out.
        next if axes[normal].dot(context.projection.forward).abs < 0.12_f32
        middle = center + (axes[a] + axes[b]) * size
        point = context.handle(PLANES[normal], middle, 8_f32) || next
        color = COLORS[normal]
        square(context, point, 4.5_f32, Garnet::Color.new(color.red, color.green, color.blue, 0.85_f32))
      end
    end

    private def self.square(context : GizmoContext, point : Tuple(Float32, Float32), half : Float32, color : Garnet::Color) : Nil
      canvas = context.canvas || return
      box = Garnet::Vector::Path.build do |pen|
        pen.move_to(point[0] - half, point[1] - half)
        pen.line_to(point[0] + half, point[1] - half)
        pen.line_to(point[0] + half, point[1] + half)
        pen.line_to(point[0] - half, point[1] + half)
        pen.close
      end
      canvas.fill(box, color)
    end

    private def self.distance(a : Tuple(Float32, Float32), b : Tuple(Float32, Float32)) : Float32
      ::Math.sqrt((a[0] - b[0]) ** 2 + (a[1] - b[1]) ** 2).to_f32
    end
  end
end
