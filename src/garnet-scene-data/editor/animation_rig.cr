module Garnet::Editor
  class AnimationMode
    private alias Rig = Garnet::Model::RigMotion
    private alias JointPoint = Garnet::Math::Vec3
    private alias PenPath = Garnet::Vector::Path
    @rig_joint : String?
    @rig_draft : A::PropertyClip?
    @rig_field = "move"
    @rig_plane = "Front"
    @rig_search = ""
    @rig_page = 0
    @rig_error : String?
    @rig_zoom = 1.0
    @rig_mirror = false
    @rig_distance = 1_f32
    @rig_map = {} of String => String
    @rig_library : Model::PoseLibrary?
    @rig_trail = false
    @rig_mask = false
    @paint_weight = 0.5_f32
    @paint_radius = 28_f32
    @painting = false
    @paint_draft : Hash(String, Float32)?
    @mapping_page = 0

    private def curve_tools(scroll, font, cb, mirror, clip)
      refs = @timeline_selection.ids.compact_map { |id| mirror.item?(id).try { |item| TL::ClipProjection.key_ref(item) } }.uniq!
      scroll << UIHelp.section_card(font, "Curve tools", cb) do |card|
        line = UIHelp.row(wrap: true)
        line << UIHelp.action_button(font, "Reference…", test_id: "anim-curve-reference") do
          context.pick_asset("Reference clip", kinds: [D::AnimClipDocument::KIND]) do |id|
            if source = context.workspace.animation_library.clip?(id)
              @curve_editor.try(&.capture_ghost(TL::ClipProjection.document(source)))
              @ui_revision &+= 1
            end
          end
        end
        gaps = A::ClipEdits.loop_gaps(clip)
        line << UIHelp.action_button(font, "Close loop (#{gaps.size})", enabled: !gaps.empty?, tooltip: gaps.join("\n"), test_id: "anim-close-loop") { replace_clip(A::ClipEdits.close_loop(clip)) }
        card << line
        if refs.size >= 3
          {"smooth" => 0.5, "simplify" => 0.01, "noise" => 0.05}.each do |mode, value|
            row = UIHelp.row
            row << UIHelp.flex_label(font, mode.capitalize)
            row << UIHelp.input_field(font, value.to_s, width: 60_f32, test_id: "anim-#{mode}") do |text|
              if (amount = text.to_f64?) && amount.finite? && amount >= 0
                replace_clip(A::ClipEdits.filter_keys(clip, refs, mode, amount))
              end
            end
            card << row
          end
          card << UIHelp.text_label(font, "Enter an amount to apply", muted: true)
        else
          card << UIHelp.text_label(font, "Select 3+ keys to filter", muted: true)
        end
      end
    end

    private def replace_clip(clip)
      apply_clip_operations([JSON.parse({op: "replace_document", value: clip.to_json_any}.to_json)])
    end

    private def current_rig
      reference = @preview.model_asset || return
      context.workspace.animation_library.rig?(reference)
    rescue error : Exception
      @rig_error = error.message
      nil
    end

    private def selected_joint(rig)
      name = @rig_joint
      name && rig.joints.has_key?(name) ? name : rig.joints.keys.first?
    end

    private def rig_change(&)
      @preview.pause
      @rig_error = nil
      yield
    rescue error : ArgumentError | IO::Error | KeyError | JSON::ParseException
      @rig_error = error.message
    ensure
      @ui_revision &+= 1
    end

    private def rig_edit(rig, &)
      rig_change do
        clip = yield
        rig.pose(clip, @playhead.time)
        replace_clip(clip)
      end
    end

    private def show_skeleton(bar)
      @rig_error = nil
      slot = @blend_slot || return
      set_slot_visible(slot, true)
      slot.children.to_a.each &.kill!
      font = context.font
      rig = current_rig
      unless rig && selected_joint(rig)
        slot << UIHelp.text_label(font, @rig_error || "Choose a model with named transform nodes to edit its skeleton.", muted: true)
        slot << UIHelp.action_button(font, "Choose model…", test_id: "anim-rig-model") do
          context.pick_asset("Preview Model", kinds: ["model"]) { |reference| self.preview_model = reference }
        end
        return
      end
      update_timeline_dock_title(@rig_mask ? "Joint mask" : "Skeleton")
      add_rig_views(bar, font)
      if rig.joints.size == 1
        slot << UIHelp.text_label(font, "Single transform · no joint chain. Drag to key its position.", muted: true)
      else
        slot << UIHelp.text_label(font, @rig_mask ? "Select a joint to edit layer influence" : "Select a joint · drag to key · grey shows bind pose", muted: true)
      end
      mount_rig_plot(slot, rig)
    end

    private def add_rig_views(bar, font)
      %w[Front Side Top].each do |plane|
        bar << UIHelp.action_button(font, plane, variant: :quiet, marked: @rig_plane == plane, test_id: "anim-rig-#{plane}") do
          @rig_plane = plane
          @seen_editor_key = nil
        end
      end
      bar << UIHelp.action_button(font, "−", tooltip: "Zoom out") { @rig_zoom = {@rig_zoom / 1.25, 0.25}.max }
      bar << UIHelp.action_button(font, "+", tooltip: "Zoom in") { @rig_zoom = {@rig_zoom * 1.25, 8.0}.min }
      bar << UIHelp.action_button(font, "Path", marked: @rig_trail, tooltip: "Show joint trajectory") do
        @rig_trail = !@rig_trail
        @seen_editor_key = nil
      end
    end

    private def plane_point(v)
      case @rig_plane
      when "Side" then {v.z.to_f64, v.y.to_f64}
      when "Top"  then {v.x.to_f64, v.z.to_f64}
      else             {v.x.to_f64, v.y.to_f64}
      end
    end

    private def unproject(x, y, old)
      case @rig_plane
      when "Side" then JointPoint.new(old.x, y.to_f32, x.to_f32)
      when "Top"  then JointPoint.new(x.to_f32, old.y, y.to_f32)
      else             JointPoint.new(x.to_f32, y.to_f32, old.z)
      end
    end

    private def fit_rig(rig, w, h)
      pts = rig.joints.values.map { |i| plane_point(rig.rest.joint_position(i)) }
      left, right = pts.minmax_of(&.[0])
      bottom, top = pts.minmax_of(&.[1])
      scale = 0.8 * @rig_zoom * {w / {right - left, 0.1}.max, h / {top - bottom, 0.1}.max}.min
      {w / 2.0 - scale * (left + right) / 2, h / 2.0 + scale * (top + bottom) / 2, scale}
    end

    private def project_joint(v, view)
      x, y = plane_point(v)
      {view[0] + view[2] * x, view[1] - view[2] * y}
    end

    private def rig_line(canvas, a, b, color, width = 1.5)
      path = PenPath.build do |pen|
        pen.move_to(*a)
        pen.line_to(*b)
      end
      canvas.stroke(path, color, Garnet::Vector::Stroke.new(width: width))
    end

    private def draw_bones(canvas, rig, pose, view, selected, rest = false)
      weights = @paint_draft || active_graph_doc.try(&.graph.region?(@active_layer)).try(&.mask).try(&.weights)
      rig.joints.each do |name, i|
        pos = project_joint(pose.joint_position(i), view)
        color = weights ? ACTIVE_GRN.with_alpha(0.18_f32 + 0.82_f32 * weights.fetch(name, 0_f32)) : UIHelp::FG
        color = FADE_AMBER if name == selected
        color = UIHelp::MUTED.with_alpha(0.4_f32) if rest
        if parent = pose.node_parent(i)
          rig_line(canvas, project_joint(pose.joint_position(parent), view), pos, color, rest ? 1.0 : 2.0)
        end
        canvas.fill(PenPath.circle(*pos, name == selected ? 5 : 3), color) unless rest
      end
    end

    private def draw_targets(canvas, clip, view, rig, pose, selected)
      origin = project_joint(pose.joint_position(rig.joints[selected]), view)
      %w[two_bone aim fabrik pole].each do |field|
        data = clip.track?(Rig.path(selected, field)).try(&.sample(@playhead.time)) || next
        next unless data.size == 3
        x, y = project_joint(JointPoint.new(data[0].to_f32, data[1].to_f32, data[2].to_f32), view)
        color = field == "pole" ? REC_RED : ACTIVE_GRN
        rig_line(canvas, origin, {x, y}, color)
        rig_line(canvas, {x - 6, y}, {x + 6, y}, color)
        rig_line(canvas, {x, y - 6}, {x, y + 6}, color)
      end
    end

    private def rig_pose(rig, clip)
      clip ? rig.pose(clip, @playhead.time) : @preview.rig.pose || rig.rest
    rescue ArgumentError | KeyError
      rig.rest
    end

    private def draw_rig_grid(canvas, width, height)
      17.times do |i|
        shade = UIHelp::MUTED.with_alpha(i == 8 ? 0.22_f32 : 0.07_f32)
        canvas.fill(PenPath.rect(i * width / 16, 0, 1, height), shade)
        canvas.fill(PenPath.rect(0, i * height / 16, width, 1), shade)
      end
    end

    private def mount_rig_plot(slot, rig)
      pad = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: 0_f32, min_height: 0_f32), clip: true, background: PANEL_BG))
      view = {0.0, 0.0, 1.0}
      trail = [] of JointPoint
      trail_key = nil.as(Tuple(String, UInt64)?)
      pad << U::ContentPaint.new do |canvas, width, height|
        next unless width > 0 && height > 0
        selected = selected_joint(rig) || next
        draw_rig_grid(canvas, width, height)
        view = fit_rig(rig, width.to_f64, height.to_f64)
        clip = @rig_draft || active_clip_doc.try(&.clip)
        pose = rig_pose(rig, clip)
        draw_bones(canvas, rig, rig.rest, view, selected, true)
        if @rig_trail && clip
          if trail_key != {selected, clip.object_id}
            trail = Array.new(31) { |i| rig.pose(clip, clip.duration * i / 30).joint_position(rig.joints[selected]) } rescue [] of JointPoint
            trail_key = {selected, clip.object_id}
          end
          trail.each_cons_pair { |a, b| rig_line(canvas, project_joint(a, view), project_joint(b, view), ACTIVE_GRN) }
        end
        draw_bones(canvas, rig, pose, view, selected)
        draw_targets(canvas, clip, view, rig, pose, selected) if clip
      end
      bind_rig_plot(pad, rig) { view }
      slot << pad
    end

    private def bind_rig_plot(pad, rig, &view : -> Tuple(Float64, Float64, Float64))
      pad << U::Interactive.new
      pad << U::Semantics.new(:slider, "Skeleton", test_id: "anim-rig-plot")
      input = pad[U::Interactive].state
      input.on(:pointer_down) do |event|
        point = event.local_position || next
        @preview.pause
        if @rig_mask && @painting
          brush(rig, view.call, point)
          next
        end
        pose = rig_pose(rig, active_clip_doc.try(&.clip))
        name = rig.joints.keys.min_by do |key|
          x, y = project_joint(pose.joint_position(rig.joints[key]), view.call)
          (point[0] - x) ** 2 + (point[1] - y) ** 2
        end
        x, y = project_joint(pose.joint_position(rig.joints[name]), view.call)
        @rig_field = "move" if @rig_field.starts_with?("parent:") && name != @rig_joint
        @rig_joint = name if (point[0] - x) ** 2 + (point[1] - y) ** 2 < 144
        @ui_revision &+= 1
      end
      bind_plot_motion(input, rig, &view)
    end

    private def bind_plot_motion(input, rig, &view : -> Tuple(Float64, Float64, Float64))
      input.on(:pointer_move) do |event|
        next unless input.pressed? && (point = event.local_position)
        if @rig_mask && @painting
          brush(rig, view.call, point)
          next
        end
        clip = active_clip_doc.try(&.clip) || next
        name = selected_joint(rig) || next
        ox, oy, scale = view.call
        rig_change { @rig_draft = drag_rig(rig, clip, name, (point[0] - ox) / scale, (oy - point[1]) / scale) }
      end
      finish_plot_input(input)
    end

    private def finish_plot_input(input)
      input.on(:pointer_cancel) { |_| @paint_draft = nil; @rig_draft = nil }
      input.on(:pointer_up) do |event|
        if weights = @paint_draft
          @paint_draft = nil
          event.defer { commit_mask(weights) }
        end
        if draft = @rig_draft
          @rig_draft = nil
          event.defer { replace_clip(draft) }
        end
      end
    end

    private def drag_rig(rig, clip, name, x, y)
      i = rig.joints[name]
      pose = rig.pose(clip, @playhead.time)
      point = unproject(x, y, handle_center(rig, clip, pose, name))
      value = case @rig_field
              when "scale"
                x0, y0 = plane_point(pose.joint_position(i))
                unproject(x - x0, y - y0, JointPoint.new)
              when .starts_with?("parent:")
                parent = rig.joints[Rig.parent_source(@rig_field)]
                inverse = pose.joint_matrix(parent).inverse_affine_3d? || raise ArgumentError.new("Singular parent")
                inverse.transform_point(point)
              when "move" then rig.offset(pose, i, point)
              when "turn"
                ox, oy = plane_point(pose.joint_position(i))
                angle = (::Math.atan2(y - oy, x - ox) * 180 / ::Math::PI).to_f32
                case @rig_plane
                when "Side" then JointPoint.new(-angle, 0_f32, 0_f32)
                when "Top"  then JointPoint.new(0_f32, -angle, 0_f32)
                else             JointPoint.new(0_f32, 0_f32, angle)
                end
              else point
              end
      draft = rig.key(clip, @playhead.time, name, @rig_field, Rig.vector(value))
      rig.pose(draft, @playhead.time)
      draft
    end

    private def rig_inspector(scroll, font, cb, clip)
      scroll << UIHelp.text_label(font, @rig_error.to_s, color: REC_RED) if @rig_error
      rig = current_rig || return
      selected = selected_joint(rig) || return
      scroll << UIHelp.section_card(font, selected, cb) do |card|
        if clip
          rig_fields(card, font, rig, clip, selected)
        else
          mask_fields(card, font, rig, selected)
        end
      end
      if rig.joints.size > 1
        scroll << UIHelp.section_card(font, "Joints · #{rig.joints.size}", cb) do |card|
          joint_list(card, font, rig, selected)
        end
      end
      return unless clip
      scroll << UIHelp.section_card(font, "Retarget motion", cb) { |card| compare_controls(card, font, cb, rig) }
      scroll << UIHelp.section_card(font, "Pose library", cb) { |card| pose_controls(card, font, rig, clip) }
      scroll << UIHelp.section_card(font, "Bake motion", cb) do |card|
        card << UIHelp.text_label(font, "Replaces joint tracks · undoable", muted: true)
        card << UIHelp.action_button(font, "Bake constraints", test_id: "anim-bake-ik") { rig_edit(rig) { rig.bake(clip) } }
        rig.asset.clips.each_with_index do |take, i|
          card << UIHelp.action_button(font, "Import  #{take.name || "Take #{i + 1}"}", test_id: "anim-take:#{i}") { rig_edit(rig) { rig.bake(clip, take) } }
        end
      end
    end

    private def joint_list(card, font, rig, selected)
      card << UIHelp.text_label(font, "Find a joint", muted: true)
      card << UIHelp.input_field(font, @rig_search, placeholder: "Find a joint…", width: 168_f32, test_id: "anim-joint-search") do |text|
        @rig_search = text.strip.downcase
        @rig_page = 0
        @ui_revision &+= 1
      end
      matches = rig.joints.select { |name, _| name.downcase.includes?(@rig_search) }
      last_page = {0, (matches.size - 1) // 12}.max
      @rig_page = @rig_page.clamp(0, last_page)
      if last_page > 0
        pages = UIHelp.row
        pages << UIHelp.action_button(font, "‹", enabled: @rig_page > 0) { @rig_page -= 1; @ui_revision &+= 1 }
        pages << UIHelp.flex_label(font, "#{@rig_page + 1} / #{last_page + 1}")
        pages << UIHelp.action_button(font, "›", enabled: @rig_page < last_page) { @rig_page += 1; @ui_revision &+= 1 }
        card << pages
      end
      matches.to_a[@rig_page * 12..].first(12).each do |name, index|
        depth = 0
        while parent = rig.rest.node_parent(index)
          index = parent
          depth += 1
        end
        card << UIHelp.action_button(font, "#{"  " * depth.clamp(0, 6)}#{name}", marked: selected == name, variant: :quiet, test_id: "anim-joint:#{name}") do
          @rig_field = "move" if @rig_field.starts_with?("parent:")
          @rig_joint = name
          @ui_revision &+= 1
        end
      end
    end

    private def rig_fields(card, font, rig, clip, name)
      tools = UIHelp.row(wrap: true)
      {"move" => "Move", "turn" => "Turn", "scale" => "Scale", "two_bone" => "Two bone", "pole" => "Pole", "fabrik" => "FABRIK", "aim" => "Aim"}.each do |id, title|
        next if rig.joints.size == 1 && !Rig::FK.includes?(id)
        tools << UIHelp.action_button(font, title, marked: @rig_field == id, variant: :quiet, test_id: "anim-tool:#{id}") do
          @rig_field = id
          @ui_revision &+= 1
        end
      end
      card << tools
      field = @rig_field
      parent_controls(card, font, rig, clip, name) if rig.joints.size > 1
      values = joint_values(rig, clip, name, field)
      card << UIHelp.text_label(font, Rig::FK.includes?(field) ? "Local offset from bind pose" : "Model-space target", muted: true)
      line = UIHelp.row(wrap: true)
      %w[X Y Z].each_with_index do |axis, i|
        line << UIHelp.text_label(font, axis, muted: true)
        line << joint_input(font, rig, clip, name, field, values, i)
      end
      card << line
      scalars = {"limit" => 180.0}
      scalars["weight"] = 1.0 unless Rig::FK.includes?(field)
      scalars["length"] = 3.0 if field == "fabrik"
      scalars.each do |key, initial|
        row = UIHelp.row
        row << UIHelp.flex_label(font, {"limit" => "Max turn (°)", "weight" => "Influence", "length" => "Chain length"}[key])
        data = clip.track?(Rig.path(name, key)).try(&.sample(@playhead.time)) || [initial]
        row << joint_input(font, rig, clip, name, key, data, 0)
        card << row
      end
      joint_actions(card, font, rig, clip, name, field, values)
    end

    private def parent_controls(card, font, rig, clip, name)
      path = clip.tracks.map(&.path).find { |id| id.starts_with?("$rig/parent:") && id.lchop(Rig::PREFIX).partition('/')[2] == name }
      if path
        field = path.lchop(Rig::PREFIX).partition('/')[0]
        card << UIHelp.action_button(font, "Parent · #{Rig.parent_source(field)}", marked: @rig_field == field) { @rig_field = field; @ui_revision &+= 1 }
      else
        card << UIHelp.text_label(font, "Follow joint by name", muted: true)
        card << UIHelp.input_field(font, "", placeholder: "Follow joint by name…", width: 168_f32, test_id: "anim-parent-joint") do |text|
          field = Rig.parent_field(text.strip)
          rig_edit(rig) { rig.key(clip, @playhead.time, name, field, [0.0, 0.0, 0.0]) }
        end
      end
    end

    private def joint_values(rig, clip, name, field)
      existing = clip.track?(Rig.path(name, field)).try(&.sample(@playhead.time))
      return existing if existing && existing.size == 3
      return [0.0, 0.0, 0.0] if Rig::FK.includes?(field)
      target = rig_pose(rig, clip).joint_position(rig.joints[name])
      target += JointPoint.new(0_f32, 0_f32, 1_f32) if field == "aim" || field == "pole"
      Rig.vector(target)
    end

    private def joint_input(font, rig, clip, name, field, values, i)
      UIHelp.input_field(font, values[i].round(3).to_s, width: 52_f32, test_id: "anim-joint-#{field}:#{i}") do |text|
        rig_edit(rig) do
          updated = values.dup
          updated[i] = text.to_f64
          rig.key(clip, @playhead.time, name, field, updated)
        end
      end
    end

    private def joint_actions(card, font, rig, clip, name, field, values)
      row = UIHelp.row(wrap: true)
      row << UIHelp.action_button(font, "Key", variant: :primary, test_id: "anim-joint-key") do
        rig_edit(rig) { rig.key(clip, @playhead.time, name, field, values) }
      end
      path = Rig.path(name, field)
      row << UIHelp.action_button(font, "Remove channel", enabled: !!clip.track?(path), test_id: "anim-joint-remove") do
        apply_clip_operations([JSON.parse({op: "remove_track", path: path}.to_json)])
      end
      card << row
    end

    private def mask_fields(card, font, rig, selected)
      layer = active_graph_doc.try(&.graph.region?(@active_layer)) || return
      value = layer.mask.try(&.weights[selected]?) || (layer.mask ? 0_f32 : 1_f32)
      card << UIHelp.text_label(font, "#{layer.name} · #{(100 * value).round.to_i}%")
      {false => "Joint", true => "Branch"}.each do |branch, label|
        line = UIHelp.row(wrap: true)
        line << UIHelp.flex_label(font, label)
        [0_f32, 0.5_f32, 1_f32].each do |weight|
          line << UIHelp.action_button(font, "#{(weight * 100).to_i}%", test_id: "anim-mask:#{label}:#{weight}") do
            weights = layer.mask.try(&.weights.dup) || rig.joints.keys.to_h { |key| {key, 1_f32} }
            nodes = rig.rest.branch_mask(rig.joints[selected])
            rig.joints.each { |key, i| weights[key] = weight if key == selected || (branch && nodes.has_key?(i)) }
            commit_mask(weights)
          end
        end
        card << line
      end
      card << UIHelp.action_button(font, "Paint joint weights", marked: @painting, test_id: "anim-mask-brush") do
        @painting = !@painting
        @ui_revision &+= 1
      end
      if @painting
        card << UIHelp.text_label(font, "Drag over joints · soft edge", muted: true)
        line = UIHelp.row(wrap: true)
        line << UIHelp.text_label(font, "Weight %")
        line << UIHelp.input_field(font, (@paint_weight * 100).round(1).to_s, width: 52_f32, test_id: "anim-mask-weight") do |text|
          rig_change { @paint_weight = (text.to_f32 / 100).clamp(0_f32, 1_f32) }
        end
        line << UIHelp.text_label(font, "Radius")
        line << UIHelp.input_field(font, @paint_radius.to_s, width: 52_f32) do |text|
          rig_change { @paint_radius = text.to_f32.clamp(3_f32, 250_f32) }
        end
        card << line
      end
    end

    private def commit_mask(weights)
      layer = active_graph_doc.try(&.graph.region?(@active_layer)) || return
      mask = A::BoneMask.new(layer.mask.try(&.name) || layer.name, weights)
      apply_graph_operations([JSON.parse({op: "set_layer_mask", layer: layer.name, mask: mask.to_json_any}.to_json)])
    end

    private def brush(rig, view, point)
      layer = active_graph_doc.try(&.graph.region?(@active_layer)) || return
      pose = rig_pose(rig, nil)
      rig.joints.each do |name, index|
        x, y = project_joint(pose.joint_position(index), view)
        strength = (1 - ::Math.hypot(x - point[0], y - point[1]) / @paint_radius).to_f32
        next unless strength > 0
        weights = @paint_draft ||= layer.mask.try(&.weights.dup) || rig.joints.keys.to_h { |key| {key, 1_f32} }
        old = weights.fetch(name, 0_f32)
        weights[name] = old + (@paint_weight - old) * strength
      end
    end

    private def mapping_controls(card, font, library, rig)
      names = library.poses.values.flat_map(&.joints.keys).uniq!.sort!
      card << UIHelp.action_button(font, "Auto match pose joints") do
        @rig_map = RetargetProfile.match(names, rig.joints.keys)
        @ui_revision &+= 1
      end
      card << UIHelp.text_label(font, "Map to selected joint", muted: true)
      if names.size > 6
        line = UIHelp.row
        last = (names.size - 1) // 6
        @mapping_page = @mapping_page.clamp(0, last)
        line << UIHelp.action_button(font, "‹", enabled: @mapping_page > 0) { @mapping_page -= 1; @ui_revision &+= 1 }
        line << UIHelp.flex_label(font, "Sources #{@mapping_page + 1} / #{last + 1}")
        line << UIHelp.action_button(font, "›", enabled: @mapping_page < last) { @mapping_page += 1; @ui_revision &+= 1 }
        card << line
      else
        @mapping_page = 0
      end
      names[@mapping_page * 6..].first(6).each do |source|
        target = @rig_map.fetch(source, source)
        line = UIHelp.row
        text = rig.joints.has_key?(target) ? target : "Unmapped"
        line << UIHelp.action_button(font, "#{source}  /  #{text}", variant: :quiet, test_id: "anim-map:#{source}") do
          if selected = selected_joint(rig)
            @rig_map[source] = selected
            @ui_revision &+= 1
          end
        end
        line << UIHelp.icon_button(AnimationIcons::CLOSE_X, "Reset #{source}", size: 22_f32) { @rig_map.delete(source); @ui_revision &+= 1 } if @rig_map.has_key?(source)
        card << line
      end
    end

    private def pose_controls(card, font, rig, clip)
      session = context.session || return
      path = File.join(session.project.root, ".garnet", "poses.json")
      library = @rig_library ||= File.file?(path) ? Model::PoseLibrary.from_json(File.read(path)) : Model::PoseLibrary.new
      card << UIHelp.text_label(font, "Save current pose as", muted: true)
      card << UIHelp.input_field(font, "", width: 168_f32, placeholder: "Save pose as…", test_id: "anim-save-pose") do |name|
        rig_change do
          raise ArgumentError.new("Pose already exists") if library.poses.has_key?(name.strip)
          library.capture(name.strip, rig.pose(clip, @playhead.time))
          Dir.mkdir_p(File.dirname(path))
          File.write(path, library.to_json)
        end
      end
      return if library.poses.empty?
      line = UIHelp.row(wrap: true)
      line << UIHelp.action_button(font, "Mirror X", marked: @rig_mirror) { @rig_mirror = !@rig_mirror; @ui_revision &+= 1 }
      line << UIHelp.text_label(font, "Scale")
      line << UIHelp.input_field(font, @rig_distance.to_s, width: 48_f32) { |text| rig_change { @rig_distance = text.to_f32 } }
      card << line
      mapping_controls(card, font, library, rig)
      card << UIHelp.text_label(font, "Retarget · source=target", muted: true)
      card << UIHelp.input_field(font, @rig_map.map { |a, b| "#{a}=#{b}" }.join(", "), width: 168_f32, placeholder: "Source=Target, …") do |text|
        rig_change do
          @rig_map = text.split(',', remove_empty: true).to_h do |part|
            source, _, target = part.partition('=')
            raise ArgumentError.new("Expected Source=Target") if target.strip.empty?
            {source.strip, target.strip}
          end
        end
      end
      library.poses.each do |name, pose|
        card << UIHelp.action_button(font, "Apply  #{name}", test_id: "anim-pose:#{name}") do
          rig_edit(rig) do
            applied = pose.apply(rig.asset, mapping: @rig_map, mirror: @rig_mirror, distance: @rig_distance, onto: rig.pose(clip, @playhead.time))
            rig.capture(clip, @playhead.time, applied, pose.joints.keys.map { |id| @rig_map.fetch(id, id) })
          end
        end
      end
    rescue IO::Error | JSON::ParseException
      card << UIHelp.text_label(font, "Could not read pose library", color: REC_RED)
    end
  end
end
