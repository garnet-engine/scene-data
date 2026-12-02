require "./viewport"
require "../triggers"

class Garnet::Editor::WorkshopViewport
  alias E = Garnet::Editor
  alias D = Garnet::SceneData
  alias U = Garnet::UI
  alias L = Garnet::Layout
  alias G = Garnet::Graphics
  alias S = Garnet::Scene::Components
  alias V = Garnet::Math::Vec3
  alias M = Garnet::Math::Mat4
  alias Point = Tuple(Float32, Float32)
  alias SceneRenderer = Proc(G::Recorder, D::Instance, Garnet::Entity, G::RenderTarget, Garnet::Math::Rect,
                             Garnet::Entity?, Array(Tuple(String, G::Draw3D)), Bool, G::Frame3D)

  private CLEAR       = Garnet::Color.new(0.045_f32, 0.066_f32, 0.09_f32, 1_f32)
  private SCENE_CLEAR = Garnet::Color.new(0.028_f32, 0.039_f32, 0.056_f32, 1_f32)
  private AXIS        = [
    Garnet::Color.new(0.94_f32, 0.27_f32, 0.22_f32, 1_f32),
    Garnet::Color.new(0.29_f32, 0.85_f32, 0.45_f32, 1_f32),
    Garnet::Color.new(0.29_f32, 0.61_f32, 0.99_f32, 1_f32),
  ]

  getter scene_panel : Garnet::Entity, game_panel : Garnet::Entity
  record SceneView, projection : G::ViewportProjection, draws : Array(Tuple(String, G::Draw3D)),
    handles : Hash(Int32, Point), markers : Array(Tuple(String, Point)), instance : D::Instance

  # Maps the displayed image to the logical pixels used by the game UI.
  record GameView, rect : Garnet::Math::Rect, width : Float32, height : Float32 do
    def self.fit(width : Float32, height : Float32, size : Tuple(Int32, Int32)?) : GameView
      return new(Garnet::Math::Rect.new(0_f32, 0_f32, width, height), width, height) unless size
      w, h = size
      raise ArgumentError.new("Preview dimensions must be positive") unless w > 0 && h > 0
      scale = {width / w, height / h}.min
      target_w, target_h = w * scale, h * scale
      new(Garnet::Math::Rect.new((width - target_w) / 2, (height - target_h) / 2, target_w, target_h), w.to_f32, h.to_f32)
    end

    def pointer(x : Float32, y : Float32) : Point?
      return unless rect.x <= x < rect.x + rect.width && rect.y <= y < rect.y + rect.height
      {(x - rect.x) * width / rect.width, (y - rect.y) * height / rect.height}
    end
  end

  record Presentation, frame : U::Frame, scene : SceneView?, bounds : L::Rect?, window_to_scene : M?,
    hud : U::Frame?, game : D::Instance?, game_view : GameView?

  @painted_scene : SceneView?
  @painted_hud : U::Frame?
  @painted_game : GameView?
  @presented : Presentation?

  def projection : G::ViewportProjection?
    @presented.try(&.scene).try(&.projection)
  end

  def prepare(& : -> U::Frame) : Presentation
    @painted_scene = nil
    @painted_hud = nil
    @painted_game = nil
    frame = yield
    bounds = scene_panel[U::Bounds].rect.get
    inverse = @scene.world_transform(scene_panel).inverse_affine_2d? if bounds
    Presentation.new(frame, @painted_scene, bounds, inverse, @painted_hud, game, @painted_game)
  end

  def present(view : Presentation) : Nil
    @presented = view
    if view.game.same?(game) && (hud = view.hud)
      @play_input.try &.present(hud)
    end
  end

  getter game : D::Instance?
  property tool = E::TransformTool::Move
  property? snap = false
  property? planar = false
  property? paused = false
  property? show_ui_bounds = false
  property? show_guides = true
  property? show_grid = false
  property? live_scene = false
  property? preview_camera = false
  # Draws contributed overlays over the scene view (see `Editor::Overlay`).
  property overlay : Proc(E::OverlayContext, Nil)?
  property game_resolution : Tuple(Int32, Int32)?
  property pixel_scale = {1_f32, 1_f32}
  property scene_renderer : SceneRenderer?
  property on_place : Proc(V, Nil)?
  getter scene_time : Float32 = 0_f32
  @scene = Garnet::Scene.new
  @camera = Garnet::Entity.new
  @view : U::Root?
  @play_view : U::Root?
  @play_input : U::Router?
  @mounted : D::Instance?
  @gesture : E::TransformGesture?
  @motion : Point?
  @cam_drag : Tuple(Point, Bool)?
  @hover_point : V?
  @focus = V.new(0_f32, 0.65_f32, 0_f32)
  @yaw = 0.48_f32
  @pitch = 0.51_f32
  @distance = 11_f32

  def camera_dragging? : Bool
    !@cam_drag.nil?
  end

  def interacting? : Bool
    !@gesture.nil? || !@motion.nil? || !@cam_drag.nil?
  end

  def begin_camera_drag(x : Float32, y : Float32, *, pan : Bool = false) : Bool
    return false unless local = scene_local_point(x, y)
    @cam_drag = {local, pan}
    true
  end

  def drag_camera(x : Float32, y : Float32) : Bool
    return false unless drag = @cam_drag
    return false unless (presented = @presented) && (inverse = presented.window_to_scene) && (camera = presented.scene.try(&.projection))
    previous, pan = drag
    current = inverse.transform(x, y)
    if pan || planar?
      a = camera.ray(*previous).on_plane(@focus, camera.forward)
      b = camera.ray(*current).on_plane(@focus, camera.forward)
      @focus += a - b if a && b
    else
      @yaw -= (current[0] - previous[0]) * 0.008_f32
      @pitch = (@pitch + (current[1] - previous[1]) * 0.008_f32).clamp(-1.45_f32, 1.45_f32)
    end
    @cam_drag = {current, pan}
    true
  end

  def end_camera_drag : Bool
    was = !@cam_drag.nil?
    @cam_drag = nil
    was
  end

  private def scene_local_point(x : Float32, y : Float32) : Point?
    return nil unless (presented = @presented) && (bounds = presented.bounds) && (inverse = presented.window_to_scene)
    local = inverse.transform(x, y)
    return nil unless local[0] >= 0 && local[1] >= 0 && local[0] <= bounds.width && local[1] <= bounds.height
    local
  end

  def set_camera(focus : V, yaw : Float32, pitch : Float32, distance : Float32) : Nil
    @focus = focus
    @yaw = yaw
    @pitch = pitch.clamp(-1.45_f32, 1.45_f32)
    @distance = distance.clamp(1.6_f32, 120_f32)
  end

  def pan_camera(right : Float32, forward : Float32, up : Float32 = 0_f32) : Nil
    sin_y = ::Math.sin(@yaw).to_f32
    cos_y = ::Math.cos(@yaw).to_f32
    step = @distance * 0.08_f32
    @focus = V.new(
      @focus.x + (cos_y * right - sin_y * forward) * step,
      @focus.y + up * step,
      @focus.z + (-sin_y * right - cos_y * forward) * step,
    )
  end

  def initialize(@document : D::Document, @selection : Garnet::Signals::State(String?), @world : Garnet::World,
                 @on_error : Proc(Exception, Nil), @on_select : Proc(String?, Nil)? = nil, *,
                 @camera_id = "camera", @hud_id = "hud")
    @world.adopt(@camera)
    @scene_panel = panel
    @game_panel = panel
    @scene_panel << U::ContentPaint.new { |canvas, w, h| draw_scene(canvas, w, h) }
    @game_panel << U::ContentPaint.new { |canvas, w, h| draw_game(canvas, w, h) }
    scene_events
    game_events
    sync
  end

  def sync : Nil
    current = @document.preview
    if current.root.dead?
      current = @document.rebuild_preview
    end
    return if @mounted.same?(current)
    cancel
    @view.try &.close
    @mounted.try { |old| old.root.kill! unless old.root.dead? }
    @world.adopt(current.root) unless current.root.world.same?(@world)
    unless current.root[S::Outline3D]?
      current.root << S::Outline3D.new(G::Outline3D.new(Garnet::Color.new(0.26_f32, 0.7_f32, 1_f32, 1_f32)))
    end
    @view = hud(current).try { |node| U::Root.new(node) }
    @mounted = current
  end

  def open(document : D::Document) : Nil
    return if @document.same?(document)
    stop
    @document = document
    sync
  end

  def running? : Bool
    (!@game.nil? && !paused?) || @live_scene
  end

  def advance(delta : Time::Span) : Nil
    dt = delta.total_seconds.to_f32.clamp(0_f32, 0.05_f32)
    @scene_time += dt if @live_scene || (!@game.nil? && !paused?)
    if (!@game.nil? && !paused?) && (playing = game)
      playing.root.world.not_nil!.schedule.advance(dt)
      @play_view.try &.advance(delta)
    end
  end

  def play(registry : D::Registry) : Nil
    stop
    instance = registry.build(@document.to_json)
    Garnet::World.new.adopt(instance.root)
    @game = instance
    @play_view = hud(instance).try { |node| U::Root.new(node) }
    @play_input = U::Router.new(on_error: @on_error)
  end

  def stop : Nil
    @play_input.try &.close
    @play_view.try &.close
    @game.try(&.root.kill!)
    @play_input = nil
    @play_view = nil
    @game = nil
    @paused = false
  end

  def step : Nil
    if schedule = game.try(&.root.world.not_nil!.schedule)
      schedule.advance(schedule.fixed_seconds)
    end
  end

  def frame_selection : Nil
    return unless id = @selection.get
    entity = @document.preview[id]
    matrix = @scene.world_transform_3d(entity)
    @focus = V.new(matrix[0, 3], matrix[1, 3], matrix[2, 3])
  end

  def scene_bounds : L::Rect?
    @presented.try(&.bounds)
  end

  def scroll(x : Float32, y : Float32, delta : Float32) : Nil
    if inside_scene?(x, y)
      @distance = (@distance * ::Math.exp((delta * 0.004_f32).clamp(-2_f32, 2_f32))).clamp(1.6_f32, 120_f32)
    end
  end

  def inside_scene?(x : Float32, y : Float32) : Bool
    rect = scene_bounds
    !!rect && rect.x <= x < rect.x + rect.width && rect.y <= y < rect.y + rect.height
  end

  # Raycasts onto rendered 3D mesh/terrain geometry under local viewport coords,
  # falling back to the horizontal Y = 0 ground plane.
  def surface_point(local_x : Float32, local_y : Float32) : V?
    return unless (view = @presented.try(&.scene))
    project = view.projection
    if hit = project.pick_hit(view.draws, local_x, local_y)
      return hit.point
    end
    project.ray(local_x, local_y).on_plane(V.new, V.new(0_f32, 1_f32, 0_f32))
  end

  def drop_point(x : Float32, y : Float32) : V?
    return unless inside_scene?(x, y) && (inverse = @presented.try(&.window_to_scene))
    lx, ly = inverse.transform(x, y)
    surface_point(lx, ly)
  end

  def cancel : Nil
    @gesture.try &.cancel
    @gesture = nil
    @motion = nil
    @hover_point = nil unless tool.place?
  end

  def close : Nil
    cancel
    stop
    @view.try &.close
  end

  private def panel : Garnet::Entity
    value = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32), background: CLEAR, clip: true, rounded_clip: false))
    value << U::Bounds.new
    value << U::Interactive.new
    value << U::CursorHint.new(:crosshair, :move)
    value
  end

  private def scene_events : Nil
    interaction = scene_panel[U::Interactive].state
    interaction.on(:pointer_down) do |event|
      if point = event.local_position
        guarded { press(point) }
      end
    end
    interaction.on(:pointer_move) do |event|
      if point = event.local_position
        guarded { motion(point) }
      end
    end
    interaction.on(:pointer_up) do |event|
      event.defer do
        guarded { @gesture.try &.commit }
        cancel
      end
    end
    interaction.on(:pointer_cancel) { |_event| cancel }
  end

  private def game_events : Nil
    interaction = game_panel[U::Interactive].state
    interaction.on(:pointer_move) { |event| forward_pointer(event) }
    interaction.on(:pointer_down) do |event|
      forward_pointer(event)
      @play_input.try &.down unless paused?
    end
    interaction.on(:pointer_up) do |event|
      forward_pointer(event)
      @play_input.try &.up unless paused?
    end
    interaction.on(:pointer_cancel) { |_event| @play_input.try &.blur }
  end

  private def forward_pointer(event : U::Event) : Nil
    if !paused? && (point = event.local_position)
      presented = @presented
      position = presented.try { |frame| frame.game.same?(game) ? frame.game_view.try(&.pointer(*point)) : nil }
      @play_input.try &.move(*(position || {-1_f32, -1_f32}))
    end
  end

  private def press(point : Point) : Nil
    cancel
    return unless (view = @presented.try(&.scene)) && view.instance.same?(@document.preview)
    camera = view.projection
    return unless camera.inside?(*point)
    if tool.place?
      if (placer = @on_place) && (pos = surface_point(*point))
        if snap?
          pos = V.new((pos.x * 4_f32).round / 4_f32, pos.y, (pos.z * 4_f32).round / 4_f32)
        end
        placer.call(pos)
      end
      return
    end
    if tool.pan? || tool.orbit?
      @motion = point
      return
    end
    axis = view.handles.keys.find do |index|
      endpoint = view.handles[index]
      (point[0] - endpoint[0]) ** 2 + (point[1] - endpoint[1]) ** 2 <= 13_f32 ** 2
    end
    id = if axis && !tool.select?
           @selection.get
         elsif marker = view.markers.find { |(_, mp)| (point[0] - mp[0]) ** 2 + (point[1] - mp[1]) ** 2 <= 12_f32 ** 2 }
           marker[0]
         else
           camera.pick(view.draws, *point)
         end
    if handler = @on_select
      handler.call(id) unless axis
    else
      @selection.set(id)
    end
    if id && !tool.select? && @document.component_types(id).includes?(E::Transform::TYPE)
      @gesture = E::TransformGesture.new(@document, id, camera, point, tool: tool, axis: axis,
        snap: snap? ? 0.25_f32 : nil)
    end
  end

  private def motion(point : Point) : Nil
    if tool.place?
      if pos = surface_point(*point)
        pos = V.new((pos.x * 4_f32).round / 4_f32, pos.y, (pos.z * 4_f32).round / 4_f32) if snap?
        @hover_point = pos
      else
        @hover_point = nil
      end
      return
    end
    @hover_point = nil
    if gesture = @gesture
      gesture.move(point)
    elsif (previous = @motion) && (camera = projection)
      if tool.orbit? && !planar?
        @yaw -= (point[0] - previous[0]) * 0.009_f32
        @pitch = (@pitch + (point[1] - previous[1]) * 0.009_f32).clamp(-1.45_f32, 1.45_f32)
      else
        a = camera.ray(*previous).on_plane(@focus, camera.forward)
        b = camera.ray(*point).on_plane(@focus, camera.forward)
        @focus += a - b if a && b
      end
      @motion = point
    end
  end

  private def draw_scene(canvas : G::Recorder, w : Float32, h : Float32) : Nil
    return unless w > 1 && h > 1
    settings = planar? ? S::Camera3D.orthographic(@distance * 0.7_f32, near: 0.2_f32, far: 240_f32) : S::Camera3D.perspective(0.83_f32, near: 0.2_f32, far: 240_f32)
    matrix = M.identity.translate(@focus.x, @focus.y, @focus.z)
    matrix = matrix.rotate_y(@yaw).rotate_x(-@pitch) unless planar?
    @camera << settings
    @camera << S::Transform3D.new(matrix.translate(0_f32, 0_f32, @distance))
    target = target_for(w, h)
    instance = @document.preview
    draws = [] of Tuple(String, G::Draw3D)
    rect = Garnet::Math::Rect.new(0_f32, 0_f32, w, h)
    selected = @selection.get.try { |id| @document.preview[id]? }
    active_camera = if preview_camera?
                      (selected && selected[S::Camera3D]? ? selected : nil) ||
                        instance[@camera_id]?.try { |e| e if e[S::Camera3D]? } ||
                        find_camera(instance.root) ||
                        @camera
                    else
                      @camera
                    end
    highlight = selected && !selected[S::Highlight3D]? ? selected : nil
    highlight.try { |entity| entity << S::Highlight3D.new }
    begin
      frame = if custom = @scene_renderer
                custom.call(canvas, instance, active_camera, target, rect, selected, draws, true)
              else
                ids = @document.nodes.to_h { |node| {instance[node.id], node.id} }
                @scene.draw_3d(canvas, instance.root, active_camera, target, rect, SCENE_CLEAR) do |owner, draw|
                  if id = ids[owner]?
                    draws << {id, draw}
                  end
                end
              end
      projection = G::ViewportProjection.new(rect, frame)
    ensure
      highlight.try { |entity| entity.delete(S::Highlight3D) }
    end
    draw_ground_grid(canvas, projection) if show_grid?
    markers = [] of Tuple(String, Point)
    draw_scene_guides(canvas, projection, instance, selected, markers) if show_guides?
    @overlay.try &.call(E::OverlayContext.new(canvas, projection, instance, @selection.get))
    if tool.place? && (hp = @hover_point)
      draw_placement_reticle(canvas, projection, hp)
    end
    if show_ui_bounds? && (view = @view)
      frame = view.layout(w, h)
      canvas.draw(frame.drawing)
      paint_ui_bounds(canvas, frame)
    end
    handles = {} of Int32 => Point
    gizmo(canvas, projection, selected, handles) if selected && !tool.place?
    @painted_scene = SceneView.new(projection, draws, handles, markers, instance)
  end

  private def draw_game(canvas : G::Recorder, w : Float32, h : Float32) : Nil
    return unless w > 1 && h > 1 && (instance = game)
    preview = GameView.fit(w, h, game_resolution)
    camera = instance[@camera_id]?.try { |entity| entity if entity[S::Camera3D]? } ||
             find_camera(instance.root)
    if camera
      size = if resolution = game_resolution
               G::RenderTarget.new(*resolution)
             else
               target_for(preview.width, preview.height)
             end
      if custom = @scene_renderer
        custom.call(canvas, instance, camera, size, preview.rect, nil, [] of Tuple(String, G::Draw3D), false)
      else
        @scene.draw_3d(canvas, instance.root, camera, size, preview.rect, CLEAR)
      end
    end
    @painted_game = preview
    canvas.save do
      canvas.translate(preview.rect.x, preview.rect.y)
      canvas.scale(preview.rect.width / preview.width, preview.rect.height / preview.height)
      canvas.draw(@scene.extract(instance.root)) unless camera
      if view = @play_view
        frame = view.layout(preview.width, preview.height)
        canvas.draw(frame.drawing)
        paint_ui_bounds(canvas, frame) if show_ui_bounds?
        @painted_hud = frame
      end
    end
  end

  private def find_camera(entity : Garnet::Entity) : Garnet::Entity?
    return nil if entity.dead?
    return entity if entity[S::Camera3D]?
    entity.children.each do |child|
      if found = find_camera(child)
        return found
      end
    end
    nil
  end

  private def paint_ui_bounds(canvas : G::Recorder, frame : U::Frame) : Nil
    color = Garnet::Color.new(0.26_f32, 0.8_f32, 1_f32, 0.85_f32)
    stroke = Garnet::Vector::Stroke.new(width: 1_f32)
    frame.accessibility.each do |element|
      rect = element.bounds
      next if rect.width <= 0 || rect.height <= 0
      path = Garnet::Vector::Path.build do |pen|
        pen.move_to(rect.x, rect.y)
        pen.line_to(rect.x + rect.width, rect.y)
        pen.line_to(rect.x + rect.width, rect.y + rect.height)
        pen.line_to(rect.x, rect.y + rect.height)
        pen.close
      end
      canvas.stroke(path, color, stroke)
    end
  end

  private def gizmo(canvas : G::Recorder, view : E::ViewportProjection, entity : Garnet::Entity, handles : Hash(Int32, Point)) : Nil
    return unless entity[S::Transform3D]?
    matrix = @scene.world_transform_3d(entity)
    point = V.new(matrix[0, 3], matrix[1, 3], matrix[2, 3])
    return unless anchor = view.project(point)
    handle_size = @distance * 0.11_f32
    if tool.rotate?
      # Draw projected 3D rotation rings around X, Y, Z axes plus handle markers.
      3.times do |axis|
        ring = project_ring(view, point, handle_size * 0.85_f32, axis, 28)
        if ring.size >= 3
          path = Garnet::Vector::Path.build do |pen|
            pen.move_to(*ring.first)
            ring.each_with_index { |pt, idx| pen.line_to(*pt) if idx > 0 }
            pen.close
          end
          canvas.stroke(path, AXIS[axis], Garnet::Vector::Stroke.new(width: 1.8_f32))
        end
        offset = V.new
        offset[axis] = handle_size
        if endpoint = view.project(point + offset)
          dx, dy = endpoint[0] - anchor[0], endpoint[1] - anchor[1]
          next if dx * dx + dy * dy < 14_f32
          handles[axis] = endpoint
          canvas.fill(Garnet::Vector::Path.circle(endpoint[0], endpoint[1], 4.5_f32), AXIS[axis])
        end
      end
      canvas.fill(Garnet::Vector::Path.circle(anchor[0], anchor[1], 3_f32), Garnet::Color::WHITE)
      return
    end
    3.times do |axis|
      offset = V.new
      offset[axis] = handle_size
      if endpoint = view.project(point + offset)
        dx, dy = endpoint[0] - anchor[0], endpoint[1] - anchor[1]
        len = ::Math.sqrt((dx * dx + dy * dy).to_f64).to_f32
        next if len < 3.8_f32
        handles[axis] = endpoint
        path = Garnet::Vector::Path.build do |pen|
          pen.move_to(*anchor)
          pen.line_to(*endpoint)
        end
        canvas.stroke(path, AXIS[axis], Garnet::Vector::Stroke.new(width: 2.2_f32))
        if tool.scale?
          # Square cube cap for Scale tool
          s = 4.2_f32
          box = Garnet::Vector::Path.build do |pen|
            pen.move_to(endpoint[0] - s, endpoint[1] - s)
            pen.line_to(endpoint[0] + s, endpoint[1] - s)
            pen.line_to(endpoint[0] + s, endpoint[1] + s)
            pen.line_to(endpoint[0] - s, endpoint[1] + s)
            pen.close
          end
          canvas.fill(box, AXIS[axis])
        else
          # Crisp directional arrowhead for Move/Select
          ux, uy = dx / len, dy / len
          px, py = -uy, ux
          tip = {endpoint[0] + ux * 5_f32, endpoint[1] + uy * 5_f32}
          left = {endpoint[0] - ux * 4_f32 + px * 3.8_f32, endpoint[1] - uy * 4_f32 + py * 3.8_f32}
          right = {endpoint[0] - ux * 4_f32 - px * 3.8_f32, endpoint[1] - uy * 4_f32 - py * 3.8_f32}
          arrow = Garnet::Vector::Path.build do |pen|
            pen.move_to(*tip)
            pen.line_to(*left)
            pen.line_to(*right)
            pen.close
          end
          canvas.fill(arrow, AXIS[axis])
        end
      end
    end
    canvas.fill(Garnet::Vector::Path.circle(anchor[0], anchor[1], 3.5_f32), Garnet::Color::WHITE)
  end

  private def project_ring(view : E::ViewportProjection, center : V, radius : Float32, axis : Int32, segments : Int32) : Array(Point)
    pts = [] of Point
    segments.times do |i|
      a = (2.0 * ::Math::PI * i / segments).to_f32
      ca, sa = ::Math.cos(a).to_f32 * radius, ::Math.sin(a).to_f32 * radius
      offset = case axis
               when 0 then V.new(0_f32, ca, sa)
               when 1 then V.new(ca, 0_f32, sa)
               else        V.new(ca, sa, 0_f32)
               end
      if pt = view.project(center + offset)
        pts << pt
      end
    end
    pts
  end

  private def draw_ground_grid(canvas : G::Recorder, view : E::ViewportProjection) : Nil
    color = Garnet::Color.new(0.45_f32, 0.52_f32, 0.62_f32, 0.22_f32)
    stroke = Garnet::Vector::Stroke.new(width: 1_f32)
    span = 24
    (-span..span).step(2) do |i|
      f = i.to_f32
      draw_segment(canvas, view, V.new(f, 0_f32, -span.to_f32), V.new(f, 0_f32, span.to_f32), color, stroke)
      draw_segment(canvas, view, V.new(-span.to_f32, 0_f32, f), V.new(span.to_f32, 0_f32, f), color, stroke)
    end
  end

  private def draw_scene_guides(canvas : G::Recorder, view : E::ViewportProjection, instance : D::Instance,
                                selected : Garnet::Entity?, markers : Array(Tuple(String, Point))) : Nil
    @document.nodes.each do |node|
      entity = instance[node.id]?
      next unless entity && !entity.dead? && entity[S::Transform3D]?
      pos = @scene.world_position_3d(entity)
      is_sel = entity.same?(selected)
      if light_comp = entity[S::Light3D]?
        if pt = view.project(pos)
          markers << {node.id, pt}
          col = is_sel ? Garnet::Color.new(1.0_f32, 0.90_f32, 0.35_f32, 1.0_f32) : Garnet::Color.new(1.0_f32, 0.78_f32, 0.30_f32, 0.92_f32)
          diamond = Garnet::Vector::Path.build do |pen|
            pen.move_to(pt[0], pt[1] - 7_f32)
            pen.line_to(pt[0] + 7_f32, pt[1])
            pen.line_to(pt[0], pt[1] + 7_f32)
            pen.line_to(pt[0] - 7_f32, pt[1])
            pen.close
          end
          canvas.fill(diamond, Garnet::Color.new(col.red, col.green, col.blue, 0.35_f32))
          canvas.stroke(diamond, col, Garnet::Vector::Stroke.new(width: is_sel ? 2.2_f32 : 1.4_f32))
          if is_sel && light_comp.light.range > 0
            draw_ring_3d(canvas, view, pos, light_comp.light.range, 1, Garnet::Color.new(1.0_f32, 0.82_f32, 0.35_f32, 0.55_f32), 1.4_f32)
          end
        end
      elsif entity[S::Camera3D]?
        if pt = view.project(pos)
          markers << {node.id, pt}
          col = is_sel ? Garnet::Color.new(0.40_f32, 0.92_f32, 1.0_f32, 1.0_f32) : Garnet::Color.new(0.32_f32, 0.76_f32, 0.96_f32, 0.85_f32)
          canvas.stroke(Garnet::Vector::Path.circle(pt[0], pt[1], 6_f32), col, Garnet::Vector::Stroke.new(width: 1.6_f32))
          wm = @scene.world_transform_3d(entity)
          fwd = V.new(-wm[0, 2], -wm[1, 2], -wm[2, 2]).normalized? || V.new(0_f32, 0_f32, -1_f32)
          draw_segment(canvas, view, pos, pos + fwd * 2.2_f32, col, Garnet::Vector::Stroke.new(width: 1.5_f32))
        end
      elsif zone = entity[D::TriggerZone]?
        col = if !zone.enabled?
                Garnet::Color.new(0.55_f32, 0.58_f32, 0.62_f32, 0.65_f32)
              elsif is_sel
                Garnet::Color.new(0.98_f32, 0.76_f32, 0.30_f32, 0.98_f32)
              else
                Garnet::Color.new(0.24_f32, 0.88_f32, 0.62_f32, 0.82_f32)
              end
        w_line = is_sel ? 2.2_f32 : 1.4_f32
        case zone.shape
        in .cylinder?
          draw_ring_3d(canvas, view, pos, zone.radius, 1, col, w_line)
          draw_ring_3d(canvas, view, pos + V.new(0_f32, zone.size.y * 0.5_f32, 0_f32), zone.radius, 1,
            Garnet::Color.new(col.red, col.green, col.blue, col.alpha * 0.55_f32), 1.0_f32)
        in .sphere?
          draw_ring_3d(canvas, view, pos, zone.radius, 1, col, w_line)
          draw_ring_3d(canvas, view, pos, zone.radius, 0, Garnet::Color.new(col.red, col.green, col.blue, col.alpha * 0.55_f32), 1.0_f32)
        in .box?
          hx, hy, hz = zone.size.x * 0.5_f32, zone.size.y * 0.5_f32, zone.size.z * 0.5_f32
          stroke = Garnet::Vector::Stroke.new(width: w_line)
          corners = [
            V.new(-hx, -hy, -hz), V.new(hx, -hy, -hz), V.new(hx, -hy, hz), V.new(-hx, -hy, hz),
            V.new(-hx, hy, -hz), V.new(hx, hy, -hz), V.new(hx, hy, hz), V.new(-hx, hy, hz),
          ].map { |c| pos + c }
          { {0, 1}, {1, 2}, {2, 3}, {3, 0}, {4, 5}, {5, 6}, {6, 7}, {7, 4}, {0, 4}, {1, 5}, {2, 6}, {3, 7} }.each do |(a, b)|
            draw_segment(canvas, view, corners[a], corners[b], col, stroke)
          end
        end
        if pt = view.project(pos + V.new(0_f32, 0.35_f32, 0_f32))
          markers << {node.id, pt}
          canvas.fill(Garnet::Vector::Path.circle(pt[0], pt[1], 5_f32), col)
          canvas.stroke(Garnet::Vector::Path.circle(pt[0], pt[1], 7.5_f32), col, Garnet::Vector::Stroke.new(width: 1.2_f32))
        end
      end
    end
  end

  private def draw_placement_reticle(canvas : G::Recorder, view : E::ViewportProjection, pos : V) : Nil
    col = Garnet::Color.new(0.28_f32, 0.94_f32, 0.78_f32, 0.95_f32)
    draw_ring_3d(canvas, view, pos + V.new(0_f32, 0.05_f32, 0_f32), 0.75_f32, 1, col, 2.0_f32)
    draw_segment(canvas, view, pos, pos + V.new(0_f32, 1.4_f32, 0_f32), col, Garnet::Vector::Stroke.new(width: 1.8_f32))
    if pt = view.project(pos)
      canvas.fill(Garnet::Vector::Path.circle(pt[0], pt[1], 3.5_f32), Garnet::Color::WHITE)
    end
  end

  private def draw_ring_3d(canvas : G::Recorder, view : E::ViewportProjection, center : V, radius : Float32,
                           axis : Int32, color : Garnet::Color, width : Float32) : Nil
    pts = project_ring(view, center, radius, axis, 24)
    return if pts.size < 3
    path = Garnet::Vector::Path.build do |pen|
      pen.move_to(*pts.first)
      pts.each_with_index { |pt, idx| pen.line_to(*pt) if idx > 0 }
      pen.close
    end
    canvas.stroke(path, color, Garnet::Vector::Stroke.new(width: width))
  end

  private def draw_segment(canvas : G::Recorder, view : E::ViewportProjection, a : V, b : V,
                           color : Garnet::Color, stroke : Garnet::Vector::Stroke) : Nil
    pa = view.project(a)
    pb = view.project(b)
    return unless pa && pb
    path = Garnet::Vector::Path.build do |pen|
      pen.move_to(*pa)
      pen.line_to(*pb)
    end
    canvas.stroke(path, color, stroke)
  end

  private def target_for(width : Float32, height : Float32) : G::RenderTarget
    G::RenderTarget.new((width * pixel_scale[0]).round.to_i.clamp(1, 4096),
      (height * pixel_scale[1]).round.to_i.clamp(1, 4096))
  end

  private def hud(instance : D::Instance) : Garnet::Entity?
    node = instance[@hud_id]?
    node if node && node[U::Style]?
  end

  private def guarded(&) : Nil
    yield
  rescue error : D::Error | ArgumentError | KeyError | IO::Error
    cancel
    @on_error.call(error)
  end
end
