module Garnet::Editor
  class Workspace
    @preview_pads : Garnet::Input::Gamepads(Garnet::Input::Gamepad)?

    # Native presses arrive outside the window event stream. Always drain
    # both sources before deciding whether the editor may skip its redraw.
    def poll_ui_devices(input, router, *, focused : Bool, &) : Bool
      pressed = input.dispatch_accessibility
      moved = poll_ui_gamepads(router, focused: focused) { |pads| yield pads }
      pressed || moved
    end

    # Poll only while the visible preview owns input. Starting fresh when
    # ownership returns suppresses buttons held across focus changes.
    def poll_ui_gamepads(router, *, focused : Bool, &) : Bool
      builder = visible_mode.as?(UIBuilder)
      if !focused || !builder || router.modal? || !builder.canvas.controller_ready?
        @preview_pads = nil
        return false
      end
      pads = @preview_pads ||= Garnet::Input::Gamepads(Garnet::Input::Gamepad).new
      yield pads
      pads.drain_connections { |_, _| }
      handled = false
      pads.each do |_, pad|
        handled = true if builder.canvas.route_controller(pad)
      end
      handled
    end
  end

  class UICanvas
    def controller_ready? : Bool
      testing? && @entity[U::Interactive].state.focused? && !@trace.try(&.replay)
    end

    # Match the UI router's standard controller order, with a separate
    # layout per edge so navigation and activation get distinct samples.
    def route_controller(pad : Garnet::Input::Gamepad) : Bool
      handled = false
      UIPlaythrough::BUTTONS.each do |button, key|
        if pad.claim(button) { route_preview_key(key) }
          layout(key: key)
          handled = true
        end
      end
      handled
    end
  end

  class UIPlaythrough
    BUTTONS = {
      Garnet::Input::GamepadButton::DpadLeft  => "D-pad Left",
      Garnet::Input::GamepadButton::DpadRight => "D-pad Right",
      Garnet::Input::GamepadButton::DpadUp    => "D-pad Up",
      Garnet::Input::GamepadButton::DpadDown  => "D-pad Down",
      Garnet::Input::GamepadButton::A         => "Pad A",
      Garnet::Input::GamepadButton::B         => "Pad B",
    }

    private def record_key_version(key)
      if BUTTONS.has_value?(key)
        @version = 6 if @version < 6
      elsif @version < 5
        @version = 5
      end
    end
  end
end
