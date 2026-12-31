module Garnet::Editor
  # Keys are in source frames. A segment belongs to its destination key.
  # Keep immutable versions for undo without retaining any rendered audio.
  class PatchLane
    record Key, frame : Int32, value : Float64, step : Bool = false
    private record Version, keys : Array(Key), selected : Int32?
    MAX_KEYS = 256
    getter keys : Array(Key)
    getter selected : Int32?
    getter undo = [] of Version
    getter redo = [] of Version

    def initialize(@keys = [] of Key)
      @selected = @keys.first?.try(&.frame)
    end

    def snapshot
      keys.map { |key| {frame: key.frame, value: key.value, step: key.step} }
    end

    def current
      @keys.find { |key| key.frame == @selected }
    end

    def update(key : Key, replace : Int32? = nil)
      raise ArgumentError.new("A key already exists at frame #{key.frame}") if key.frame != replace && @keys.any? { |k| k.frame == key.frame }
      revised = @keys.reject { |k| k.frame == replace }
      raise ArgumentError.new("Use up to #{MAX_KEYS} keys per parameter") if revised.size >= MAX_KEYS
      commit((revised << key).sort_by!(&.frame), key.frame)
    end

    def select_relative(offset)
      return unless index = @keys.index { |key| key.frame == @selected }
      @selected = @keys[(index + offset) % @keys.size].frame
    end

    def remove
      remaining = @keys.reject { |key| key.frame == @selected }
      commit(remaining, remaining.last?.try(&.frame))
    end

    def clear
      commit([] of Key, nil)
    end

    private def commit(keys, selected)
      if @keys != keys
        @undo.shift if @undo.size >= 64
        @undo << Version.new(@keys, @selected)
        @redo.clear
      end
      @keys = keys
      @selected = selected
    end

    def restore(back)
      from, to = back ? {@undo, @redo} : {@redo, @undo}
      version = from.pop? || return
      to << Version.new(@keys, @selected)
      @keys, @selected = version.keys, version.selected
    end

    def self.frame_count(seconds, duration)
      length = seconds.strip.to_f64?
      unless length && length.finite? && 0 < length <= SoundTake::MINUTES * 60
        raise ArgumentError.new("Enter a render limit between one frame and #{SoundTake::MINUTES * 60} seconds")
      end
      length = duration if 0 < duration < length
      frames = (length * Audio::SAMPLE_RATE).round.to_i
      raise ArgumentError.new("Render at least one frame") if frames.zero?
      frames
    end

    def schedule(name, frames, changes)
      previous = 0
      @keys.each do |key|
        if key.frame >= frames
          raise ArgumentError.new("#{name} key at frame #{key.frame} exceeds the render. Move it or extend the limit.")
        end
        # PatchSource advances before sampling. Preserve the previous key's
        # sample and land on the new value exactly at its target frame.
        ramp = key.step ? 0 : key.frame - previous
        at = ramp.zero? ? key.frame : previous + 1
        changes << PatchPerformance::Change.new(at.to_i64, name, key.value, ramp)
        previous = key.frame
      end
    end
  end

  class SoundMode
    @render_lanes = {} of String => PatchLane
    @render_control : String?

    private def render_curve_snapshot
      @render_lanes.reject { |_, lane| lane.keys.empty? }.transform_values(&.snapshot)
    end

    private def active_render_lane
      @render_control.try { |id| @render_lanes[id]? } if @render_options && can_preview_patch?
    end

    private def setup_render_curves(commands)
      commands.register("sound.undo_render_curve", "Undo render curve edit", category: "Sound", mode: "sound",
        enabled: -> { !!active_render_lane.try(&.undo.last?) }) { active_render_lane.try(&.restore(true)); @seen = nil }
      commands.register("sound.redo_render_curve", "Redo render curve edit", category: "Sound", mode: "sound",
        enabled: -> { !!active_render_lane.try(&.redo.last?) }) { active_render_lane.try(&.restore(false)); @seen = nil }
    end

    private def render_curve_panel(gui, controls, duration, field)
      control = controls.find { |item| item.id == @render_control } || controls.first
      id = control.id
      @render_control = id
      lane = @render_lanes[id] ||= PatchLane.new
      gui.row(gap: 4, wrap: true, shrink: 0, align: :center) do
        gui.label("Automation", size: 11, color: MUTED)
        controls.each do |item|
          name = item.id
          count = @render_lanes[name]?.try(&.keys.size) || 0
          label = count.zero? ? name : "#{name} · #{count}"
          button(gui, label, "render-lane:#{name}", name == id) { @render_control = name; @seen = nil }
        end
      end
      limit = -> { PatchLane.frame_count(field.buffer.text, duration) }
      default, low, high = control.values
      start = -> { @patch_values.fetch(id, default) }
      render_curve_graph(gui, id, lane, limit, start, low, high)
      render_key_fields(gui, lane, limit, start.call, low, high)
    end

    private def render_key_fields(gui, lane, limit, start, low, high)
      key = lane.current
      if key && lane.keys.size > 1
        gui.row(gap: 5, shrink: 0, align: :center) do
          button(gui, "Previous", "previous-render-key") { lane.select_relative(-1); @seen = nil }
          gui.label("Key #{lane.keys.index!(key) + 1} of #{lane.keys.size}", size: 11, color: MUTED)
          button(gui, "Next", "next-render-key") { lane.select_relative(1); @seen = nil }
        end
      end
      at = input(gui, "Key frame", (key.try(&.frame) || 0).to_s) { }
      amount = input(gui, "Key value", (key.try(&.value) || start).to_s) { }
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Add key", "add-render-key") do
          lane.update(read_render_key(at, amount, limit.call, low, high, false))
          @notice = ""
          @seen = nil
        end
        if key
          button(gui, "Update", "update-render-key") do
            lane.update(read_render_key(at, amount, limit.call, low, high, key.step), key.frame)
            @notice = ""
            @seen = nil
          end
          button(gui, "Remove", "remove-render-key") { lane.remove; @seen = nil }
        end
      end
      render_key_actions(gui, lane, key)
    end

    private def render_key_actions(gui, lane, key)
      gui.row(gap: 4, wrap: true, shrink: 0, align: :center) do
        if key && key.frame > 0
          gui.label("Into key", size: 11, color: MUTED)
          button(gui, "Linear", "linear-render-key", !key.step) { lane.update(key.copy_with(step: false), key.frame); @seen = nil }
          button(gui, "Step", "step-render-key", key.step) { lane.update(key.copy_with(step: true), key.frame); @seen = nil }
        end
        button(gui, "Undo", "undo-render-key") { lane.restore(true); @seen = nil } unless lane.undo.empty?
        button(gui, "Redo", "redo-render-key") { lane.restore(false); @seen = nil } unless lane.redo.empty?
        button(gui, "Clear curve", "clear-render-curve") { lane.clear; @seen = nil } unless lane.keys.empty?
      end
    end

    private def read_render_key(at, amount, frames, low, high, step)
      frame = at.buffer.text.strip.to_i?
      value = amount.buffer.text.strip.to_f64?
      raise ArgumentError.new("Enter a frame between 0 and #{frames - 1}") unless frame && 0 <= frame < frames
      raise ArgumentError.new("Enter a value between #{low} and #{high}") unless value && low <= value <= high
      PatchLane::Key.new(frame, value, step)
    end

    private def render_curve_graph(gui, id, lane, limit, start, low, high)
      graph = gui.panel(height: 112, shrink: 0, box: CARD)
      graph << U::Interactive.new
      graph << U::Semantics.new(:slider, "Click to add or drag a #{id} key", test_id: "sound-render-curve:#{id}")
      state = graph[U::Interactive].state
      # Keep outlying keys reachable after shortening the render limit.
      extent = -> { {render_axis(limit) - 1, lane.keys.last?.try(&.frame) || 0}.max }
      gui.label("Click to add a key · Drag to adjust", size: 11, color: MUTED)
      drag = nil.as(PatchLane::Key?)
      original = nil.as(PatchLane::Key?)
      state.on(:pointer_down) do |event|
        next unless point = event.local_position
        original = nearby_render_key(lane, point, event.target_width, extent.call, low, high)
        drag = original || render_key_at(point, event.target_width, extent.call, low, high, false)
      end
      state.on(:pointer_move) do |event|
        if drag && (point = event.local_position)
          drag = render_key_at(point, event.target_width, extent.call, low, high, original.try(&.step) || false)
        end
      end
      state.on(:pointer_cancel) { |_| drag = original = nil }
      state.on(:pointer_up) do |event|
        if key = drag
          old = original.try(&.frame)
          drag = original = nil
          event.defer { commit_render_drag(lane, key, old); nil }
        end
      end
      graph << U::ContentPaint.new do |canvas, width, height|
        paint_render_curve(canvas, width, height, lane, start.call, extent.call, low, high, original, drag)
        paint_render_playhead(canvas, width, height, extent.call)
      end
      gui.label(size: 11, color: MUTED) do
        if key = drag
          "Frame #{key.frame} · #{key.value.round(4)}"
        elsif render_axis(limit).zero?
          "Enter a valid render length"
        elsif render_axis(limit) <= extent.call
          "Check the render limit · last key at #{extent.call}"
        else
          "0 – #{extent.call} frames · #{low} – #{high}"
        end
      end
    end

    private def paint_render_playhead(canvas, width, height, last)
      return unless @monitor.patch_preview.try(&.kind) == "options"
      return unless (position = @monitor.patch_preview_position) && position <= last
      x = 6 + (width - 12) * (position / {last, 1}.max)
      quad(canvas, x, 3, 1, height - 6, PRIMARY)
    end

    private def render_axis(limit)
      limit.call
    rescue ArgumentError
      0
    end

    private def commit_render_drag(lane, key, old)
      return unless active_render_lane.same?(lane)
      lane.update(key, old)
      @notice = ""
      @seen = nil
    rescue error
      problem(error)
    end

    private def nearby_render_key(lane, point, width, last, low, high)
      best = 7.0 ** 2
      nearest = nil
      lane.keys.each do |key|
        x = 6 + (width - 12) * (key.frame / {last, 1}.max)
        y = 6 + 100 * ((high - key.value) / (high - low))
        distance = (x - point[0]) ** 2 + (y - point[1]) ** 2
        if distance <= best
          best = distance
          nearest = key
        end
      end
      nearest
    end

    private def render_key_at(point, width, last, low, high, step)
      t = ((point[0] - 6.0) / {width - 12, 1}.max).clamp(0.0, 1.0)
      value = high - ((point[1] - 6.0) / 100).clamp(0.0, 1.0) * (high - low)
      PatchLane::Key.new((t * last).round.to_i, value.clamp(low, high), step)
    end

    private def paint_render_curve(canvas, width, height, lane, start, last, low, high, original, drag)
      return if width <= 12
      keys = lane.keys
      keys = (keys.reject { |k| k == original } << drag).sort_by!(&.frame) if drag
      last = {last, 1}.max
      w = width - 12.0
      h = height - 12.0
      1.upto(3) do |i|
        quad(canvas, 6 + i * w / 4, 6, 1, h, TRACK)
        quad(canvas, 6, 6 + i * h / 4, w, 1, TRACK)
      end
      curve = Garnet::Vector::Path.build do |path|
        initial = keys.first?.try { |key| key.value if key.frame.zero? } || start
        y = 6 + h * (high - initial) / (high - low)
        path.move_to(6, y)
        keys.each do |key|
          x = 6 + w * (key.frame / last)
          path.line_to(x, y) if key.step
          y = 6 + h * (high - key.value) / (high - low)
          path.line_to(x, y)
        end
        path.line_to(width - 6.0, y)
      end
      canvas.stroke(curve, SIGNAL, Garnet::Vector::Stroke.new(width: 2))
      keys.each do |key|
        x = 6 + w * (key.frame / last)
        y = 6 + h * (high - key.value) / (high - low)
        selected = drag ? key == drag : key.frame == lane.selected
        canvas.fill(Garnet::Vector::Path.circle(x, y, selected ? 5 : 3), selected ? PRIMARY : SIGNAL)
      end
    end
  end
end
