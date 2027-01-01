module Garnet::Editor
  # Keys are in source frames. A segment belongs to its destination key.
  # Keep immutable versions for undo without retaining any rendered audio.
  class PatchLane
    record Key, frame : Int32, value : Float64, step : Bool = false
    include PatchEventHistory
    private record Version, keys : Array(Key), selected : Int32?, batch : PatchEventBatch?
    MAX_KEYS = Audio::PatchPreset::MAX_KEYS
    getter keys : Array(Key)
    getter selected : Int32?
    getter undo = [] of Version
    getter redo = [] of Version

    def initialize(@keys = [] of Key)
      @selected = @keys.first?.try(&.frame)
    end

    protected def initialize(@keys : Array(Key), @selected : Int32?)
    end

    def duplicate
      PatchLane.new(@keys.dup, @selected)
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

    def quantize(view, spacing)
      frames = view.quantize(@keys.map(&.frame.to_i64), spacing)
      index = @keys.index { |key| key.frame == @selected }
      keys = @keys.map_with_index { |key, i| key.copy_with(frame: frames[i].to_i) }
      commit(keys, index.try { |i| keys[i].frame })
    end

    def remove
      remaining = @keys.reject { |key| key.frame == @selected }
      commit(remaining, remaining.last?.try(&.frame))
    end

    def clear
      commit([] of Key, nil)
    end

    def plan_events(batch)
      result = batch.arrange(@keys, @keys.map(&.frame.to_i64), MAX_KEYS) { |key, frame| key.copy_with(frame: frame.to_i) }
      return unless result
      keys, selected = result
      -> { commit(keys, selected.try(&.to_i), batch); nil }
    end

    private def commit(keys, selected, batch = nil)
      if @keys != keys
        @undo.shift if @undo.size >= 64
        @undo << Version.new(@keys, @selected, batch)
        @redo.clear
      end
      @keys = keys
      @selected = selected
    end

    def restore(back)
      from, to = back ? {@undo, @redo} : {@redo, @undo}
      version = from.pop? || return
      to << Version.new(@keys, @selected, version.batch)
      @keys, @selected = version.keys, version.selected
    end

    # A segment may start and end outside the visible range.
    def self.value_at(keys, start, frame)
      previous = 0
      value = start
      keys.each do |key|
        if key.frame > frame
          return value if key.step
          return value + (key.value - value) * ((frame - previous) / (key.frame - previous))
        end
        previous = key.frame
        value = key.value
      end
      value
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
  end

  class SoundMode
    @render_lanes = {} of String => PatchLane
    @render_control : String?

    private def render_curve_snapshot
      @render_lanes.reject { |_, lane| lane.keys.empty? }.transform_values(&.snapshot)
    end

    private def active_render_lane
      @render_control.try { |id| @render_lanes[id]? } if @render_options && !@hit_timeline && can_preview_patch?(mix: true)
    end

    private def setup_render_curves(commands)
      commands.register("sound.undo_render_curve", "Undo render curve edit", category: "Sound", mode: "sound",
        enabled: -> { !!active_render_lane.try(&.restorable?(true)) }) { restore_patch_lane(active_render_lane, true) }
      commands.register("sound.redo_render_curve", "Redo render curve edit", category: "Sound", mode: "sound",
        enabled: -> { !!active_render_lane.try(&.restorable?(false)) }) { restore_patch_lane(active_render_lane, false) }
    end

    private def render_curve_panel(gui, controls, limit, overview)
      return if controls.empty?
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
      default, low, high = control.values
      start = -> { @patch_values.fetch(id, default) }
      render_curve_graph(gui, id, lane, limit, start, low, high, overview)
      render_key_fields(gui, lane, limit, start.call, low, high)
    end

    private def render_key_fields(gui, lane, limit, start, low, high)
      key = lane.current
      if key && lane.keys.size > 1
        gui.row(gap: 5, shrink: 0, align: :center) do
          button(gui, "Previous", "previous-render-key") { lane.select_relative(-1); reveal_patch_frame(lane.selected) }
          gui.label("Key #{lane.keys.index!(key) + 1} of #{lane.keys.size}", size: 11, color: MUTED)
          button(gui, "Next", "next-render-key") { lane.select_relative(1); reveal_patch_frame(lane.selected) }
        end
      end
      at = input(gui, "Key frame", (key.try(&.frame) || 0).to_s) { }
      amount = input(gui, "Key value", (key.try(&.value) || start).to_s) { }
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Add key", "add-render-key") do
          lane.update(read_render_key(at, amount, limit.call, low, high, false))
          @notice = ""
          reveal_patch_frame(lane.selected)
        end
        if key
          button(gui, "Update", "update-render-key") do
            lane.update(read_render_key(at, amount, limit.call, low, high, key.step), key.frame)
            @notice = ""
            reveal_patch_frame(lane.selected)
          end
          button(gui, "Remove", "remove-render-key") { lane.remove; reveal_patch_frame(lane.selected) }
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
        patch_history_buttons(gui, lane, "render-key")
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

    private def render_curve_graph(gui, id, lane, limit, start, low, high, overview)
      graph = gui.panel(height: 112, shrink: 0, box: CARD)
      graph << U::Interactive.new
      graph << U::Semantics.new(:slider, "Click to add or drag a #{id} key", test_id: "sound-render-curve:#{id}")
      state = graph[U::Interactive].state
      drag = nil.as(PatchLane::Key?)
      original = nil.as(PatchLane::Key?)
      state.on(:pointer_down) do |event|
        next unless point = event.local_position
        original = nearby_render_key(lane, point, event.target_width, patch_window, low, high)
        drag = original || render_key_at(point, event.target_width, patch_window, low, high, false)
      end
      state.on(:pointer_move) do |event|
        if drag && (point = event.local_position)
          drag = render_key_at(point, event.target_width, patch_window, low, high, original.try(&.step) || false) || original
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
        paint_render_curve(canvas, width, height, lane, start.call, patch_window, low, high, original, drag)
        paint_render_playhead(canvas, width, height, patch_window)
      end
      gui.label(size: 11, color: MUTED) do
        if key = drag
          "Frame #{key.frame} · #{key.value.round(4)}"
        elsif overview.hovered?
          "Drag to zoom · Click to center"
        else
          render_curve_status(lane, render_axis(limit), patch_window, low, high)
        end
      end
    end

    private def render_curve_status(lane, limit, view, low, high)
      return "Enter a valid render length" if limit.zero?
      if (spacing = patch_spacing) && !view.snap(view.first, spacing)
        return "No grid line in view · Choose Free or zoom out"
      end
      if (last = lane.keys.last?) && last.frame >= limit
        return "Check the render limit · last key at #{last.frame}"
      end
      "#{view.first} – #{view.last} frames · #{low} – #{high}"
    end

    private def paint_render_playhead(canvas, width, height, view)
      return unless (position = @monitor.patch_playhead) && view.includes?(position)
      x = view.x(position, width)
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

    private def nearby_render_key(lane, point, width, view, low, high)
      best = 7.0 ** 2
      nearest = nil
      lane.keys.each do |key|
        next unless view.includes?(key.frame)
        x = view.x(key.frame, width)
        y = 6 + 100 * ((high - key.value) / (high - low))
        distance = (x - point[0]) ** 2 + (y - point[1]) ** 2
        if distance <= best
          best = distance
          nearest = key
        end
      end
      nearest
    end

    private def render_key_at(point, width, view, low, high, step)
      frame = patch_frame_at(point[0], width, view) || return
      value = high - ((point[1] - 6.0) / 100).clamp(0.0, 1.0) * (high - low)
      PatchLane::Key.new(frame.to_i, value.clamp(low, high), step)
    end

    private def paint_render_curve(canvas, width, height, lane, start, view, low, high, original, drag)
      return if width <= 12
      keys = lane.keys
      keys = (keys.reject { |k| k == original } << drag).sort_by!(&.frame) if drag
      w = width - 12.0
      h = height - 12.0
      paint_patch_grid(canvas, width, height, view)
      1.upto(3) { |i| quad(canvas, 6, 6 + i * h / 4, w, 1, TRACK) }
      curve = Garnet::Vector::Path.build do |path|
        y = 6 + h * (high - PatchLane.value_at(keys, start, view.first)) / (high - low)
        path.move_to(6, y)
        keys.each do |key|
          next unless view.first < key.frame <= view.last
          x = view.x(key.frame, width)
          path.line_to(x, y) if key.step
          y = 6 + h * (high - key.value) / (high - low)
          path.line_to(x, y)
        end
        finish = PatchLane.value_at(keys, start, view.last)
        path.line_to(width - 6.0, 6 + h * (high - finish) / (high - low))
      end
      canvas.stroke(curve, SIGNAL, Garnet::Vector::Stroke.new(width: 2))
      keys.each do |key|
        next unless view.includes?(key.frame)
        x = view.x(key.frame, width)
        y = 6 + h * (high - key.value) / (high - low)
        selected = drag ? key == drag : key.frame == lane.selected
        canvas.fill(Garnet::Vector::Path.circle(x, y, selected ? 5 : 3), selected ? PRIMARY : SIGNAL)
      end
    end
  end
end
