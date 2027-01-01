module Garnet::Editor
  # Endpoints are both editable sample frames. Do the time arithmetic before
  # converting to pixels so adjacent frames stay distinct in a long patch.
  record PatchWindow, first : Int64, last : Int64 do
    def frames
      last - first + 1
    end

    def includes?(frame)
      first <= frame <= last
    end

    def scale(width)
      (width - 12.0) / {1_i64, last - first}.max
    end

    def x(frame, width)
      6 + (frame - first) * scale(width)
    end

    def position(x, width)
      fraction = ((x - 6.0) / {width - 12, 1}.max).clamp(0.0, 1.0)
      first + fraction * (last - first)
    end

    def centered(frame, size, total)
      size = {size, total}.min
      left = (frame - size // 2).clamp(0_i64, total - size)
      PatchWindow.new(left, left + size - 1)
    end

    def zoom(inward, selected, total)
      anchor = selected && includes?(selected) ? selected.to_i64 : first + frames // 2
      size = inward ? {(frames + 1) // 2, 2_i64}.max : frames * 2
      centered(anchor, size, total)
    end

    def pan(direction, total)
      step = {frames // 2, 1_i64}.max
      centered(first + frames // 2 + direction * step, frames, total)
    end

    def snap(position, spacing)
      # Beat zero belongs to the patch, even when it is outside this view.
      first_tick = (first / spacing).floor.to_i64
      first_tick += 1 if (first_tick * spacing).round < first
      last_tick = (last / spacing).ceil.to_i64
      last_tick -= 1 if (last_tick * spacing).round > last
      return if first_tick > last_tick
      tick = (position / spacing).round.to_i64.clamp(first_tick, last_tick)
      (tick * spacing).round.to_i64
    end
  end

  class SoundMode
    @patch_window : PatchWindow?
    @patch_axis : Proc(Int32)?

    private def patch_extent
      limit = @patch_axis.try { |axis| render_axis(axis) } || 0
      last = {0_i64, limit.to_i64 - 1}.max
      @hit_lanes.each_value { |lane| last = {last, lane.frames.last? || 0_i64}.max }
      @render_lanes.each_value { |lane| last = {last, lane.keys.last?.try(&.frame.to_i64) || 0_i64}.max }
      PatchWindow.new(0_i64, last)
    end

    private def patch_window(full = patch_extent)
      view = @patch_window || return full
      view.centered(view.first + view.frames // 2, view.frames, full.frames)
    end

    private def patch_view_snapshot
      return unless active_hit_lane || active_render_lane
      full = patch_extent
      view = patch_window(full)
      {first: view.first, last: view.last, total: full.frames}
    end

    private def setup_patch_timeline(commands)
      commands.register("sound.zoom_patch_in", "Zoom into patch timeline", category: "Sound", mode: "sound",
        enabled: -> { !!patch_view_snapshot.try { |view| view[:last] - view[:first] > 1 } }) { zoom_patch(true) }
      commands.register("sound.zoom_patch_out", "Zoom out of patch timeline", category: "Sound", mode: "sound",
        enabled: -> { !!patch_view_snapshot.try { |view| view[:last] - view[:first] + 1 < view[:total] } }) { zoom_patch(false) }
      commands.register("sound.fit_patch", "Fit entire patch timeline", category: "Sound", mode: "sound",
        enabled: -> { !!(@patch_window && patch_view_snapshot) }) { @patch_window = nil }
      commands.register("sound.pan_patch_left", "Show earlier patch frames", category: "Sound", mode: "sound",
        enabled: -> { !!patch_view_snapshot.try { |view| view[:first] > 0 } }) { @patch_window = patch_window.pan(-1, patch_extent.frames) }
      commands.register("sound.pan_patch_right", "Show later patch frames", category: "Sound", mode: "sound",
        enabled: -> { !!patch_view_snapshot.try { |view| view[:last] + 1 < view[:total] } }) { @patch_window = patch_window.pan(1, patch_extent.frames) }
    end

    private def zoom_patch(inward)
      selected = active_hit_lane.try(&.selected) || active_render_lane.try(&.selected)
      full = patch_extent
      view = patch_window(full).zoom(inward, selected, full.frames)
      @patch_window = view == full ? nil : view
    end

    private def restore_patch_lane(lane, back)
      return unless lane
      lane.restore(back)
      reveal_patch_frame(lane.selected)
    end

    private def reveal_patch_frame(frame)
      if frame && @patch_window
        view = patch_window
        @patch_window = view.centered(frame.to_i64, view.frames, patch_extent.frames) unless view.includes?(frame)
      end
      @seen = nil
    end

    private def patch_navigation(gui, limit)
      @patch_axis = limit
      overview = U::Interactive.new
      gui.row(gap: 4, align: :center, shrink: 0) do
        button(gui, "−", "zoom-patch-out") { zoom_patch(false) }
        strip = gui.panel(height: 22, grow: 1, min_width: 32, box: CARD)
        strip << U::Semantics.new(:slider, "Drag to zoom or click to center the patch timeline", test_id: "sound-patch-overview")
        strip << overview
        patch_overview(strip)
        button(gui, "+", "zoom-patch-in") { zoom_patch(true) }
        button(gui, "Fit", "fit-patch") { @patch_window = nil }
      end
      overview.state
    end

    private def patch_overview(strip)
      selection = range_input(strip, -> { patch_extent }, nil) do |region, frame|
        full = patch_extent
        view = patch_window(full)
        if region && region.limit - region.first > 1
          @patch_window = PatchWindow.new(region.first, region.limit - 1)
        elsif view != full
          @patch_window = view.centered(frame, view.frames, full.frames)
        end
      end
      strip << U::ContentPaint.new do |canvas, width, height|
        full = patch_extent
        view = patch_window(full)
        drag = selection.call
        first = drag.try(&.first) || view.first
        limit = drag.try(&.limit) || view.last + 1
        scale = width.to_f64 / full.frames
        left = first * scale
        quad(canvas, left, 0, {(limit - first) * scale, 1.0}.max, height, TRACK)
        1.upto(7) { |i| quad(canvas, width * i / 8, height / 2 - 1, 1, 3, MUTED) }
        @render_lanes.each_value do |lane|
          lane.keys.each { |key| quad(canvas, key.frame * scale, 3, 1, 6, SIGNAL) }
        end
        @hit_lanes.each_value do |lane|
          lane.frames.each { |frame| quad(canvas, frame * scale, height - 9, 1, 6, PRIMARY) }
        end
        quad(canvas, left, 0, 1, height, MUTED)
        quad(canvas, {limit * scale - 1, left}.max, 0, 1, height, MUTED)
        if @monitor.patch_preview.try(&.kind) == "options" && (frame = @monitor.patch_preview_position) && full.includes?(frame)
          quad(canvas, frame * scale, 0, 1, height, PRIMARY)
        end
      end
    end
  end
end
