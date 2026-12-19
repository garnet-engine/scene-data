require "./gizmos"
require "./sandbox"

module Garnet::Editor
  # The Move, Rotate and Scale gizmo on one node of a sandbox stage, for
  # modes that let the user pose what they placed (the Animation mode
  # records the pose as keys). Pass it to `Context#sandbox_view`: the view
  # draws it on `#target`, and a press on one of its handles drags the node
  # instead of the camera. A drag previews on the running stage and commits
  # one undoable edit of the stage's document on release, as the scene
  # viewport's gizmo does.
  #
  # ```
  # gizmo = Editor::SandboxGizmo.new(subject, tool: :rotate)
  # panel << context.sandbox_view(stage, gizmo: gizmo)
  # ```
  class SandboxGizmo
    # The node the gizmo is on; nil hides it.
    property target : String?
    property tool : TransformTool
    property space : TransformSpace
    property snap : SnapSettings
    property custom : Gizmo?
    # The handles drawn last, in view pixels.
    getter handles = [] of GizmoHandle
    @drag : GizmoDrag?
    @projection : ViewportProjection?

    def initialize(@target : String? = nil, *, @tool : TransformTool = :move, @space : TransformSpace = :world,
                   @snap : SnapSettings = SnapSettings.new)
    end

    # Whether a handle is being dragged.
    def dragging? : Bool
      !@drag.nil?
    end

    # Draws the gizmo on *canvas* over a view that *projection* drew
    # *stage* with, and registers its handles.
    def draw(canvas : Graphics::Recorder, stage : SandboxStage, projection : ViewportProjection) : Nil
      @handles.clear
      @projection = projection
      context = context(stage, projection, canvas) || return
      if custom = @custom
        context.gizmo = custom.id
        custom.draw.call(context)
      else
        context.gizmo = TransformGizmo::ID
        TransformGizmo.draw(context)
      end
      @handles.concat(context.handles)
    end

    # Starts dragging the handle under view point *point*; false when
    # there is none there.
    def press(stage : SandboxStage, point : Tuple(Float32, Float32)) : Bool
      projection = @projection || return false
      handle = handle_at(point) || return false
      context = context(stage, projection, nil) || return false
      @drag = if custom = @custom
                custom.drag.call(context, handle.id, point)
              else
                TransformGizmo.drag(context, handle.id, point)
              end
      dragging?
    end

    def move(point : Tuple(Float32, Float32)) : Nil
      @drag.try &.move(point)
    end

    # Ends the drag, committing what it changed.
    def release : Nil
      drag, @drag = @drag, nil
      drag.try &.commit
    end

    # Abandons the drag, restoring the node.
    def cancel : Nil
      drag, @drag = @drag, nil
      drag.try &.cancel
    end

    # The handle under *point*: the nearest within its radius, the last
    # drawn winning ties.
    def handle_at(point : Tuple(Float32, Float32)) : GizmoHandle?
      best = nil
      best_distance = Float32::INFINITY
      @handles.reverse_each do |handle|
        distance = (point[0] - handle.point[0]) ** 2 + (point[1] - handle.point[1]) ** 2
        next if distance > handle.radius ** 2 || distance >= best_distance
        best, best_distance = handle, distance
      end
      best
    end

    private def context(stage : SandboxStage, projection : ViewportProjection, canvas : Graphics::Recorder?) : GizmoContext?
      id = @target || return
      instance = stage.instance || return
      entity = instance[id]? || return
      return if entity.dead? || entity.world.nil? || !entity[Garnet::Scene::Components::Transform3D]?
      return unless stage.document.component_types(id).includes?(Transform::TYPE)
      matrix = Garnet::Scene.new.world_transform_3d(entity)
      GizmoContext.new(stage.document, id, entity, projection, tool: tool, space: space, snap: snap, matrix: matrix,
        scale: stage.distance * 0.11_f32, canvas: canvas, instance: instance)
    end
  end
end
