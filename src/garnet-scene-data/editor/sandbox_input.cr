require "garnet-ui"
require "./sandbox"
require "./sandbox_gizmo"

module Garnet::Editor
  # Steers a `SandboxStage`'s orbit camera from the UI events of the view
  # that shows it (see `Workspace#sandbox_view`):
  #
  # | Input                         | Camera                                   |
  # |-------------------------------|------------------------------------------|
  # | drag, or Alt+drag             | orbit around the focus                   |
  # | right-drag                    | orbit, as in the scene viewport          |
  # | Shift+drag, middle-drag,      | pan                                      |
  # | or Shift+right-drag           |                                          |
  # | ⌘+drag (Ctrl+drag elsewhere)  | dolly toward or away from the focus      |
  # | wheel or trackpad scroll      | zoom, as in the scene viewport           |
  # | F                             | frame the newest placed asset (`#frame`) |
  # | arrow keys                    | pan along the ground, as the viewport's  |
  # | Alt+arrow keys                | orbit                                    |
  # | `=` / `-`                     | zoom in / out                            |
  #
  # Rates match the scene viewport's: the same orbit speed per pixel and
  # wheel zoom curve, and the same pan step for the arrow keys. Every
  # button arrives as a UI pointer event (`UI::Event#button`); a right-drag
  # opens no context menu.
  #
  # With a `SandboxGizmo`, a left press on one of its handles drags the
  # gizmo instead, and Escape abandons that drag.
  #
  # The view takes keys only while focused (a click focuses it), as a
  # `UI::KeyInputHandler`: keys it doesn't use, and any key with ⌘ or Ctrl
  # held, fall through to the editor's shortcuts.
  class SandboxInput
    include UI::KeyInputHandler

    # Radians of orbit per pixel dragged, as in the scene viewport.
    ORBIT_PER_PIXEL = 0.009_f32
    # Radians of orbit per arrow key press.
    ORBIT_STEP = 0.1_f32
    # The arrow keys' pan step, in multiples of the distance to the focus.
    PAN_STEP = 0.08_f32
    # The view's height in multiples of the distance to the focus: twice
    # the tangent of half the stage camera's 42° field of view, so a drag
    # keeps the point under the pointer at the focus depth.
    VIEW_HEIGHT = 2 * ::Math.tan(21 * ::Math::PI / 180).to_f32
    # Distance factor per pixel of a dolly drag.
    DOLLY_PER_PIXEL = 0.01_f32
    # Distance factor per `=` or `-` press.
    ZOOM_STEP = 1.15_f32

    private enum Drag
      Orbit
      Pan
      Dolly
    end

    getter stage : SandboxStage
    getter gizmo : SandboxGizmo?
    # The view's height in layout units, which scales pans; the view
    # updates it when it paints.
    property view_height : Float32 = 400_f32
    @drag : {Drag, Float32, Float32}? = nil

    def initialize(@stage : SandboxStage, @gizmo : SandboxGizmo? = nil)
    end

    # Adds the input components to *view* (a focusable `UI::Interactive`,
    # a `UI::WheelHandler` and a `UI::KeyInputHost`) and routes its events
    # here.
    def attach(view : Garnet::Entity) : Garnet::Entity
      interactive = view[UI::Interactive]? || UI::Interactive.new.tap { |component| view << component }
      view << UI::WheelHandler.event { |wheel| wheel(wheel) }
      view << UI::KeyInputHost.new(self)
      view << UI::CursorHint.new(:move, :move)
      state = interactive.state
      state.on(:pointer_down, button: nil) do |event|
        event.prevent_default if event.button.right?
        event.local_position.try { |point| press(*point, event.modifiers, event.button) }
      end
      state.on(:pointer_move, button: nil) { |event| event.local_position.try { |point| move(*point) } }
      state.on(:pointer_up, button: nil) { |_event| release }
      state.on(:pointer_cancel, button: nil) { |_event| release }
      view
    end

    # Reports whether a drag is steering the camera.
    def dragging? : Bool
      !@drag.nil?
    end

    # Starts a drag of mouse *button* at view point (*x*, *y*) with
    # *modifiers* held.
    def press(x : Float32, y : Float32, modifiers : Garnet::Input::Modifiers,
              button : Garnet::Input::MouseButton = Garnet::Input::MouseButton::Left) : Nil
      return unless button.left? || button.right? || button.middle?
      return if button.left? && modifiers.none? && @gizmo.try(&.press(@stage, {x, y}))
      mode = if button.middle?
               Drag::Pan
             elsif button.right?
               modifiers.shift? ? Drag::Pan : Drag::Orbit
             elsif modifiers.includes?(UI.primary_modifier)
               Drag::Dolly
             elsif modifiers.shift?
               Drag::Pan
             else
               Drag::Orbit
             end
      @drag = {mode, x, y}
    end

    # Moves the drag to view point (*x*, *y*).
    def move(x : Float32, y : Float32) : Nil
      if (gizmo = @gizmo) && gizmo.dragging?
        return gizmo.move({x, y})
      end
      mode, last_x, last_y = @drag || return
      dx, dy = x - last_x, y - last_y
      case mode
      in .orbit? then @stage.orbit(-dx * ORBIT_PER_PIXEL, dy * ORBIT_PER_PIXEL)
      in .pan?
        scale = VIEW_HEIGHT / {view_height, 1_f32}.max
        @stage.pan(-dx * scale, dy * scale)
      in .dolly? then @stage.zoom(::Math.exp(dy * DOLLY_PER_PIXEL))
      end
      @drag = {mode, x, y}
    end

    def release : Nil
      @gizmo.try &.release
      @drag = nil
    end

    # Zooms by a wheel or trackpad scroll and consumes its vertical part.
    def wheel(wheel : UI::Wheel) : {Float32, Float32}
      return {0_f32, 0_f32} if wheel.delta_y == 0
      @stage.zoom(::Math.exp((wheel.delta_y * 0.004_f32).clamp(-2_f32, 2_f32)))
      {0_f32, wheel.delta_y}
    end

    def handle_key(stroke : UI::KeyStroke) : Bool
      return false if stroke.release? || stroke.primary? || stroke.control? || stroke.super?
      return cancel_gizmo if stroke.key.escape? && @gizmo.try(&.dragging?)
      if stroke.key.f?
        return false if stroke.alt? || stroke.shift? || stroke.repeat?
        @stage.frame
        return true
      end
      zoom(stroke.key) || arrow(stroke.key, orbit: stroke.alt?)
    end

    private def cancel_gizmo : Bool
      @gizmo.try &.cancel
      true
    end

    # Zooms in for `=` (or keypad `+`) and out for `-`.
    private def zoom(key : Garnet::Input::Key) : Bool
      case key
      when .equal?, .kp_add?      then @stage.zoom(1 / ZOOM_STEP)
      when .minus?, .kp_subtract? then @stage.zoom(ZOOM_STEP)
      else                             return false
      end
      true
    end

    # Pans along the ground for an arrow key, or orbits with *orbit*.
    private def arrow(key : Garnet::Input::Key, *, orbit : Bool) : Bool
      x, y = case key
             when .left?  then {-1, 0}
             when .right? then {1, 0}
             when .up?    then {0, 1}
             when .down?  then {0, -1}
             else              return false
             end
      if orbit
        @stage.orbit(-x * ORBIT_STEP, y * ORBIT_STEP)
      else
        @stage.pan(x * PAN_STEP, 0, forward: y * PAN_STEP)
      end
      true
    end
  end
end
