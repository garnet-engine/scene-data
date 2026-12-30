require "garnet-input/plugin"
require "./viewport"
require "./shader_inspection"
require "./gizmos"
require "./gizmos_2d"
require "../triggers"
require "./world_panels"

# The workspace's node selection: the ids selected and the current one
# (the inspector's subject). `#revision` increments whenever either changes,
# so views can skip unchanged frames.
class Garnet::Editor::NodeSelection
  getter ids = [] of String
  getter current : String? = nil
  getter revision = 0_u64

  def ids=(ids : Array(String)) : Nil
    return if ids == @ids
    @ids = ids.dup
    @revision &+= 1
  end

  def current=(id : String?) : Nil
    return if id == @current
    @current = id
    @revision &+= 1
  end
end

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

  property shader_legend : ShaderInspection::Legend?
  getter scene_panel : Garnet::Entity, game_panel : Garnet::Entity
  # The scene a source scene is edited in the context of: its preview and
  # the node placing the source (see `#backdrop`).
  record Backdrop, instance : D::Instance, placement : String

  record SceneView, projection : G::ViewportProjection, draws : Array(Tuple(String, G::Draw3D)),
    handles : Array(E::GizmoHandle), markers : Array(Tuple(String, Point)), instance : D::Instance,
    shapes : Array(Tuple(String, Array(Point))) = [] of Tuple(String, Array(Point)),
    shader_inspection : ShaderInspection? = nil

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

  alias PanelDraws = Array(Tuple(Garnet::Entity, G::Draw3D))
  record PanelView, projection : G::ViewportProjection, draws : PanelDraws

  @scene_panels = E::WorldPanels.new
  getter game_panels = E::WorldPanels.new
  @panel_input = U::WorldUI3D::PointerRouter.new
  @panel_pressed = false
  @painted_panels : PanelView?
  @collecting : PanelDraws?

  record Presentation, frame : U::Frame, scene : SceneView?, bounds : L::Rect?, window_to_scene : M?,
    hud : U::Frame?, game : D::Instance?, game_view : GameView?, panels : PanelView? = nil

  @painted_scene : SceneView?
  @painted_hud : U::Frame?
  @painted_game : GameView?
  @presented : Presentation?

  # What the Scene view drew last: its projection, the pickable draws of
  # the edited scene's nodes and the gizmo handles.
  def scene_view : SceneView?
    @presented.try(&.scene)
  end

  def projection : G::ViewportProjection?
    @presented.try(&.scene).try(&.projection)
  end

  def prepare(& : -> U::Frame) : Presentation
    @painted_scene = nil
    @painted_hud = nil
    @painted_game = nil
    @painted_panels = nil
    frame = yield
    bounds = scene_panel[U::Bounds].rect
    inverse = @scene.world_transform(scene_panel).inverse_affine_2d? if bounds
    Presentation.new(frame, @painted_scene, bounds, inverse, @painted_hud, game, @painted_game, @painted_panels)
  end

  def present(view : Presentation) : Nil
    @presented = view
    if view.game.same?(game) && (hud = view.hud)
      @play_input.try &.present(hud)
    end
  end

  getter game : D::Instance?
  property tool = E::TransformTool::Move
  # The transform gizmo's axes and pivot.
  property space = E::TransformSpace::World
  property pivot = E::PivotMode::Pivot
  # Snap steps per tool; the editor saves them with its layout.
  property snap_settings = E::SnapSettings.new
  # Contributed gizmos, read every frame (see `Editor::Contributions#gizmo`).
  property gizmos : Proc(Array(E::Gizmo))?
  property? planar = false
  # Shows the scene as 2D: nodes with a `garnet.transform2d`, drawn flat
  # through an editor camera with pan and zoom (see `#set_camera_2d`).
  property? view2d = false
  # Selects every node a box drag in the 2D view touches.
  property on_select_many : Proc(Array(String), Nil)?
  # The nodes the scene view leaves out (editor-only hiding; see
  # `Editor::SceneVisibility`), read each frame.
  property hidden : Proc(Set(String))?
  # The nodes the scene view doesn't pick or drag (editor-only locking).
  property locked : Proc(Set(String))?
  getter? paused = false
  # Devices apply focus events on their next tick. Track the queued state so
  # focus can leave and return even between two ticks of the Preview world.
  @game_input_focused = false

  def paused=(value : Bool) : Bool
    return @paused if @paused == value
    @paused = value
    sync_game_input(!value)
    @paused
  end

  property? show_ui_bounds = false
  property? show_guides = true
  property? show_grid = false
  property? live_scene = false
  property? preview_camera = false
  # What the 3D scene view shows: the lit image or a renderer debug view
  # (wireframe, albedo, normals, depth, overdraw, shadow cascades). The game
  # view always renders lit.
  property debug_view : G::DebugView3D = G::DebugView3D::Lit
  # Draws contributed overlays over the scene view (see `Editor::Overlay`).
  property overlay : Proc(E::OverlayContext, Nil)?
  property game_resolution : Tuple(Int32, Int32)?
  property pixel_scale = {1_f32, 1_f32}
  property scene_renderer : SceneRenderer?
  # A scene drawn dimmed around the one being edited, lined up so the
  # edited scene sits where *placement* places it (see
  # `Workspace#edit_in_context`). The placement itself is left out.
  property backdrop : Backdrop?
  property on_place : Proc(V, Nil)?
  property on_play_world : Proc(Garnet::World, D::Instance, Nil)?
  property on_stop_world : Proc(Nil)?
  property on_world_exit : Proc(Nil)?
  getter scene_time : Float32 = 0_f32
  @scene = Garnet::Scene.new
  @camera = Garnet::Entity.new
  # Views the backdrop from where `@camera` stands relative to the edited scene.
  @backdrop_camera = Garnet::Entity.new
  @view : U::Root?
  @play_view : U::Root?
  @play_input : U::Router?
  @game_pointer_inside = false
  @pressed_game_buttons = Set(Garnet::Input::MouseButton).new
  @mounted : D::Instance?
  @drag : E::GizmoDrag?
  @failed_gizmos = Set(String).new
  @motion : Point?
  @cam_drag : Tuple(Point, Bool)?
  @hover_point : V?
  @center2d = {0_f32, 0_f32}
  @zoom2d = 32_f32
  @marquee : Tuple(Point, Point)?
  # Whether the box being dragged adds to the selection.
  @marquee_adds = false
  @shapes2d = {} of String => Array(Tuple(Float32, Float32))
  @focus = V.new(0_f32, 0.65_f32, 0_f32)
  @yaw = 0.48_f32
  @pitch = 0.51_f32
  @distance = 11_f32
  @highlighted_entity : Garnet::Entity? = nil
  @highlighted_owned = false

  # Fingerprint of viewport camera/view state for idle skip detection.
  def camera_state_hash : UInt64
    {@focus.x, @focus.y, @focus.z, @yaw, @pitch, @distance, @center2d, @zoom2d, @hover_point, !@marquee.nil?, !@drag.nil?}.hash
  end

  # Whether snapping is on (see `#snap_settings`).
  def snap? : Bool
    snap_settings.enabled?
  end

  def snap=(value : Bool) : Bool
    snap_settings.enabled = value
  end

  # The 2D view's world center and zoom (pixels per world unit).
  getter center2d, zoom2d

  def set_camera_2d(x : Float32, y : Float32, zoom : Float32) : Nil
    raise ArgumentError.new("2D camera must be finite with a positive zoom") unless x.finite? && y.finite? && zoom.finite? && zoom > 0
    @center2d = {x, y}
    @zoom2d = zoom.clamp(ZOOM_2D_MIN, ZOOM_2D_MAX)
  end

  ZOOM_2D_MIN = 0.05_f32
  ZOOM_2D_MAX = 4000_f32

  def camera_dragging? : Bool
    !@cam_drag.nil?
  end

  def interacting? : Bool
    !@drag.nil? || !@motion.nil? || !@cam_drag.nil?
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
    if view2d?
      pan_2d(camera, previous, current)
    elsif pan || planar?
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

  def initialize(@document : D::Document, @selection : NodeSelection, @world : Garnet::World,
                 @on_error : Proc(Exception, Nil), @on_select : Proc(String?, Nil)? = nil, *,
                 @camera_id = "camera", @hud_id = "hud")
    @world.adopt(@camera)
    @world.adopt(@backdrop_camera)
    @scene_panel = panel
    @game_panel = panel
    @scene_panel << U::ContentPaint.new { |canvas, w, h| draw_scene(canvas, w, h) }
    @game_panel << U::ContentPaint.new { |canvas, w, h| draw_game(canvas, w, h) }
    scene_events
    game_events
    sync
  end

  def sync_world_panels(context : E::Context) : Nil
    @mounted.try { |instance| @scene_panels.sync(context, instance) }
    game.try { |instance| @game_panels.sync(context, instance) }
  end

  def sync : Nil
    current = @document.preview
    if current.root.dead?
      current = @document.rebuild_preview
    end
    return if @mounted.same?(current)
    @scene_panels.close
    sync_highlight(nil)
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
    if @live_scene && !@game
      @world.resource?(Garnet::Scene::MaterialLibrary2D).try(&.advance(dt))
    end
    if (!@game.nil? && !paused?) && (playing = game)
      world = playing.root.world.not_nil!
      world.schedule.advance(dt)
      @play_view.try &.advance(delta)
      @game_panels.advance(delta)
      if world.exiting?
        @on_world_exit.try &.call
      end
    end
  end

  def play(registry : D::Registry) : Nil
    stop
    instance = registry.build(@document.to_json)
    world = Garnet::World.new
    # Plugins may create an empty registry if the project one is missing.
    # Streamed scene assets must resolve against the registry that built this instance.
    world.add_resource(registry)
    world.adopt(instance.root)
    world.require_plugin(Garnet::Input::Plugin)
    world.require_plugin(Garnet::Scene::CameraFollow3DPlugin)
    @on_play_world.try &.call(world, instance)
    # Preview normally drives the schedule without installing the scene
    # renderer. Use scaled simulation time for both play and single-step.
    unless world.plugin?(Garnet::Scene::Plugin)
      world.schedule.add(:post_update, name: "preview.canvas_materials") do |w, seconds|
        w.resource?(Garnet::Scene::MaterialLibrary2D).try(&.advance(seconds))
      end
    end
    @game = instance
    @game_input_focused = true
    @play_view = hud(instance).try { |node| U::Root.new(node) }
    @play_input = U::Router.new(on_error: @on_error)
    @game_pointer_inside = false
    @pressed_game_buttons.clear
  end

  def stop : Nil
    @on_stop_world.try &.call
    blur_game_input
    @game_panels.close
    @play_input.try &.close
    @play_view.try &.close
    @game.try(&.root.kill!)
    @play_input = nil
    @play_view = nil
    @game = nil
    @paused = false
    @game_pointer_inside = false
    @pressed_game_buttons.clear
  end

  # The `Garnet::Input::Devices` resource of the running Preview world, if any.
  def game_input_devices : Garnet::Input::Devices?
    @game.try(&.root.world).try(&.resource?(Garnet::Input::Devices))
  end

  # Forwards a keyboard transition directly into the running Preview world
  # (and its HUD router when a HUD control holds key focus).
  def forward_key(key : Garnet::Input::Key, transition : Garnet::Input::Transition,
                  modifiers : Garnet::Input::Modifiers = Garnet::Input::Modifiers::None) : Nil
    return if paused? || @game.nil?
    if (router = @play_input) && router.key_focused?
      router.modifiers = modifiers
      return if !transition.release? && router.key(U::KeyStroke.new(key, transition, modifiers))
      router.key(U::KeyStroke.new(key, transition, modifiers)) if transition.release?
    end
    game_input_devices.try &.key(key, transition, modifiers)
  end

  # Forwards typed printable text into the running Preview world (and its HUD
  # router when a HUD text field is focused).
  def forward_text(character : Char) : Nil
    return if paused? || @game.nil?
    if (router = @play_input) && router.editing_text?
      begin
        router.text_input(character.to_s)
        return
      rescue U::TextInputError
        return
      end
    end
    game_input_devices.try &.text(character)
  end

  # Sync before dispatching input, including the first key after a text
  # field or dialog gives focus back to Preview.
  def sync_game_input(active : Bool) : Nil
    return unless @game
    active = false if paused?
    return if active == @game_input_focused
    if active
      game_input_devices.try &.focus(true)
      @game_input_focused = true
    else
      blur_game_input
    end
  end

  # Releases any held keys or mouse buttons in the Preview world (called when
  # pausing, stopping, leaving the Game dock, or losing window focus).
  def blur_game_input : Nil
    @game_input_focused = false
    @panel_input.blur
    @panel_pressed = false
    @play_input.try &.blur
    if devices = game_input_devices
      @pressed_game_buttons.each do |btn|
        devices.mouse_button(btn, Garnet::Input::Transition::Release)
      end
      devices.mouse_leave if @game_pointer_inside
      devices.focus(false)
    end
    @pressed_game_buttons.clear
    @game_pointer_inside = false
  end

  def step : Nil
    if schedule = game.try(&.root.world.not_nil!.schedule)
      schedule.advance(schedule.fixed_seconds)
    end
  end

  # Centers the view on the selection and fits it in: the world bounds of
  # every selected node and its children (their origins when nothing is
  # drawn).
  def frame_selection : Nil
    ids = framed_ids
    return if ids.empty?
    if view2d?
      xs = [] of Float32
      ys = [] of Float32
      ids.each do |id|
        if polygon = @shapes2d[id]?
          polygon.each { |(x, y)| xs << x; ys << y }
        elsif (entity = @document.preview[id]?) && entity[S::Transform]?
          matrix = @scene.world_transform(entity)
          xs << matrix[0, 3]
          ys << matrix[1, 3]
        end
      end
      return if xs.empty?
      @center2d = {(xs.min + xs.max) / 2, (ys.min + ys.max) / 2}
      if (bounds = scene_bounds) && (span = {xs.max - xs.min, ys.max - ys.min}.max) > 0
        @zoom2d = ({bounds.width, bounds.height}.min * 0.7_f32 / span).clamp(2_f32, 400_f32)
      end
      return
    end
    low, high = selection_bounds(ids) || return
    @focus = (low + high) * 0.5_f32
    radius = {(high - low).length * 0.5_f32, 0.5_f32}.max
    {% if Garnet::SceneData.has_constant?(:SpatialAudio) %}
      if ids.size == 1 && (entity = @document.preview[ids.first]?) && (source = entity[Garnet::Audio::Scene::LoopSource]?)
        return frame_audio_region(@scene.world_position_3d(entity), {radius, source.range.to_f32}.max)
      end
    {% end %}
    # Fits a sphere around the bounds in the 0.83 radian field of view.
    @distance = (radius / ::Math.sin(0.83 / 2).to_f32 * 1.1_f32).clamp(1.6_f32, 120_f32)
  end

  # Fit the audible region even for a source without a mesh.
  def frame_audio_region(center : V, radius : Float32) : Nil
    @focus = center
    aspect = 1_f32
    if (bounds = scene_bounds) && bounds.width > 0 && bounds.height > 0
      aspect = {bounds.width / bounds.height, 1_f32}.min
    end
    scale = planar? ? 0.35_f32 : ::Math.sin(0.83 / 2).to_f32
    @distance = (radius * 1.12_f32 / (scale * aspect)).clamp(1.6_f32, 120_f32)
  end

  # The selected nodes and everything under them.
  private def framed_ids : Set(String)
    selected = @selection.ids.to_set
    @selection.current.try { |id| selected << id }
    return selected if selected.empty?
    framed = Set(String).new
    @document.nodes.each do |node|
      framed << node.id if selected.includes?(node.id) || node.parent.try(&.in?(framed))
    end
    framed
  end

  # The world bounds of *ids*' drawn meshes, or of their origins.
  private def selection_bounds(ids : Set(String)) : Tuple(V, V)?
    low = V.new(Float32::INFINITY, Float32::INFINITY, Float32::INFINITY)
    high = V.new(-Float32::INFINITY, -Float32::INFINITY, -Float32::INFINITY)
    found = false
    widen = ->(point : V) do
      found = true
      low = V.new({low.x, point.x}.min, {low.y, point.y}.min, {low.z, point.z}.min)
      high = V.new({high.x, point.x}.max, {high.y, point.y}.max, {high.z, point.z}.max)
      nil
    end
    @presented.try(&.scene).try &.draws.each do |(owner, draw)|
      each_corner(draw) { |corner| widen.call(corner) } if ids.includes?(owner)
    end
    unless found
      ids.each do |id|
        entity = @document.preview[id]? || next
        widen.call(@scene.world_position_3d(entity)) if entity[S::Transform3D]?
      end
    end
    found ? {low, high} : nil
  end

  # The gizmo and handle under the pointer, if any (see `GizmoContext#hovered`).
  getter hover_handle : Tuple(String, String)?

  # How far the 3D editor camera is from its focus.
  def camera_distance : Float32
    @distance
  end

  def scene_bounds : L::Rect?
    @presented.try(&.bounds)
  end

  def scroll(x : Float32, y : Float32, delta : Float32) : Nil
    if !paused? && !@game.nil? && inside_game?(x, y)
      game_input_devices.try &.scroll(0_f32, delta)
    elsif inside_scene?(x, y) && view2d?
      zoom_2d(x, y, delta)
    elsif inside_scene?(x, y)
      @distance = (@distance * ::Math.exp((delta * 0.004_f32).clamp(-2_f32, 2_f32))).clamp(1.6_f32, 120_f32)
    end
  end

  def inside_game?(x : Float32, y : Float32) : Bool
    rect = @game_panel[U::Bounds]?.try(&.rect)
    !!rect && rect.x <= x < rect.x + rect.width && rect.y <= y < rect.y + rect.height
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

  # Use the presented frame and the same locked-node rules as scene picking.
  def material_target(x : Float32, y : Float32) : String?
    return unless inside_scene?(x, y)
    frame = @presented || return
    view = frame.scene
    return unless view && view.instance.same?(@document.preview)
    inverse = frame.window_to_scene || return
    point = inverse.transform(x, y)
    locked = locked_ids
    if view2d?
      return view.shapes.reverse_each.find do |(owner, polygon)|
        !locked.includes?(owner) && view.instance[owner]?.try(&.[G::Components::Sprite]?) && inside_polygon?(polygon, point)
      end.try(&.[0])
    end
    view.projection.pick(view.draws.reject { |(owner, _)| locked.includes?(owner) }, *point)
  end

  def drop_point(x : Float32, y : Float32) : V?
    return unless inside_scene?(x, y) && (inverse = @presented.try(&.window_to_scene))
    lx, ly = inverse.transform(x, y)
    surface_point(lx, ly)
  end

  def cancel : Nil
    @drag.try &.cancel
    @drag = nil
    @marquee = nil
    @motion = nil
    @hover_point = nil unless tool.place?
  end

  def close : Nil
    sync_highlight(nil)
    cancel
    stop
    @scene_panels.close
    @view.try &.close
  end

  # Keeps `Highlight3D` attached persistently to *selected* rather than adding
  # and removing it every frame (which would bump `World#structure_revision`
  # twice per frame and invalidate `SceneCacheKey` whenever anything is selected).
  private def sync_highlight(selected : Garnet::Entity?) : Nil
    target = selected && !selected.dead? ? selected : nil
    return if target.same?(@highlighted_entity)
    if (previous = @highlighted_entity) && @highlighted_owned && !previous.dead?
      previous.delete(S::Highlight3D)
    end
    if target
      if target[S::Highlight3D]?
        @highlighted_owned = false
      else
        target << S::Highlight3D.new
        @highlighted_owned = true
      end
      @highlighted_entity = target
    else
      @highlighted_entity = nil
      @highlighted_owned = false
    end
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
        guarded { press(point, event.shift?, event.primary?) }
      end
    end
    interaction.on(:pointer_move) do |event|
      if point = event.local_position
        guarded { motion(point) }
      end
    end
    interaction.on(:pointer_up) do |event|
      event.defer do
        guarded { finish_marquee }
        guarded { @drag.try &.commit }
        cancel
      end
    end
    interaction.on(:pointer_cancel) { |_event| cancel }
    camera_events(interaction)
  end

  # Right-drag orbits (pans in 2D and planar views), and middle-drag or
  # Shift+right-drag pans, from the UI's pointer events.
  private def camera_events(interaction : U::Interaction) : Nil
    {Garnet::Input::MouseButton::Right, Garnet::Input::MouseButton::Middle}.each do |button|
      interaction.on(:pointer_down, button: button) do |event|
        # A right-drag steers the camera instead of opening a context menu.
        event.prevent_default
        begin_camera_drag(event.x, event.y, pan: event.button.middle? || event.shift?)
      end
      interaction.on(:pointer_move, button: button) { |event| drag_camera(event.x, event.y) }
      interaction.on(:pointer_up, button: button) { |_event| end_camera_drag }
      interaction.on(:pointer_cancel, button: button) { |_event| end_camera_drag }
    end
  end

  private def game_events : Nil
    interaction = game_panel[U::Interactive].state
    interaction.on(:pointer_move, button: nil) { |event| forward_game_pointer_move(event) }
    interaction.on(:pointer_down, button: nil) { |event| forward_game_pointer_button(event, Garnet::Input::Transition::Press) }
    interaction.on(:pointer_up, button: nil) { |event| forward_game_pointer_button(event, Garnet::Input::Transition::Release) }
    interaction.on(:hover_leave, button: nil) { |_event| leave_game_pointer }
    interaction.on(:pointer_cancel, button: nil) { |_event| cancel_game_pointer }
    game_panel << U::WheelHandler.event do |wheel|
      next {0_f32, 0_f32} if paused? || @game.nil?
      bounds = game_panel[U::Bounds]?.try(&.rect)
      next {0_f32, 0_f32} unless bounds
      pos = virtual_game_pointer_local(wheel.x - bounds.x, wheel.y - bounds.y)
      next {0_f32, 0_f32} unless pos
      @play_input.try &.wheel(pos[0], pos[1], wheel.delta_y, wheel.delta_x)
      game_input_devices.try &.scroll(-wheel.delta_x / 36_f32, -wheel.delta_y / 36_f32)
      {wheel.delta_x, wheel.delta_y}
    end
  end

  private def virtual_game_pointer_local(lx : Float32, ly : Float32) : Point?
    view = @presented.try { |frame| frame.game.same?(game) ? frame.game_view : nil } || @painted_game
    view.try &.pointer(lx, ly)
  end

  private def virtual_game_pointer(event : U::Event) : Point?
    point = event.local_position || return
    virtual_game_pointer_local(point[0], point[1])
  end

  private def panel_view(pos : Point) : PanelView?
    view = @presented || return
    return unless view.game.same?(game) && view.panels
    return if @play_input.try(&.modal?) || view.hud.try(&.blocks_world_pointer?(*pos))
    view.panels
  end

  private def panel_button(pos : Point?, press : Bool) : Bool
    if press
      return false unless pos && (view = panel_view(pos))
      return false unless @panel_input.down(view.projection, view.draws, *pos)
      @panel_pressed = true
    elsif @panel_pressed
      @panel_pressed = false
      if pos && (view = panel_view(pos))
        @panel_input.up(view.projection, view.draws, *pos)
      else
        @panel_input.blur
      end
    else
      return false
    end
    true
  end

  private def forward_game_pointer_move(event : U::Event) : Nil
    return if paused? || @game.nil?
    if pos = virtual_game_pointer(event)
      if view = panel_view(pos)
        @panel_input.move(view.projection, view.draws, *pos)
      else
        @panel_input.blur
      end
      @game_pointer_inside = true
      @play_input.try &.move(pos[0], pos[1], event.pointer)
      game_input_devices.try &.mouse_move(pos[0], pos[1], event.pointer)
    else
      @panel_input.blur
      @play_input.try &.move(-1_f32, -1_f32, event.pointer)
      if @game_pointer_inside
        @game_pointer_inside = false
        game_input_devices.try &.mouse_leave
      end
    end
  end

  private def forward_game_pointer_button(event : U::Event, transition : Garnet::Input::Transition) : Nil
    return if paused? || @game.nil?
    pos = virtual_game_pointer(event)
    if event.button.left? && panel_button(pos, transition.press?)
      event.prevent_default
      return
    end
    if transition.press?
      return unless pos
      event.prevent_default if event.button.right?
      @game_pointer_inside = true
      @pressed_game_buttons << event.button
      @play_input.try &.move(pos[0], pos[1], event.pointer)
      @play_input.try &.down(event.pointer, event.button)
      if devices = game_input_devices
        devices.mouse_move(pos[0], pos[1], event.pointer)
        devices.mouse_button(event.button, transition, event.modifiers, event.pointer)
      end
    else
      was_pressed = @pressed_game_buttons.delete(event.button)
      return unless pos || was_pressed
      if pos
        @game_pointer_inside = true
        @play_input.try &.move(pos[0], pos[1], event.pointer)
        game_input_devices.try &.mouse_move(pos[0], pos[1], event.pointer)
      end
      @play_input.try &.up(event.pointer, event.button)
      game_input_devices.try &.mouse_button(event.button, transition, event.modifiers, event.pointer)
    end
  end

  private def leave_game_pointer : Nil
    @panel_input.blur
    @play_input.try &.move(-1_f32, -1_f32)
    if @game_pointer_inside
      @game_pointer_inside = false
      game_input_devices.try &.mouse_leave
    end
  end

  private def cancel_game_pointer : Nil
    @panel_input.blur
    @panel_pressed = false
    @play_input.try &.blur
    if devices = game_input_devices
      @pressed_game_buttons.each do |btn|
        devices.mouse_button(btn, Garnet::Input::Transition::Release)
      end
      devices.mouse_leave if @game_pointer_inside
    end
    @pressed_game_buttons.clear
    @game_pointer_inside = false
  end

  # A press in the scene view. Shift adds the node under the pointer to the
  # selection and the platform's primary modifier toggles it; either way no
  # drag starts. A plain press on a selected node keeps the selection, so
  # dragging it moves them all. A press on empty space starts a box
  # selection.
  private def press(point : Point, adding : Bool = false, toggle : Bool = false) : Nil
    cancel
    return unless (view = @presented.try(&.scene)) && view.instance.same?(@document.preview)
    camera = view.projection
    return unless camera.inside?(*point)
    if tool.place?
      if (placer = @on_place) && (pos = surface_point(*point))
        placer.call(snap_ground(pos))
      end
      return
    end
    if tool.pan? || tool.orbit?
      @motion = point
      return
    end
    if !(adding || toggle) && (handle = handle_at(view, point))
      start_drag(view, handle.gizmo, handle.id, point)
      return
    end
    id = view2d? ? pick_2d(view, point) : pick_3d(view, point)
    if id.nil?
      choose(nil) unless adding || toggle
      @marquee = {point, point}
      @marquee_adds = adding || toggle
      return
    end
    return unless choose(id, adding, toggle)
    # A press on the node itself drags it without an axis.
    gizmo, type = view2d? ? {E::Transform2DGizmo::ID, E::Transform2D.scene_binding.schema.id} : {E::TransformGizmo::ID, E::Transform::TYPE}
    start_drag(view, gizmo, "free", point) if !tool.select? && @document.component_types(id).includes?(type)
  end

  # The unlocked node under *point* in the 3D view: a guide marker (such as
  # a camera's), else the nearest drawn mesh.
  private def pick_3d(view : SceneView, point : Point) : String?
    locked = locked_ids
    if marker = view.markers.find { |(owner, mp)| !locked.includes?(owner) && (point[0] - mp[0]) ** 2 + (point[1] - mp[1]) ** 2 <= 12_f32 ** 2 }
      return marker[0]
    end
    view.projection.pick(locked.empty? ? view.draws : view.draws.reject { |(owner, _)| locked.includes?(owner) }, *point)
  end

  # The topmost unlocked node under *point* in the 2D view. Cameras are
  # picked by their marker, not anywhere inside their frame.
  private def pick_2d(view : SceneView, point : Point) : String?
    cameras = view.markers.map(&.[0])
    locked = locked_ids
    view.markers.find { |(owner, mp)| !locked.includes?(owner) && (point[0] - mp[0]) ** 2 + (point[1] - mp[1]) ** 2 <= 12_f32 ** 2 }.try(&.[0]) ||
      view.shapes.reverse_each.find { |(owner, polygon)| !locked.includes?(owner) && !cameras.includes?(owner) && inside_polygon?(polygon, point) }.try(&.[0])
  end

  # Updates the selection for a press on *id* and returns whether a drag
  # of it may start (not after a modifier click).
  private def choose(id : String?, adding : Bool = false, toggle : Bool = false) : Bool
    ids = @selection.ids
    if adding || toggle
      return false unless id
      select_many(toggle && ids.includes?(id) ? ids - [id] : (ids - [id]) << id)
      return false
    end
    if id && ids.size > 1 && ids.includes?(id)
      # The pressed node becomes the current one, leading the drag.
      select_many((ids - [id]) << id)
    elsif handler = @on_select
      handler.call(id)
    else
      @selection.ids = id ? [id] : [] of String
      @selection.current = id
    end
    true
  end

  private def select_many(ids : Array(String)) : Nil
    if many = @on_select_many
      many.call(ids)
    else
      @selection.ids = ids
      @selection.current = ids.last?
    end
  end

  # Selects the nodes whose shapes (2D) or projected bounds (3D) touch the
  # box being dragged, adding to the selection when the press had Shift or
  # the primary modifier.
  private def finish_marquee : Nil
    marquee = @marquee || return
    @marquee = nil
    view = @presented.try(&.scene) || return
    a, b = marquee
    left, right = {a[0], b[0]}.min, {a[0], b[0]}.max
    top, bottom = {a[1], b[1]}.min, {a[1], b[1]}.max
    return if right - left < 3 && bottom - top < 3
    locked = locked_ids
    ids = screen_boxes(view).compact_map do |id, box|
      next if locked.includes?(id)
      id if box[2] >= left && box[0] <= right && box[3] >= top && box[1] <= bottom
    end
    order = @document.nodes.map(&.id)
    ids.sort_by! { |id| order.index(id) || order.size }
    ids = @selection.ids + (ids - @selection.ids) if @marquee_adds
    select_many(ids)
  end

  # Each pickable node's box on screen as {left, top, right, bottom}: its
  # 2D shape, or the projection of its meshes' world bounds and its guide
  # marker in 3D.
  private def screen_boxes(view : SceneView) : Hash(String, Tuple(Float32, Float32, Float32, Float32))
    boxes = {} of String => Tuple(Float32, Float32, Float32, Float32)
    add = ->(id : String, x : Float32, y : Float32) do
      box = boxes[id]? || {x, y, x, y}
      boxes[id] = { {box[0], x}.min, {box[1], y}.min, {box[2], x}.max, {box[3], y}.max }
      nil
    end
    view.shapes.each { |(id, polygon)| polygon.each { |(x, y)| add.call(id, x, y) } }
    view.markers.each { |(id, point)| add.call(id, *point) }
    view.draws.each do |(id, draw)|
      each_corner(draw) { |corner| view.projection.project(corner).try { |point| add.call(id, *point) } }
    end
    boxes
  end

  # The eight corners of *draw*'s mesh bounds in world space.
  private def each_corner(draw : G::Draw3D, & : V ->) : Nil
    low, high = draw.mesh.bounds.minimum, draw.mesh.bounds.maximum
    8.times do |index|
      x = index & 1 == 0 ? low.x : high.x
      y = index & 2 == 0 ? low.y : high.y
      z = index & 4 == 0 ? low.z : high.z
      wx, wy, wz, _ = draw.transform.transform(x, y, z)
      yield V.new(wx, wy, wz)
    end
  end

  private def hidden_ids : Set(String)
    @hidden.try(&.call) || Set(String).new
  end

  private def locked_ids : Set(String)
    @locked.try(&.call) || Set(String).new
  end

  # Turns hidden nodes' `Visibility` off for one draw, returning what to
  # put back (see `#show_nodes`). Drawing skips a node without visibility
  # and everything under it.
  private def hide_nodes(instance : D::Instance) : Array(Tuple(Garnet::Entity, S::Visibility?))
    saved = [] of Tuple(Garnet::Entity, S::Visibility?)
    hidden_ids.each do |id|
      entity = instance[id]? || next
      next if entity.dead?
      saved << {entity, entity[S::Visibility]?}
      entity << S::Visibility.new(false)
    end
    saved
  end

  private def show_nodes(saved : Array(Tuple(Garnet::Entity, S::Visibility?))) : Nil
    saved.each do |(entity, visibility)|
      next if entity.dead?
      visibility ? (entity << visibility) : entity.delete(S::Visibility)
    end
  end

  private def pan_2d(camera : G::ViewportProjection, previous : Point, current : Point) : Nil
    a = plane_point_2d(camera, previous)
    b = plane_point_2d(camera, current)
    @center2d = {@center2d[0] + a[0] - b[0], @center2d[1] + a[1] - b[1]} if a && b
  end

  # Zooms the 2D view, keeping the world point under the pointer in place.
  private def zoom_2d(x : Float32, y : Float32, delta : Float32) : Nil
    factor = ::Math.exp(-(delta * 0.004_f32).clamp(-2_f32, 2_f32)).to_f32
    local = scene_local_point(x, y)
    bounds = scene_bounds
    zoom = (@zoom2d * factor).clamp(ZOOM_2D_MIN, ZOOM_2D_MAX)
    if local && bounds
      offset = {local[0] - bounds.width / 2, local[1] - bounds.height / 2}
      world = {@center2d[0] + offset[0] / @zoom2d, @center2d[1] + offset[1] / @zoom2d}
      @center2d = {world[0] - offset[0] / zoom, world[1] - offset[1] / zoom}
    end
    @zoom2d = zoom
  end

  private def plane_point_2d(camera : G::ViewportProjection, point : Point) : Point?
    camera.ray(*point).on_plane(V.new, V.new(0_f32, 0_f32, 1_f32)).try { |hit| {hit.x, hit.y} }
  end

  # Maps 2D world points (y down, z = 0) to the viewport: the editor
  # camera's center lands mid-viewport, *zoom2d* pixels per unit.
  private def projection_2d(w : Float32, h : Float32) : G::ViewportProjection
    a = 2_f32 * @zoom2d / w
    b = -2_f32 * @zoom2d / h
    matrix = M.new(StaticArray[a, 0_f32, 0_f32, 0_f32, 0_f32, b, 0_f32, 0_f32, 0_f32, 0_f32, 1_f32, 0_f32,
      -@center2d[0] * a, -@center2d[1] * b, 0.5_f32, 1_f32])
    G::ViewportProjection.new(Garnet::Math::Rect.new(0_f32, 0_f32, w, h), target_for(w, h), matrix)
  end

  private SHAPE_2D       = Garnet::Color.new(0.45_f32, 0.8_f32, 1_f32, 0.9_f32)
  private GRID_2D        = Garnet::Color.new(0.45_f32, 0.52_f32, 0.62_f32, 0.18_f32)
  private AXIS_2D        = Garnet::Color.new(0.6_f32, 0.66_f32, 0.75_f32, 0.45_f32)
  private CAMERA_2D      = Garnet::Color.new(0.4_f32, 0.92_f32, 1_f32, 0.85_f32)
  private MARQUEE_FILL   = Garnet::Color.new(0.3_f32, 0.6_f32, 1_f32, 0.12_f32)
  private MARQUEE_STROKE = Garnet::Color.new(0.4_f32, 0.7_f32, 1_f32, 0.9_f32)

  private def draw_marquee(canvas : G::Recorder) : Nil
    a, b = @marquee || return
    box = Garnet::Vector::Path.rect({a[0], b[0]}.min, {a[1], b[1]}.min, (a[0] - b[0]).abs, (a[1] - b[1]).abs)
    canvas.fill(box, MARQUEE_FILL)
    canvas.stroke(box, MARQUEE_STROKE, Garnet::Vector::Stroke.new(width: 1_f32))
  end

  private def draw_scene_2d(canvas : G::Recorder, w : Float32, h : Float32) : Nil
    canvas.fill(Garnet::Vector::Path.rect(0, 0, w, h), SCENE_CLEAR)
    projection = projection_2d(w, h)
    draw_grid_2d(canvas, w, h)
    instance = @document.preview
    canvas.save do
      canvas.translate(w / 2, h / 2)
      canvas.scale(@zoom2d, @zoom2d)
      canvas.translate(-@center2d[0], -@center2d[1])
      hide = hide_nodes(instance)
      begin
        canvas.draw(@scene.extract(instance.root))
      ensure
        show_nodes(hide)
      end
    end
    shapes = [] of Tuple(String, Array(Point))
    markers = [] of Tuple(String, Point)
    @shapes2d.clear
    selected_id = @selection.current
    left_out = hidden_ids
    @document.nodes.each do |node|
      next if left_out.includes?(node.id)
      entity = instance[node.id]?
      next unless entity && !entity.dead? && (entity[S::Transform]? || entity[S::Camera2D]?)
      polygon = world_shape_2d(entity) || next
      @shapes2d[node.id] = polygon
      screen = polygon.compact_map { |(x, y)| projection.project(V.new(x, y, 0_f32)) }
      next unless screen.size == polygon.size
      shapes << {node.id, screen}
      if entity[S::Camera2D]?
        stroke_polygon(canvas, screen, CAMERA_2D, 1.4_f32)
        markers << {node.id, screen.first}
      end
      stroke_polygon(canvas, screen, SHAPE_2D, 2_f32) if node.id.in?(@selection.ids) || node.id == selected_id
    end
    @overlay.try &.call(E::OverlayContext.new(canvas, projection, instance, selected_id))
    draw_marquee(canvas)
    handles = [] of E::GizmoHandle
    selected = selected_id.try { |id| instance[id]? }
    draw_gizmos(canvas, projection, selected, [] of Tuple(String, G::Draw3D), handles) if selected && !tool.place?
    @painted_scene = SceneView.new(projection, [] of Tuple(String, G::Draw3D), handles, markers, instance, shapes)
  end

  # Grid lines at a power-of-ten spacing at least 24 pixels apart, and the
  # world axes through the origin.
  private def draw_grid_2d(canvas : G::Recorder, w : Float32, h : Float32) : Nil
    left = @center2d[0] - w / 2 / @zoom2d
    top = @center2d[1] - h / 2 / @zoom2d
    right = @center2d[0] + w / 2 / @zoom2d
    bottom = @center2d[1] + h / 2 / @zoom2d
    to_screen = ->(x : Float32, y : Float32) { {(x - @center2d[0]) * @zoom2d + w / 2, (y - @center2d[1]) * @zoom2d + h / 2} }
    stroke = Garnet::Vector::Stroke.new(width: 1_f32)
    if show_grid?
      # The grid size, doubled until lines are at least 24 pixels apart.
      step = snap_settings.grid_size
      while step * @zoom2d < 24_f32
        step *= 2
      end
      x = (left / step).floor * step
      while x <= right
        line_2d(canvas, to_screen.call(x, top), to_screen.call(x, bottom), GRID_2D, stroke)
        x += step
      end
      y = (top / step).floor * step
      while y <= bottom
        line_2d(canvas, to_screen.call(left, y), to_screen.call(right, y), GRID_2D, stroke)
        y += step
      end
    end
    line_2d(canvas, to_screen.call(0_f32, top), to_screen.call(0_f32, bottom), AXIS_2D, stroke) if left <= 0 <= right
    line_2d(canvas, to_screen.call(left, 0_f32), to_screen.call(right, 0_f32), AXIS_2D, stroke) if top <= 0 <= bottom
  end

  private def line_2d(canvas : G::Recorder, a : Point, b : Point, color : Garnet::Color, stroke : Garnet::Vector::Stroke) : Nil
    positions = Array(Float32).new(8)
    indices = Array(UInt32).new(6)
    push_segment_quad(positions, indices, a[0], a[1], b[0], b[1], stroke.width.to_f32 * 0.5_f32)
    draw_solid_mesh(canvas, positions, indices, color)
  end

  private def stroke_polygon(canvas : G::Recorder, points : Array(Point), color : Garnet::Color, width : Float32) : Nil
    return if points.size < 2
    positions = Array(Float32).new(points.size * 4)
    indices = Array(UInt32).new(points.size * 6)
    push_closed_ribbon(positions, indices, points, width * 0.5_f32)
    draw_solid_mesh(canvas, positions, indices, color)
  end

  # A node's outline in 2D world space: its sprite's rectangle, a fitted
  # camera's frame, or a small square around its origin.
  private def world_shape_2d(entity : Garnet::Entity) : Array(Point)?
    matrix = @scene.world_transform(entity)
    if (camera = entity[S::Camera2D]?) && (fit = camera.fit)
      x, y, fw, fh = fit
      return [{x, y}, {x + fw, y}, {x + fw, y + fh}, {x, y + fh}]
    end
    corners = if sprite = entity[G::Components::Sprite]?
                left, top = -sprite.anchor_x * sprite.width, -sprite.anchor_y * sprite.height
                [{left, top}, {left + sprite.width, top}, {left + sprite.width, top + sprite.height}, {left, top + sprite.height}]
              else
                # Origin markers keep a steady screen size whatever the node's scale.
                half = 6_f32 / @zoom2d
                x, y = matrix[0, 3], matrix[1, 3]
                return [{x - half, y - half}, {x + half, y - half}, {x + half, y + half}, {x - half, y + half}]
              end
    corners.map { |(x, y)| matrix.transform(x, y) }
  end

  private def shape_center(id : String) : V?
    polygon = @shapes2d[id]? || return
    xs, ys = polygon.map(&.[0]), polygon.map(&.[1])
    V.new((xs.min + xs.max) / 2, (ys.min + ys.max) / 2, 0_f32)
  end

  private def inside_polygon?(polygon : Array(Point), point : Point) : Bool
    inside = false
    j = polygon.size - 1
    polygon.each_with_index do |(xi, yi), i|
      xj, yj = polygon[j]
      if (yi > point[1]) != (yj > point[1]) && point[0] < (xj - xi) * (point[1] - yi) / (yj - yi) + xi
        inside = !inside
      end
      j = i
    end
    inside
  end

  # The handle under *point*: the nearest within its radius, the last drawn
  # winning ties.
  private def handle_at(view : SceneView, point : Point) : E::GizmoHandle?
    best = nil
    best_distance = Float32::INFINITY
    view.handles.reverse_each do |handle|
      distance = (point[0] - handle.point[0]) ** 2 + (point[1] - handle.point[1]) ** 2
      next if distance > handle.radius ** 2 || distance >= best_distance
      best, best_distance = handle, distance
    end
    best
  end

  private def start_drag(view : SceneView, gizmo_id : String, handle : String, point : Point) : Nil
    return unless (id = @selection.current) && (entity = view.instance[id]?) && !entity.dead?
    gizmo = all_gizmos.find(&.id.==(gizmo_id)) || return
    context = gizmo_context(view.projection, id, entity, view.draws, nil)
    @drag = gizmo.drag.call(context, handle, point)
  rescue error
    raise error if gizmo_id == E::TransformGizmo::ID
    gizmo_failed(gizmo_id, error)
  end

  private def snap_ground(position : V) : V
    settings = snap_settings
    return position unless settings.enabled?
    V.new(settings.move(position.x), position.y, settings.move(position.z))
  end

  private def all_gizmos : Array(E::Gizmo)
    [E::TransformGizmo.gizmo, E::Transform2DGizmo.gizmo] + (@gizmos.try(&.call) || [] of E::Gizmo).reject { |gizmo| @failed_gizmos.includes?(gizmo.id) }
  end

  private def gizmo_failed(id : String, error : Exception) : Nil
    @failed_gizmos << id
    @on_error.call(Garnet::Error.new("Viewport gizmo #{id} failed and was turned off: #{error.message}"))
  end

  private def gizmo_context(projection : G::ViewportProjection, id : String, entity : Garnet::Entity,
                            draws : Array(Tuple(String, G::Draw3D)), canvas : G::Recorder?) : E::GizmoContext
    ids = @selection.ids.includes?(id) ? @selection.ids : [id]
    if view2d?
      matrix = entity[S::Transform]? ? @scene.world_transform(entity) : M.identity
      center = pivot.center? ? shape_center(id) : nil
      return E::GizmoContext.new(@document, id, entity, projection, tool: tool, space: space, pivot: pivot,
        snap: snap_settings, matrix: matrix, center: center, scale: 70_f32 / @zoom2d, canvas: canvas, view2d: true, ids: ids,
        hovered: @hover_handle)
    end
    matrix = entity[S::Transform3D]? ? @scene.world_transform_3d(entity) : M.identity
    center = pivot.center? ? bounds_center(draws, ids.to_set) : nil
    others = draws.reject { |(owner, _)| owner.in?(ids) }
    surface = ->(point : Point) { projection.pick_hit(others, *point).try(&.point) }
    vertex = ->(point : Point) { nearest_vertex(projection, others, point) }
    E::GizmoContext.new(@document, id, entity, projection, tool: tool, space: space, pivot: pivot,
      snap: snap_settings, matrix: matrix, center: center, scale: @distance * 0.11_f32,
      surface: surface, vertex: vertex, canvas: canvas, ids: ids, hovered: @hover_handle)
  end

  # The center of the world bounds of the draws of nodes *ids*, or nil
  # without any.
  private def bounds_center(draws : Array(Tuple(String, G::Draw3D)), ids : Set(String)) : V?
    low = V.new(Float32::INFINITY, Float32::INFINITY, Float32::INFINITY)
    high = V.new(-Float32::INFINITY, -Float32::INFINITY, -Float32::INFINITY)
    found = false
    draws.each do |(owner, draw)|
      next unless ids.includes?(owner)
      each_vertex(draw) do |point|
        found = true
        low = V.new({low.x, point.x}.min, {low.y, point.y}.min, {low.z, point.z}.min)
        high = V.new({high.x, point.x}.max, {high.y, point.y}.max, {high.z, point.z}.max)
      end
    end
    found ? (low + high) * 0.5_f32 : nil
  end

  # Vertex snapping looks this far, in viewport pixels.
  VERTEX_SNAP_PIXELS = 14_f32
  # Vertex snapping skips scenes larger than this many vertices.
  VERTEX_SNAP_LIMIT = 250_000

  private def nearest_vertex(projection : G::ViewportProjection, draws : Array(Tuple(String, G::Draw3D)), point : Point) : V?
    return if draws.sum(&.[1].mesh.vertex_count) > VERTEX_SNAP_LIMIT
    best = nil
    best_distance = VERTEX_SNAP_PIXELS ** 2
    draws.each do |(_, draw)|
      each_vertex(draw) do |vertex|
        screen = projection.project(vertex) || next
        distance = (screen[0] - point[0]) ** 2 + (screen[1] - point[1]) ** 2
        best, best_distance = vertex, distance if distance < best_distance
      end
    end
    best
  end

  private def each_vertex(draw : G::Draw3D, & : V ->) : Nil
    positions = draw.mesh.positions
    matrix = draw.transform
    (positions.size // 3).times do |index|
      x, y, z, _ = matrix.transform(positions[index * 3], positions[index * 3 + 1], positions[index * 3 + 2])
      yield V.new(x, y, z)
    end
  end

  private def draw_gizmos(canvas : G::Recorder, view : G::ViewportProjection, entity : Garnet::Entity,
                          draws : Array(Tuple(String, G::Draw3D)), handles : Array(E::GizmoHandle)) : Nil
    return unless id = @selection.current
    types = @document.component_types(id)
    context = gizmo_context(view, id, entity, draws, canvas)
    all_gizmos.each do |gizmo|
      next if (component = gizmo.component) && !types.includes?(component)
      context.gizmo = gizmo.id
      begin
        gizmo.draw.call(context)
      rescue error
        raise error if gizmo.id == E::TransformGizmo::ID
        gizmo_failed(gizmo.id, error)
      end
    end
    handles.concat(context.handles)
    ring_hovered(canvas, context.handles)
  end

  # The handle under *point* when nothing is being dragged.
  private def hovered_handle(point : Point) : Tuple(String, String)?
    return if @drag || @marquee || @motion
    view = @presented.try(&.scene) || return
    handle_at(view, point).try { |found| {found.gizmo, found.id} }
  end

  private def ring_hovered(canvas : G::Recorder, handles : Array(E::GizmoHandle)) : Nil
    hovered = @hover_handle || return
    handle = handles.find { |item| {item.gizmo, item.id} == hovered } || return
    radius = {handle.radius * 0.75_f32, 6_f32}.max
    draw_circle_ring(canvas, handle.point[0], handle.point[1], radius, 1.5_f32, Garnet::Color::WHITE)
  end

  private def motion(point : Point) : Nil
    if tool.place?
      if pos = surface_point(*point)
        @hover_point = snap_ground(pos)
      else
        @hover_point = nil
      end
      return
    end
    @hover_point = nil
    @hover_handle = hovered_handle(point)
    if drag = @drag
      drag.move(point)
    elsif marquee = @marquee
      @marquee = {marquee[0], point}
    elsif (previous = @motion) && (camera = projection)
      if view2d?
        pan_2d(camera, previous, point)
      elsif tool.orbit? && !planar?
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
    return draw_scene_2d(canvas, w, h) if view2d?
    settings = planar? ? S::Camera3D.orthographic(@distance * 0.7_f32, near: 0.2_f32, far: 240_f32) : S::Camera3D.perspective(0.83_f32, near: 0.2_f32, far: 240_f32)
    matrix = M.identity.translate(@focus.x, @focus.y, @focus.z)
    matrix = matrix.rotate_y(@yaw).rotate_x(-@pitch) unless planar?
    @camera << settings
    @camera << S::Transform3D.new(matrix.translate(0_f32, 0_f32, @distance))
    target = target_for(w, h)
    instance = @document.preview
    clear = SCENE_CLEAR
    if (backdrop = @backdrop) && draw_backdrop(canvas, backdrop, instance, w, h)
      # The edited scene draws over the dimmed backdrop.
      clear = Garnet::Color.new(0_f32, 0_f32, 0_f32, 0_f32)
    end
    draws = [] of Tuple(String, G::Draw3D)
    rect = Garnet::Math::Rect.new(0_f32, 0_f32, w, h)
    selected = @selection.current.try { |id| @document.preview[id]? }
    active_camera = if preview_camera?
                      (selected && selected[S::Camera3D]? ? selected : nil) ||
                        instance[@camera_id]?.try { |e| e if e[S::Camera3D]? } ||
                        find_camera(instance.root) ||
                        @camera
                    else
                      @camera
                    end
    sync_highlight(selected)
    saved_cam_xform : S::Transform3D? = nil
    applied_follow_xform = false
    if preview_camera? && !active_camera.same?(@camera)
      if follow_xform = Garnet::Scene::CameraFollow3DPlugin.resolve_transform(@scene, active_camera, instance.root)
        saved_cam_xform = active_camera[S::Transform3D]?
        active_camera << follow_xform
        applied_follow_xform = true
      end
    end
    begin
      hide = hide_nodes(instance)
      frame = if custom = @scene_renderer
                custom.call(canvas, instance, active_camera, target, rect, selected, draws, true)
              else
                ids = @document.nodes.to_h { |node| {instance[node.id], node.id} }
                @scene.draw_3d(canvas, instance.root, active_camera, target, rect, clear, debug_view: debug_view) do |owner, draw|
                  if id = ids[owner]?
                    draws << {id, draw}
                  end
                end
              end
      projection = G::ViewportProjection.new(rect, frame)
    ensure
      if applied_follow_xform
        if prev = saved_cam_xform
          active_camera << prev
        else
          active_camera.delete(S::Transform3D)
        end
      end
      hide.try { |hidden| show_nodes(hidden) }
    end
    draw_ground_grid(canvas, projection) if show_grid?
    markers = [] of Tuple(String, Point)
    draw_scene_guides(canvas, projection, instance, selected, markers) if show_guides?
    @overlay.try &.call(E::OverlayContext.new(canvas, projection, instance, @selection.current))
    if tool.place? && (hp = @hover_point)
      draw_placement_reticle(canvas, projection, hp)
    end
    if show_ui_bounds? && (view = @view)
      frame = view.layout(w, h)
      canvas.draw(frame.drawing)
      paint_ui_bounds(canvas, frame)
    end
    draw_marquee(canvas)
    draw_shader_selection(canvas, projection, draws) if debug_view.shader_complexity?
    handles = [] of E::GizmoHandle
    draw_gizmos(canvas, projection, selected, draws, handles) if selected && !tool.place?
    if debug_view.shader_complexity?
      inspection = ShaderInspection.new(draws, @selection.current)
      @shader_legend.try &.paint(canvas, w, h, inspection)
    end
    @painted_scene = SceneView.new(projection, draws, handles, markers, instance, shader_inspection: inspection)
  end

  # Meshes sharing one program can form a single silhouette. Mark the
  # selected node's projected bounds without recoloring any of its faces.
  private def draw_shader_selection(canvas, projection, draws) : Nil
    current = @selection.current || return
    left = top = Float32::INFINITY
    right = bottom = -Float32::INFINITY
    draws.each do |id, draw|
      next unless id == current
      each_corner(draw) do |corner|
        point = projection.project(corner) || next
        x, y = point
        left, right = {left, x}.min, {right, x}.max
        top, bottom = {top, y}.min, {bottom, y}.max
      end
    end
    return unless left <= right && top <= bottom
    edge = {10_f32, (right - left) / 3 + 2, (bottom - top) / 3 + 2}.min
    marks = Garnet::Vector::Path.build do |pen|
      { {left - 3, edge}, {right + 3, -edge} }.each do |x, dx|
        { {top - 3, edge}, {bottom + 3, -edge} }.each do |y, dy|
          pen.move_to(x + dx, y)
          pen.line_to(x, y)
          pen.line_to(x, y + dy)
        end
      end
    end
    canvas.stroke(marks, Garnet::Color.hex(0x141921, 0.8_f32), Garnet::Vector::Stroke.new(3_f32))
    canvas.stroke(marks, Garnet::Color::WHITE, Garnet::Vector::Stroke.new(1.5_f32))
  end

  # Draws *backdrop* through the editor camera moved into its scene's
  # space, without its placement, then dims it. Returns whether it drew.
  private def draw_backdrop(canvas : G::Recorder, backdrop : Backdrop, instance : D::Instance, w : Float32, h : Float32) : Bool
    context = backdrop.instance
    return false if context.root.dead? || instance.root.dead?
    place = context[backdrop.placement]? || return false
    @world.adopt(context.root) unless context.root.world.same?(@world)
    # Edited-scene space to backdrop space: where the placement puts the
    # scene's root, undoing the root's own transform.
    root = @scene.world_transform_3d(instance.root).inverse? || return false
    into = @scene.world_transform_3d(place) * root
    @backdrop_camera << @camera[S::Camera3D]
    @backdrop_camera << S::Transform3D.new(into * @camera[S::Transform3D].matrix)
    saved = place[S::Visibility]?
    place << S::Visibility.new(false)
    begin
      rect = Garnet::Math::Rect.new(0_f32, 0_f32, w, h)
      @scene.draw_3d(canvas, context.root, @backdrop_camera, target_for(w, h), rect, SCENE_CLEAR)
    ensure
      saved ? (place << saved) : place.delete(S::Visibility)
    end
    canvas.fill(Garnet::Vector::Path.rect(0, 0, w, h), BACKDROP_DIM)
    true
  end

  private BACKDROP_DIM     = Garnet::Color.new(0.028_f32, 0.039_f32, 0.056_f32, 0.55_f32)
  private EMPTY_PICK_DRAWS = [] of Tuple(String, G::Draw3D)

  # Fast path for steady-state Preview frames where the editor UI layout is
  # unchanged and there is no game HUD to re-lay out: invokes the host's
  # `scene_renderer` to extract the next 3D game frame without re-running
  # full UI layout. Returns `true` when extraction ran.
  def extract_game_only : Bool
    return false if paused? || !@play_view.nil? || !@game_panels.empty?
    return false unless (instance = game) && (custom = @scene_renderer)
    bounds = @game_panel[U::Bounds]?.try(&.rect) || return false
    w, h = bounds.width, bounds.height
    return false unless w > 1 && h > 1
    camera = instance[@camera_id]?.try { |entity| entity if entity[S::Camera3D]? } ||
             find_camera(instance.root)
    return false unless camera
    preview = GameView.fit(w, h, game_resolution)
    sync_game_screen(instance, preview)
    size = if resolution = game_resolution
             G::RenderTarget.new(*resolution)
           else
             target_for(preview.width, preview.height)
           end
    G::Drawing.record do |canvas|
      custom.call(canvas, instance, camera, size, preview.rect, nil, EMPTY_PICK_DRAWS, false)
    end
    @painted_game = preview
    true
  end

  private def sync_game_screen(instance : D::Instance, preview : GameView) : Nil
    if world = instance.root.world
      screen = world.resource(Garnet::Scene::Screen) { Garnet::Scene::Screen.new }
      scale = @pixel_scale[0]
      if screen.width != preview.width || screen.height != preview.height || screen.scale != scale
        screen.resize(preview.width, preview.height, scale)
      end
    end
  end

  # Retain the exact draw/owner pairs for the submitted frame, including
  # runtime-generated meshes that do not have scene node IDs.
  def collecting_panels? : Bool
    !@collecting.nil?
  end

  def record_panel_draw(owner : Garnet::Entity, draw : G::Draw3D) : Nil
    @collecting.try { |draws| draws << {owner, draw} }
  end

  private def draw_game_camera(canvas, instance, camera, size, preview)
    unless @game_panels.empty?
      @game_panels.layout unless paused?
      @collecting = PanelDraws.new
    end
    frame = if custom = @scene_renderer
              custom.call(canvas, instance, camera, size, preview.rect, nil, [] of Tuple(String, G::Draw3D), false)
            else
              @scene.draw_3d(canvas, instance.root, camera, size, preview.rect, CLEAR) do |owner, draw|
                record_panel_draw(owner, draw)
              end
            end
    if draws = @collecting
      rect = Garnet::Math::Rect.new(0_f32, 0_f32, preview.width, preview.height)
      @painted_panels = PanelView.new(G::ViewportProjection.new(rect, frame), draws)
    end
  ensure
    @collecting = nil
  end

  private def draw_game(canvas : G::Recorder, w : Float32, h : Float32) : Nil
    return unless w > 1 && h > 1 && (instance = game)
    preview = GameView.fit(w, h, game_resolution)
    sync_game_screen(instance, preview)
    camera = instance[@camera_id]?.try { |entity| entity if entity[S::Camera3D]? } ||
             find_camera(instance.root)
    if camera
      size = if resolution = game_resolution
               G::RenderTarget.new(*resolution)
             else
               target_for(preview.width, preview.height)
             end
      draw_game_camera(canvas, instance, camera, size, preview)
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

  # Renders *instance* through *camera* into a *width* by *height* area of
  # *canvas*, the way the game view does (with the host's renderer when it
  # set one), such as a sandbox stage in a mode's view. Returns the
  # projection it drew with, for overlays and picking; nil when nothing
  # was drawn.
  def render(canvas : G::Recorder, instance : D::Instance, camera : Garnet::Entity, width : Float32,
             height : Float32) : G::ViewportProjection?
    return unless width > 1 && height > 1 && camera[S::Camera3D]?
    rect = Garnet::Math::Rect.new(0_f32, 0_f32, width, height)
    target = target_for(width, height)
    frame = if custom = @scene_renderer
              custom.call(canvas, instance, camera, target, rect, nil, [] of Tuple(String, G::Draw3D), false)
            else
              @scene.draw_3d(canvas, instance.root, camera, target, rect, CLEAR)
            end
    G::ViewportProjection.new(rect, frame)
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

  # Ground lines `SnapSettings#grid_size` apart around the camera's focus,
  # spaced out by doubling when the camera is far away.
  private def draw_ground_grid(canvas : G::Recorder, view : E::ViewportProjection, focus = @focus, distance = @distance) : Nil
    color = Garnet::Color.new(0.45_f32, 0.52_f32, 0.62_f32, 0.22_f32)
    step = snap_settings.grid_size
    while step < distance / 24
      step *= 2
    end
    lines = 24
    cx, cz = (focus.x / step).round * step, (focus.z / step).round * step
    extent = step * lines
    positions = Array(Float32).new((lines * 2 + 1) * 16)
    indices = Array(UInt32).new((lines * 2 + 1) * 12)
    (-lines..lines).each do |index|
      offset = index * step
      if (pa = view.project(V.new(cx + offset, 0_f32, cz - extent))) && (pb = view.project(V.new(cx + offset, 0_f32, cz + extent)))
        push_segment_quad(positions, indices, pa[0], pa[1], pb[0], pb[1], 0.5_f32)
      end
      if (pa = view.project(V.new(cx - extent, 0_f32, cz + offset))) && (pb = view.project(V.new(cx + extent, 0_f32, cz + offset)))
        push_segment_quad(positions, indices, pa[0], pa[1], pb[0], pb[1], 0.5_f32)
      end
    end
    draw_solid_mesh(canvas, positions, indices, color)
  end

  private def draw_scene_guides(canvas : G::Recorder, view : E::ViewportProjection, instance : D::Instance,
                                selected : Garnet::Entity?, markers : Array(Tuple(String, Point))) : Nil
    @document.nodes.each do |node|
      entity = instance[node.id]?
      next unless entity && !entity.dead? && entity[S::Transform3D]?
      pos = @scene.world_position_3d(entity)
      is_sel = entity.same?(selected)
      {% if Garnet::SceneData.has_constant?(:SpatialAudio) %}
        draw_audio_marker(canvas, view, entity, node.id, pos, is_sel, markers)
      {% end %}
      if light_comp = entity[S::Light3D]?
        if pt = view.project(pos)
          markers << {node.id, pt}
          col = is_sel ? Garnet::Color.new(1.0_f32, 0.90_f32, 0.35_f32, 1.0_f32) : Garnet::Color.new(1.0_f32, 0.78_f32, 0.30_f32, 0.92_f32)
          diamond = [{pt[0], pt[1] - 7_f32}, {pt[0] + 7_f32, pt[1]}, {pt[0], pt[1] + 7_f32}, {pt[0] - 7_f32, pt[1]}]
          draw_convex_fill(canvas, diamond, Garnet::Color.new(col.red, col.green, col.blue, 0.35_f32))
          stroke_polygon(canvas, diamond, col, is_sel ? 2.2_f32 : 1.4_f32)
          if is_sel && light_comp.light.range > 0
            draw_ring_3d(canvas, view, pos, light_comp.light.range, 1, Garnet::Color.new(1.0_f32, 0.82_f32, 0.35_f32, 0.55_f32), 1.4_f32)
          end
        end
      elsif entity[S::Camera3D]?
        if pt = view.project(pos)
          markers << {node.id, pt}
          col = is_sel ? Garnet::Color.new(0.40_f32, 0.92_f32, 1.0_f32, 1.0_f32) : Garnet::Color.new(0.32_f32, 0.76_f32, 0.96_f32, 0.85_f32)
          draw_circle_ring(canvas, pt[0], pt[1], 6_f32, 1.6_f32, col)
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
          draw_guide_box(canvas, view, pos, zone.size * 0.5_f32, col, w_line)
        end
        if pt = view.project(pos + V.new(0_f32, 0.35_f32, 0_f32))
          markers << {node.id, pt}
          draw_circle_fill(canvas, pt[0], pt[1], 5_f32, col)
          draw_circle_ring(canvas, pt[0], pt[1], 7.5_f32, 1.2_f32, col)
        end
      end
    end
  end

  {% if Garnet::SceneData.has_constant?(:SpatialAudio) %}
    private def draw_audio_marker(canvas, view, entity, id, pos, selected, markers)
      listener = entity[Garnet::Audio::Scene::Listener]?
      return unless listener || entity[Garnet::Audio::Scene::LoopSource]?
      return if hidden_ids.includes?(id)
      point = view.project(pos) || return
      markers << {id, point}
      color = selected ? Garnet::Color::WHITE : Garnet::Color.new(0.25_f32, 0.94_f32, 0.79_f32)
      x, y = point
      if listener
        draw_circle_ring(canvas, x, y, 7_f32, 1.6_f32, color)
        {-1_f32, 1_f32}.each { |sign| draw_circle_fill(canvas, x + sign * 7_f32, y, 2.8_f32, color) }
      else
        stroke = Garnet::Vector::Stroke.new(width: 2_f32)
        {-2, -1, 0, 1, 2}.each do |i|
          height = (8 - i.abs * 3).to_f32
          line_2d(canvas, {x + i * 3_f32, y - height}, {x + i * 3_f32, y + height}, color, stroke)
        end
      end
    end
  {% end %}

  private def draw_guide_box(canvas, view, pos, size, col, w_line)
    hx, hy, hz = size.x, size.y, size.z
    stroke = Garnet::Vector::Stroke.new(width: w_line)
    corners = [
      V.new(-hx, -hy, -hz), V.new(hx, -hy, -hz), V.new(hx, -hy, hz), V.new(-hx, -hy, hz),
      V.new(-hx, hy, -hz), V.new(hx, hy, -hz), V.new(hx, hy, hz), V.new(-hx, hy, hz),
    ].map { |c| pos + c }
    { {0, 1}, {1, 2}, {2, 3}, {3, 0}, {4, 5}, {5, 6}, {6, 7}, {7, 4}, {0, 4}, {1, 5}, {2, 6}, {3, 7} }.each do |(a, b)|
      draw_segment(canvas, view, corners[a], corners[b], col, stroke)
    end
  end

  private def draw_placement_reticle(canvas : G::Recorder, view : E::ViewportProjection, pos : V) : Nil
    col = Garnet::Color.new(0.28_f32, 0.94_f32, 0.78_f32, 0.95_f32)
    draw_ring_3d(canvas, view, pos + V.new(0_f32, 0.05_f32, 0_f32), 0.75_f32, 1, col, 2.0_f32)
    draw_segment(canvas, view, pos, pos + V.new(0_f32, 1.4_f32, 0_f32), col, Garnet::Vector::Stroke.new(width: 1.8_f32))
    if pt = view.project(pos)
      draw_circle_fill(canvas, pt[0], pt[1], 3.5_f32, Garnet::Color::WHITE)
    end
  end

  private def draw_ring_3d(canvas : G::Recorder, view : E::ViewportProjection, center : V, radius : Float32,
                           axis : Int32, color : Garnet::Color, width : Float32) : Nil
    pts = project_ring(view, center, radius, axis, 24)
    return if pts.size < 3
    stroke_polygon(canvas, pts, color, width)
  end

  private def draw_segment(canvas : G::Recorder, view : E::ViewportProjection, a : V, b : V,
                           color : Garnet::Color, stroke : Garnet::Vector::Stroke) : Nil
    pa = view.project(a)
    pb = view.project(b)
    return unless pa && pb
    line_2d(canvas, pa, pb, color, stroke)
  end

  private def draw_solid_mesh(canvas : G::Recorder, positions : Array(Float32), indices : Array(UInt32), color : Garnet::Color) : Nil
    return if indices.empty?
    mesh = G::Mesh.new(
      G::Stream(Float32).new(positions),
      G::Stream(Float32).new(Array(Float32).new(positions.size, 0_f32)),
      G::Stream(UInt32).new(indices),
    )
    canvas.draw_mesh(mesh, G::Material.new(G::TextureRegion.new(G::Drawing.white), tint: color))
  end

  private def push_segment_quad(positions : Array(Float32), indices : Array(UInt32),
                                ax : Float32, ay : Float32, bx : Float32, by : Float32, half_width : Float32) : Nil
    dx = bx - ax
    dy = by - ay
    len = ::Math.sqrt(dx * dx + dy * dy).to_f32
    return if len < 1e-4_f32
    nx = -dy / len * half_width
    ny = dx / len * half_width
    base = (positions.size // 2).to_u32
    positions << (ax + nx) << (ay + ny)
    positions << (ax - nx) << (ay - ny)
    positions << (bx - nx) << (by - ny)
    positions << (bx + nx) << (by + ny)
    indices << base << (base + 1) << (base + 2) << base << (base + 2) << (base + 3)
  end

  private def push_closed_ribbon(positions : Array(Float32), indices : Array(UInt32),
                                 points : Array(Point), half_width : Float32) : Nil
    count = points.size
    return if count < 2
    base = (positions.size // 2).to_u32
    count.times do |idx|
      prev = points[(idx - 1) % count]
      curr = points[idx]
      nxt = points[(idx + 1) % count]
      nx, ny = miter_normal(prev, curr, nxt, half_width)
      positions << (curr[0] + nx) << (curr[1] + ny)
      positions << (curr[0] - nx) << (curr[1] - ny)
    end
    count.times do |idx|
      a = base + (idx * 2).to_u32
      b = base + (((idx + 1) % count) * 2).to_u32
      indices << a << (a + 1) << (b + 1) << a << (b + 1) << b
    end
  end

  private def miter_normal(prev : Point, curr : Point, nxt : Point, half_width : Float32) : Point
    d0x, d0y = curr[0] - prev[0], curr[1] - prev[1]
    l0 = ::Math.sqrt(d0x * d0x + d0y * d0y).to_f32
    d1x, d1y = nxt[0] - curr[0], nxt[1] - curr[1]
    l1 = ::Math.sqrt(d1x * d1x + d1y * d1y).to_f32
    n0x, n0y = l0 > 1e-4_f32 ? {-d0y / l0, d0x / l0} : {0_f32, 1_f32}
    n1x, n1y = l1 > 1e-4_f32 ? {-d1y / l1, d1x / l1} : {n0x, n0y}
    mx, my = n0x + n1x, n0y + n1y
    ml = ::Math.sqrt(mx * mx + my * my).to_f32
    return {n0x * half_width, n0y * half_width} if ml < 1e-4_f32
    mx /= ml
    my /= ml
    dot = mx * n0x + my * n0y
    scale = dot > 0.35_f32 ? half_width / dot : half_width * 2.5_f32
    {mx * scale, my * scale}
  end

  private def draw_convex_fill(canvas : G::Recorder, points : Array(Point), color : Garnet::Color) : Nil
    return if points.size < 3
    positions = Array(Float32).new(points.size * 2)
    points.each { |pt| positions << pt[0] << pt[1] }
    indices = Array(UInt32).new((points.size - 2) * 3)
    (1...(points.size - 1)).each do |idx|
      indices << 0_u32 << idx.to_u32 << (idx + 1).to_u32
    end
    draw_solid_mesh(canvas, positions, indices, color)
  end

  private def draw_circle_fill(canvas : G::Recorder, cx : Float32, cy : Float32, radius : Float32,
                               color : Garnet::Color, segments : Int32 = 16) : Nil
    positions = Array(Float32).new((segments + 1) * 2)
    positions << cx << cy
    segments.times do |idx|
      angle = (2.0 * ::Math::PI * idx / segments).to_f32
      positions << (cx + ::Math.cos(angle).to_f32 * radius) << (cy + ::Math.sin(angle).to_f32 * radius)
    end
    indices = Array(UInt32).new(segments * 3)
    segments.times do |idx|
      indices << 0_u32 << (idx + 1).to_u32 << (((idx + 1) % segments) + 1).to_u32
    end
    draw_solid_mesh(canvas, positions, indices, color)
  end

  private def draw_circle_ring(canvas : G::Recorder, cx : Float32, cy : Float32, radius : Float32,
                               width : Float32, color : Garnet::Color, segments : Int32 = 20) : Nil
    inner = {radius - width * 0.5_f32, 0_f32}.max
    outer = radius + width * 0.5_f32
    positions = Array(Float32).new(segments * 4)
    segments.times do |idx|
      angle = (2.0 * ::Math::PI * idx / segments).to_f32
      ca = ::Math.cos(angle).to_f32
      sa = ::Math.sin(angle).to_f32
      positions << (cx + ca * outer) << (cy + sa * outer)
      positions << (cx + ca * inner) << (cy + sa * inner)
    end
    indices = Array(UInt32).new(segments * 6)
    segments.times do |idx|
      a = (idx * 2).to_u32
      b = (((idx + 1) % segments) * 2).to_u32
      indices << a << (a + 1) << (b + 1) << a << (b + 1) << b
    end
    draw_solid_mesh(canvas, positions, indices, color)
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
