module Garnet::Editor
  class UIPlaythrough
    NAVIGATION_KEYS = %w[Tab Shift+Tab Left Right Up Down] + ["D-pad Left", "D-pad Right", "D-pad Up", "D-pad Down", "Pad B"]
    ACTIVATION_KEYS = ["Enter", "Space", "Pad A"]

    # Router#present may restore focus after the accessibility snapshot was
    # built. Read the live interaction on the visible node.
    def self.focused(frame)
      frame.accessibility.find { |node| node.entity[UI::Interactive]?.try(&.state.focused?) }
    end

    private def capture_navigation(key, sample, frame)
      node = UIPlaythrough.focused(frame) || return "No visible focus after #{key}"
      id = node.entity[Garnet::Name]?.try(&.value) || node.test_id || return "Focus target needs an ID"
      return "Recording limit reached" if @steps.size == UITrace::LIMIT
      record_key_version(key)
      @steps << Step.new(id, node.test_id, sample.actions, sample.changes, UIPlaythrough.pages(frame),
        clicked: false, at_ms: sample.at_ms, key: key)
      nil
    end

    private def validate_key(version, step)
      key = step.key || return
      keys = step.clicked? ? ACTIVATION_KEYS : NAVIGATION_KEYS
      minimum = BUTTONS.has_value?(key) ? 6 : 5
      if version < minimum || step.scroll || step.slider || !keys.includes?(key) || step.id.empty?
        raise ArgumentError.new("Invalid keyboard step")
      end
    end
  end

  class UICanvas
    private def route_preview_key(key)
      case key
      when "Left", "D-pad Left"      then @router.navigate(:left)
      when "Right", "D-pad Right"    then @router.navigate(:right)
      when "Up", "D-pad Up"          then @router.navigate(:up)
      when "Down", "D-pad Down"      then @router.navigate(:down)
      when "Tab"                     then @router.tab
      when "Shift+Tab"               then @router.tab(reverse: true)
      when "Enter", "Space", "Pad A" then @router.activate
      when "Pad B"                   then @router.escape
      else                                false
      end
    end

    private def checked_focus(trace, step, frame)
      expected = playback_target(trace, step) || return
      id = expected.entity[Garnet::Name]?.try(&.value) || step.id
      actual = UIPlaythrough.focused(frame)
      unless actual && actual.entity.same?(expected.entity) && expected.enabled
        found = actual.try(&.test_id) || actual.try(&.entity[Garnet::Name]?.try(&.value)) || "no focus"
        trace.stop_playthrough("#{step.key} · expected #{step.selector}, got #{found}", id)
        return
      end
      id
    end

    private def replay_key(trace, step, key)
      # Tab can reveal a previously clipped node. Resolve its identity
      # after traversal, but always check focus before firing an action.
      unless step.clicked?
        handled = route_preview_key(key)
        layout(key: key)
      end
      frame = @frame || return trace.stop_playthrough("No preview", step.id)
      id = checked_focus(trace, step, frame) || return
      if step.clicked?
        revision = trace.revision
        route_preview_key(key)
        layout(key: key)
        return check_activation(trace, step, id, revision)
      end
      return trace.stop_playthrough("#{key} · no response from #{step.selector}", id) unless handled
      if reason = step.mismatch(trace.samples.last, frame)
        return trace.stop_playthrough(reason, id)
      end
      trace.completed_step
    end
  end
end
