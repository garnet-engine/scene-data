# The Sound studio renders the open scene with its own camera. It never
# routes pointer events through scene selection, transforms or placement.
class Garnet::Editor::WorkshopViewport
  @acoustic_camera : Garnet::Entity?

  def draw_zone_stage(canvas, w, h, stage : E::ZoneStage, map, name, draws)
    camera = @acoustic_camera ||= begin
      node = Garnet::Entity.new
      @world.adopt(node)
      node
    end
    camera << S::Camera3D.perspective(0.83_f32, near: stage.distance * 0.002_f32, far: stage.distance * 20_f32)
    camera << S::Transform3D.new(stage.matrix)
    instance = @document.preview
    rect = Garnet::Math::Rect.new(0_f32, 0_f32, w, h)
    target = target_for(w, h)
    begin
      hidden = hide_nodes(instance)
      frame = if custom = @scene_renderer
                custom.call(canvas, instance, camera, target, rect, nil, draws, true)
              else
                @scene.draw_3d(canvas, instance.root, camera, target, rect, SCENE_CLEAR) do |owner, draw|
                  if id = instance.node_id?(owner)
                    draws << {id, draw}
                  end
                end
              end
    ensure
      hidden.try { |restore| show_nodes(restore) }
    end
    view = G::ViewportProjection.new(rect, frame)
    draw_ground_grid(canvas, view, stage.focus, stage.distance)
    paint_zone_map(E::OverlayContext.new(canvas, view, instance, nil), map, name, stage.preview) if map
    view
  end
end

module Garnet::Editor
  class ZoneStage
    alias Point = Tuple(Float32, Float32)
    alias Zone = Audio::AcousticZone
    alias V = Garnet::Math::Vec3
    alias U = Garnet::UI
    alias Color = Garnet::Color
    private AXES        = {V.new(1, 0, 0), V.new(0, 1, 0), V.new(0, 0, 1)}
    private GOLD        = Color.hex(0xffbd56)
    private TEAL        = Color.hex(0x52e7b2)
    private INK         = Color.hex(0x14212c)
    private AXIS_COLORS = {Color.hex(0xff8077), Color.hex(0x78e696), Color.hex(0x76bbff)}

    record Handle, point : Point, position : V, axis : Int32? = nil, sign : Int32 = 1
    private record Drag, handle : Handle, start : V, normal : V, view : ViewportProjection

    getter focus = V.new
    getter distance = 18_f32
    getter preview : Zone?
    getter handles = [] of Handle
    getter tool = :shape
    @yaw = 0.52_f32
    @pitch = 0.38_f32
    @fit = true
    @selection : String?
    @drag : Drag?
    @previous : Point?
    @view : ViewportProjection?
    @draws = [] of Tuple(String, Graphics::Draw3D)
    @zone : Zone?

    def matrix
      Matrix.identity.translate(@focus.x, @focus.y, @focus.z).rotate_y(@yaw).rotate_x(-@pitch).translate(0_f32, 0_f32, @distance)
    end

    def select(name, zone)
      cancel
      @fit = true if name != @selection
      @selection = name
      @zone = zone
      @view = nil
      @handles.clear
    end

    def tool=(@tool : Symbol)
      cancel
      @handles.clear
    end

    def frame
      cancel
      @fit = true
    end

    def cancel
      @drag = nil
      @previous = nil
      @preview = nil
    end

    def draw(viewport, canvas, width, height, map, name, listener)
      return unless width > 1 && height > 1
      zone = @preview || @zone || return
      radius = zone.radius.try(&.to_f32) || zone.half_size.as(Audio::Position).to_vec3.length
      view = render(viewport, canvas, width, height, map, name, zone.center.to_vec3, radius)
      draw_handles(canvas, view, zone, listener)
    end

    private def render(viewport, canvas, width, height, map, name, center, radius)
      if @fit
        @focus = center
        @distance = (radius * 2.9_f32 * {1_f32, height / width}.max).clamp(0.1_f32, 100_000_f32)
        @fit = false
      end
      @draws.clear
      @view = viewport.draw_zone_stage(canvas, width, height, self, map, name, @draws)
    end

    private def draw_handles(canvas, view, zone, listener)
      @handles.clear
      center = zone.center.to_vec3
      dot(canvas, view, listener.to_vec3, TEAL, @tool == :listen)
      return if @tool == :listen
      inset = @tool == :fade ? zone.fade.to_f32 : 0_f32
      AXES.each_with_index do |axis, index|
        size = zone.half_size.try(&.to_vec3[index]) || zone.radius.as(Float64).to_f32
        next if view.forward.dot(axis).abs > 0.99_f32
        {-1, 1}.each do |sign|
          position = center + axis * (size - inset) * sign.to_f32
          dot(canvas, view, position, @tool == :fade ? GOLD : AXIS_COLORS[index], true, index, sign)
        end
      end
      dot(canvas, view, center, GOLD, true) if @tool == :shape
    end

    private def dot(canvas, view, position, color, active, axis = nil, sign = 1)
      point = view.project(position) || return
      @handles << Handle.new(point, position, axis, sign) if active
      x, y = point
      canvas.fill(Garnet::Vector::Path.circle(x, y, active ? 6 : 4), INK)
      canvas.fill(Garnet::Vector::Path.circle(x, y, active ? 4.5 : 2.5), color)
    end

    private def place_listener(view, point, listen)
      center = @zone.try(&.center.to_vec3) || @focus
      position = view.pick_hit(@draws, *point).try(&.point) ||
                 view.ray(*point).on_plane(center, view.forward) || return
      listen.call(Audio::Position.new(position.x, position.y, position.z))
      Handle.new(point, position)
    end

    private def start(point, listen)
      view = @view || return
      cancel
      handle = @handles.reverse_each.min_by? { |item| (item.point[0] - point[0]) ** 2 + (item.point[1] - point[1]) ** 2 }
      unless handle && ::Math.hypot(handle.point[0] - point[0], handle.point[1] - point[1]) <= 11
        return unless @tool == :listen
        handle = place_listener(view, point, listen) || return
      end
      normal = view.forward
      if axis = handle.axis
        unit = AXES[axis]
        normal = (normal - unit * normal.dot(unit)).normalized? || return
      end
      hit = view.ray(*point).on_plane(handle.position, normal) || return
      @drag = Drag.new(handle, hit, normal, view)
    end

    private def move(point, listen)
      drag = @drag || return
      handle = drag.handle
      hit = drag.view.ray(*point).on_plane(handle.position, drag.normal) || return
      delta = hit - drag.start
      if @tool == :listen
        pos = handle.position + delta
        listen.call(Audio::Position.new(pos.x, pos.y, pos.z))
      elsif zone = @zone
        @preview = reshape(zone, handle, delta)
      end
    end

    private def reshape(zone, handle, delta)
      center, radius, size, fade = zone.center, zone.radius, zone.half_size, zone.fade
      if axis = handle.axis
        amount = delta[axis].to_f64 * handle.sign
        if @tool == :fade
          limit = size ? {size.x, size.y, size.z}.min : radius.as(Float64)
          fade = (fade - amount).clamp(0.0, limit)
        elsif size
          values = [size.x, size.y, size.z]
          values[axis] = {values[axis] + amount, fade, 0.001}.max
          size = Audio::Position.new(values[0], values[1], values[2])
        else
          radius = {radius.as(Float64) + amount, fade, 0.001}.max
        end
      else
        center = Audio::Position.new(center.x + delta.x, center.y + delta.y, center.z + delta.z)
      end
      Zone.new(zone.snapshot, center, radius: radius, half_size: size, fade: fade, priority: zone.priority)
    end

    def dimensions
      zone = @preview || @zone || return ""
      center = zone.center
      text = if size = zone.half_size
               "Half size  #{coordinates(size)}"
             else
               "Radius  #{zone.radius.as(Float64).round(2)}"
             end
      "Center  #{coordinates(center)}    #{text}    Fade  #{zone.fade.round(2)}"
    end

    def coordinates(pos)
      "#{pos.x.round(2)}, #{pos.y.round(2)}, #{pos.z.round(2)}"
    end

    def bind(panel, listen : Proc(Audio::Position, Nil), &commit : Zone -> Nil)
      bind_input(panel, listen, commit)
    end

    def bind_input(panel, listen : Proc(Audio::Position, Nil), commit : Proc(Zone, Nil)? = nil)
      interaction = panel[U::Interactive].state
      interaction.on(:pointer_down) { |event| event.local_position.try { |point| start(point, listen) } }
      interaction.on(:pointer_move) { |event| event.local_position.try { |point| move(point, listen) } }
      interaction.on(:pointer_cancel) { |_| cancel }
      interaction.on(:pointer_up) do |event|
        value = @preview
        cancel
        event.defer { commit.call(value) } if commit && value && value != @zone
      end
      interaction.on(:pointer_down, button: :right) do |event|
        event.prevent_default
        cancel
        @previous = event.local_position
      end
      interaction.on(:pointer_move, button: :right) do |event|
        next unless (point = event.local_position) && (previous = @previous)
        @yaw -= (point[0] - previous[0]) * 0.009_f32
        @pitch = (@pitch + (point[1] - previous[1]) * 0.009_f32).clamp(-1.5_f32, 1.5_f32)
        @previous = point
      end
      interaction.on(:pointer_cancel, button: :right) { |_| cancel }
      interaction.on(:pointer_up, button: :right) { |_| @previous = nil }
      panel << U::WheelHandler.event do |wheel|
        unless @drag
          @distance = (@distance * ::Math.exp((wheel.delta_y * 0.004_f32).clamp(-2_f32, 2_f32))).clamp(0.1_f32, 100_000_f32)
        end
        {wheel.delta_x, wheel.delta_y}
      end
    end
  end
end

module Garnet::Editor
  class SoundMode
    getter zone_stage : ZoneStage?

    private def toggle_zone_stage
      if @zone_stage
        @zone_stage = nil
        @seen = nil
      else
        open_zone_stage
      end
    end

    private def open_zone_stage
      ref = @mix || return
      name = @zone_name
      return unless @reference == ref || open_asset(ref)
      @zone_name = name
      mix_page(:zones)
      @zone_stage = ZoneStage.new
    end

    private def mount_zone_stage(stage, file, map, name)
      @studio.children.to_a.each(&.kill!)
      @studio_scroll = nil
      @patch_editor = nil
      stage.select(name, map.zones[name])
      tools = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 8_f32, gap: 5_f32, shrink: 0_f32)))
      @studio << tools
      build(tools) do |gui|
        gui.row(wrap: true, align: :center, gap: 6, shrink: 0) do
          button(gui, "‹ Zones", "zone-back") { toggle_zone_stage }
          gui.label(name, size: 14)
          button(gui, "Next", "zone-next") { next_zone } if map.zones.size > 1
          gui.spacer
          gui.label("Unsaved", color: PRIMARY) if file.dirty?
          button(gui, "Save", "save") { save }
        end
        gui.row(wrap: true, align: :center, gap: 5, shrink: 0) do
          {:shape => "Shape", :fade => "Fade", :listen => "Listener"}.each do |tool, title|
            button(gui, title, "zone-tool-#{tool}", stage.tool == tool) { stage.tool = tool; @seen = nil }
          end
          gui.spacer
          button(gui, "Frame", "zone-frame") { stage.frame }
        end
        hint = case stage.tool
               when :listen then "Click a surface or drag the green listener to hear the mix."
               when :fade   then "Drag an inner handle inward to widen the fade."
               else              "Drag the gold center to move or a colored handle to resize."
               end
        gui.label(hint, size: 12, color: MUTED)
      end
      pad = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: 0_f32, min_height: 0_f32, min_width: 0_f32), clip: true))
      @studio << pad
      pad << U::Interactive.new
      pad << U::Semantics.new(:slider, "Edit acoustic zone in 3D", test_id: "sound-zone-stage")
      pad << U::ContentPaint.new do |canvas, width, height|
        stage.draw(context.workspace.viewport, canvas, width, height, map, name, @zone_point)
      end
      doc = file.document
      revision = doc.revision
      stage.bind(pad, ->(position : Audio::Position) { hear_position(position); nil }) do |zone|
        next unless @zone_stage.same?(stage) && @zone_name == name && current.try(&.document).same?(doc)
        begin
          raise ArgumentError.new("The mixer changed during this drag. Try the edit again.") unless doc.revision == revision
          data = doc.tree["acoustics"]
          data["zones"].as_h[name] = zone.to_json_any
          doc.apply_json([JSON.parse({op: "set_acoustics", value: data}.to_json)], revision)
          @notice = ""
        rescue ex
          problem(ex)
        end
      end
      footer = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 6_f32, gap: 4_f32, shrink: 0_f32)))
      @studio << footer
      build(footer) do |gui|
        gui.label("Right-drag to orbit  ·  Scroll to zoom", size: 11, color: MUTED)
        gui.label(size: 12) { stage.tool == :listen ? "Listener  #{stage.coordinates(@zone_point)}" : stage.dimensions }
        gui.label(size: 12, color: SIGNAL) do
          map.weights({zone_listener}).select { |_, amount| amount > 0 }.join("   ·   ") { |key, value| "#{key} #{(100 * value).round(1)}%" }
        end
      end
    end
  end
end
