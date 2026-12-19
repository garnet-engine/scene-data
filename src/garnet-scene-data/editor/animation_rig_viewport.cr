module Garnet::Editor
  class AnimationMode
    # Unlike a subject transform drag, the rig drag never writes to the
    # sandbox document. Only the final sample enters clip history.
    private class JointDrag < GizmoDrag
      def initialize(@sample : Proc(GizmoContext::Point, Nil), @finish : Proc(Bool, Nil))
      end

      def move(point : GizmoContext::Point) : Nil
        @sample.call(point)
      end

      def commit : Nil
        @finish.call(true)
      end

      def cancel : Nil
        @finish.call(false)
      end
    end

    private def configure_rig_gizmo
      gizmo = @preview.gizmo
      if @clip_sub_view.skeleton? && active_clip_doc && current_rig
        gizmo.custom ||= Gizmo.new("joint", nil,
          ->(ctx : GizmoContext) { draw_joint_view(ctx); nil },
          ->(ctx : GizmoContext, handle : String, start : GizmoContext::Point) { start_joint_drag(ctx, handle, start).as(GizmoDrag?) })
      elsif gizmo.custom
        gizmo.cancel
        gizmo.custom = nil
      end
    end

    private def model_frame(ctx)
      scale = ctx.entity[Garnet::Scene::Components::Model3D]?.try(&.scale) || 1_f32
      ctx.matrix.scale(scale, scale, scale)
    end

    private def target_field?(field)
      field.in?("fabrik", "two_bone", "aim", "pole")
    end

    private def handle_center(rig, clip, pose, name)
      return pose.joint_position(rig.joints[name]) unless target_field?(@rig_field)
      v = joint_values(rig, clip, name, @rig_field)
      JointPoint.new(v[0].to_f32, v[1].to_f32, v[2].to_f32)
    end

    private def draw_joint_view(ctx)
      rig = current_rig || return
      clip = @rig_draft || active_clip_doc.try(&.clip) || return
      name = selected_joint(rig) || return
      pose = rig_pose(rig, clip)
      frame = model_frame(ctx)
      rig.joints.each do |key, index|
        pos = frame.transform_point(pose.joint_position(index))
        if parent = pose.node_parent(index)
          ctx.line(frame.transform_point(pose.joint_position(parent)), pos, UIHelp::FG.with_alpha(0.7_f32))
        end
        if point = ctx.handle("joint:#{key}", pos, 6_f32)
          ctx.dot(point, key == name ? FADE_AMBER : UIHelp::FG, 3_f32)
        end
      end
      center = frame.transform_point(handle_center(rig, clip, pose, name))
      tool = case @rig_field
             when "turn"  then TransformTool::Rotate
             when "scale" then TransformTool::Scale
             else              TransformTool::Move
             end
      joint = GizmoContext.new(ctx.document, ctx.id, ctx.entity, ctx.projection, tool: tool, space: :local,
        matrix: frame * pose.joint_matrix(rig.joints[name]), center: center, scale: ctx.scale, canvas: ctx.canvas)
      joint.gizmo = "joint"
      TransformGizmo.draw(joint)
      if tool.rotate?
        joint.axes.each_with_index do |axis, i|
          joint.ring_points(center, ctx.scale * 0.85_f32, axis, 48).each { |point| joint.handle(TransformGizmo::AXES[i], point, 5_f32) }
        end
      end
      ctx.handles.concat(joint.handles)
      draw_constraint(ctx, rig, pose, frame, name, center) if target_field?(@rig_field)
    end

    private def draw_constraint(ctx, rig, pose, frame, name, center)
      tip = frame.transform_point(pose.joint_position(rig.joints[name]))
      error = (tip - center).length
      color = @rig_field.in?("two_bone", "fabrik") && error > 0.01_f32 ? REC_RED : ACTIVE_GRN
      ctx.line(tip, center, color, 2_f32)
      ctx.projection.project(center).try { |pixel| ctx.dot(pixel, color, 5_f32) }
    end

    private def start_joint_drag(ctx, handle, start)
      rig = current_rig || return
      doc = active_clip_doc || return
      @preview.pause
      if handle.starts_with?("joint:")
        @rig_joint = handle.lchop("joint:")
        @rig_field = "move" if @rig_field.starts_with?("parent:")
        @ui_revision &+= 1
        return JointDrag.new(->(_p : GizmoContext::Point) { nil }, ->(_commit : Bool) { nil })
      end
      name = selected_joint(rig) || return
      clip = doc.clip
      pose = rig_pose(rig, clip)
      frame = model_frame(ctx)
      inverse = frame.inverse_affine_3d? || return
      center = frame.transform_point(handle_center(rig, clip, pose, name))
      axes = TransformGesture.columns(frame * pose.joint_matrix(rig.joints[name]))
      field = @rig_field
      at = @playhead.time
      initial = joint_values(rig, clip, name, field)
      sample = ->(point : GizmoContext::Point) {
        rig_change do
          data = case field
                 when "turn", "scale"
                   joint_delta(ctx, handle, field, initial, center, axes, start, point)
                 else
                   delta = viewport_delta(ctx, center, axes, handle, start, point)
                   position = inverse.transform_point(center + delta)
                   value = joint_position_value(rig, pose, name, field, position)
                   Rig.vector(value)
                 end
          draft = rig.key(clip, at, name, field, data)
          rig.pose(draft, at)
          @rig_draft = draft
        end
        nil
      }
      finish = ->(commit : Bool) {
        draft, @rig_draft = @rig_draft, nil
        replace_clip(draft) if commit && draft && active_clip_doc.same?(doc) && doc.clip.same?(clip)
        nil
      }
      JointDrag.new(sample, finish)
    end

    private def joint_position_value(rig, pose, name, field, position)
      if field.starts_with?("parent:")
        parent = rig.joints[Rig.parent_source(field)]
        inverse = pose.joint_matrix(parent).inverse_affine_3d? || raise ArgumentError.new("Singular parent")
        inverse.transform_point(position)
      elsif field == "move"
        rig.offset(pose, rig.joints[name], position)
      else
        position
      end
    end

    private def viewport_delta(ctx, center, axes, handle, start, point)
      projection = ctx.projection
      axis = TransformGizmo::AXES.index(handle).try { |i| axes[i] }
      plane = TransformGizmo::PLANES.index(handle)
      normal = plane ? axes[plane] : projection.forward
      normal = (normal - axis * normal.dot(axis)).normalized if axis
      a = projection.ray(*start).on_plane(center, normal) || raise ArgumentError.new("Orbit the camera to see this axis")
      b = projection.ray(*point).on_plane(center, normal) || raise ArgumentError.new("Orbit the camera to see this axis")
      axis ? axis * (b - a).dot(axis) : b - a
    end

    private def joint_delta(ctx, handle, field, initial, center, axes, start, point)
      values = initial.dup
      axis = TransformGizmo::AXES.index(handle)
      if field == "scale"
        delta = ((point[0] - start[0]) - (point[1] - start[1])) / 100.0
        values.each_index { |i| values[i] += delta if axis.nil? || i == axis }
      elsif axis
        pivot = ctx.projection.project(center) || raise ArgumentError.new("Joint behind camera")
        a = ::Math.atan2(start[1] - pivot[1], start[0] - pivot[0])
        b = ::Math.atan2(point[1] - pivot[1], point[0] - pivot[0])
        sign = axes[axis].dot(ctx.projection.forward) < 0 ? -1 : 1
        radians = sign * ::Math.atan2(::Math.sin(b - a), ::Math.cos(b - a))
        offset = JointPoint.new(initial[0].to_f32, initial[1].to_f32, initial[2].to_f32)
        unit = JointPoint.new
        unit[axis] = 1_f32
        turn = Garnet::Math::Quaternion.axis_angle(unit, radians.to_f32)
        return Rig.vector(Rig.turn(Rig.rotation(offset) * turn, offset))
      end
      values
    end
  end
end
