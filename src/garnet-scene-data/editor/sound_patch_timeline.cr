require "./sound_patch_tracks"
require "./sound_patch_events"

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

    # Round absolute ticks, not the spacing. Already-aligned boundaries
    # must stay put even when a beat falls between samples.
    def cover_grid(spacing, total)
      left = (first / spacing).round.to_i64
      left -= 1 if (left * spacing).round > first
      right = ((last + 1) / spacing).round.to_i64
      right += 1 if (right * spacing).round < last + 1
      PatchWindow.new((left * spacing).round.to_i64, {(right * spacing).round.to_i64, total}.min - 1)
    end

    def quantize(events, spacing)
      frames = events.map do |frame|
        next frame unless includes?(frame)
        snap(frame, spacing) || raise ArgumentError.new("No grid line in view · Zoom out or choose a finer grid")
      end
      if frames.uniq.size != frames.size
        raise ArgumentError.new("Two events would share a frame · Choose a finer grid")
      end
      frames
    end
  end

  class SoundMode
    @patch_window : PatchWindow?
    @patch_axis : Proc(Int32)?
    @editing_patch_frames = false
    @show_patch_grid = false
    @patch_bpm = 120
    @patch_division = 0

    private def patch_extent(limit = @patch_axis.try { |axis| render_axis(axis) } || 0)
      last = {0_i64, limit.to_i64 - 1}.max
      @hit_lanes.each_value { |lane| last = {last, lane.frames.last? || 0_i64}.max }
      @render_lanes.each_value { |lane| last = {last, lane.keys.last?.try(&.frame.to_i64) || 0_i64}.max }
      PatchWindow.new(0_i64, last)
    end

    private def patch_window(full = patch_extent)
      view = @patch_window || return full
      view.centered(view.first + view.frames // 2, view.frames, full.frames)
    end

    private def patch_view_bounds
      return unless @render_options && @patch_axis && can_preview_patch?(mix: true)
      full = patch_extent
      view = patch_window(full)
      {first: view.first, last: view.last, total: full.frames}
    end

    private def patch_view_snapshot
      bounds = patch_view_bounds || return
      lane = if @hit_timeline
               @hit_trigger.try { |id| {kind: "trigger", id: id} }
             else
               @render_control.try { |id| {kind: "parameter", id: id} }
             end
      bounds.merge({bpm: @patch_bpm, division: @patch_division, lane: lane, event_lanes: included_patch_lanes, passage: !!@patch_window})
    end

    private def setup_patch_timeline(commands)
      setup_patch_tracks(commands)
      setup_patch_events(commands)
      commands.register("sound.snap_patch_view", "Expand patch passage to grid", category: "Sound", mode: "sound",
        enabled: -> { !!(@patch_window && patch_spacing && patch_view_bounds) }) { snap_patch_view }
      commands.register("sound.quantize_patch_lane", "Quantize visible events in active patch lane", category: "Sound", mode: "sound",
        enabled: -> { !!(patch_spacing && patch_view_bounds && (active_hit_lane || active_render_lane)) }) { quantize_patch_lane }
      commands.register("sound.patch_frames", "Enter patch timeline In and Out frames", category: "Sound", mode: "sound",
        enabled: -> { can_preview_patch?(mix: true) }) { edit_patch_frames }
      commands.register("sound.show_playing_patch_view", "Show playing patch passage", category: "Sound", mode: "sound",
        enabled: -> { !!playing_patch_window }) { show_playing_patch_window }
      commands.register("sound.zoom_patch_in", "Zoom into patch timeline", category: "Sound", mode: "sound",
        enabled: -> { !!patch_view_bounds.try { |view| view[:last] - view[:first] > 1 } }) { zoom_patch(true) }
      commands.register("sound.zoom_patch_out", "Zoom out of patch timeline", category: "Sound", mode: "sound",
        enabled: -> { !!patch_view_bounds.try { |view| view[:last] - view[:first] + 1 < view[:total] } }) { zoom_patch(false) }
      commands.register("sound.fit_patch", "Fit entire patch timeline", category: "Sound", mode: "sound",
        enabled: -> { !!(@patch_window && patch_view_bounds) }) { fit_patch_window }
      commands.register("sound.pan_patch_left", "Show earlier patch frames", category: "Sound", mode: "sound",
        enabled: -> { !!patch_view_bounds.try { |view| view[:first] > 0 } }) { pan_patch_window(-1) }
      commands.register("sound.pan_patch_right", "Show later patch frames", category: "Sound", mode: "sound",
        enabled: -> { !!patch_view_bounds.try { |view| view[:last] + 1 < view[:total] } }) { pan_patch_window(1) }
    end

    private def edit_patch_frames
      reset_audition(current)
      @render_options = true
      @editing_patch_frames = true
      @seen = nil
    end

    private def patch_view_axis(document)
      file = current
      unless file && file.reference == document && file.kind == "soundpatch"
        raise ArgumentError.new("Select the requested document as the open patch first")
      end
      raise ArgumentError.new("Patch timeline unavailable during recording or rendering") unless can_preview_patch?(mix: true)
      reset_audition(file)
      axis = @patch_axis
      return axis if @render_options && axis
      patch = Audio::SoundPatch.from_json(file.document.tree)
      frames = PatchLane.frame_count(render_limit(patch), patch.duration)
      -> { frames }
    end

    def set_patch_grid(document : String, bpm : Int64, division : Int64)
      raise ArgumentError.new("Use 30 to 300 BPM") unless 30 <= bpm <= 300
      raise ArgumentError.new("Use 0 for Free or 1 to 4 divisions per beat") unless 0 <= division <= 4
      @patch_axis = patch_view_axis(document)
      @render_options = @show_patch_grid = true
      @patch_bpm = bpm.to_i
      @patch_division = division.to_i
      @seen = nil
      patch_view_snapshot
    end

    # The inspector and MCP use the same exclusive Out convention as takes.
    # Convert once to the inclusive endpoints used by graph hit testing.
    def set_patch_view(document : String, first : Int64, limit : Int64)
      axis = patch_view_axis(document)
      full = patch_extent(axis.call)
      unless 0 <= first < limit <= full.frames
        raise ArgumentError.new("Use 0 ≤ In < Out ≤ #{full.frames}")
      end
      @patch_axis = axis
      @render_options = true
      set_patch_window(PatchWindow.new(first, limit - 1), full)
      @seen = nil
      patch_view_snapshot
    end

    private def set_patch_window(view, full, *, keep_passage = false)
      @seen = nil if @editing_patch_frames || @show_patch_events || @monitor.patch_preview.try { |preview| preview.passage || preview.comparison }
      @patch_window = view == full && !keep_passage ? nil : view
      @editing_patch_frames = false
    end

    private def fit_patch_window
      full = patch_extent
      set_patch_window(full, full)
    end

    private def snap_patch_view
      spacing = patch_spacing || return
      full = patch_extent
      # Snapping both ends to the patch edges should still allow Loop view.
      set_patch_window(patch_window(full).cover_grid(spacing, full.frames), full, keep_passage: true)
    end

    private def quantize_patch_lane
      lane = active_hit_lane || active_render_lane || return
      spacing = patch_spacing || return
      lane.quantize(patch_window, spacing)
      @notice = ""
      @seen = nil
    rescue error : ArgumentError
      problem(error)
    end

    private def pan_patch_window(direction)
      full = patch_extent
      set_patch_window(patch_window(full).pan(direction, full.frames), full)
    end

    private def playing_patch_window
      return unless preview = @monitor.patch_preview
      return unless (preview.passage || preview.comparison) && patch_view_bounds
      view = PatchWindow.new(preview.first, preview.first + preview.frames - 1)
      view if view.last < patch_extent.frames && (!@patch_window || view != patch_window)
    end

    private def show_playing_patch_window
      if view = playing_patch_window
        set_patch_window(view, patch_extent, keep_passage: true)
      end
    end

    private def zoom_patch(inward)
      selected = active_hit_lane.try(&.selected) || active_render_lane.try(&.selected)
      full = patch_extent
      view = patch_window(full).zoom(inward, selected, full.frames)
      set_patch_window(view, full)
    end

    private def restore_patch_lane(lane, back)
      return unless lane && lane.restorable?(back)
      if batch = lane.event_batch(back)
        batch.lanes.each_value(&.restore(back))
        set_patch_window(back ? batch.source : batch.target, patch_extent, keep_passage: true)
        @notice = ""
        @seen = nil
      else
        lane.restore(back)
        reveal_patch_frame(lane.selected)
      end
    end

    private def reveal_patch_frame(frame)
      if frame && @patch_window
        view = patch_window
        @patch_window = view.centered(frame.to_i64, view.frames, patch_extent.frames) unless view.includes?(frame)
      end
      @seen = nil
    end

    private def patch_grid_controls(gui, duration, fields, has_lane)
      remember = remember_render_inputs(duration, fields)
      gui.row(gap: 4, wrap: true, shrink: 0, align: :center) do
        gui.label("Snap", size: 11, color: MUTED)
        {"Free", "Beat", "½", "⅓", "¼"}.each_with_index do |label, division|
          button(gui, label, "hit-grid:#{division}", @patch_division == division) do
            remember.call
            @patch_division = division
            @seen = nil
          end
        end
      end
      unless @patch_division.zero?
        slider(gui, "BPM", "hit-bpm", @patch_bpm, 30, 300, 1) { |value| @patch_bpm = value.round.to_i; @seen = nil }
        gui.row(gap: 4, wrap: true, shrink: 0) do
          if @patch_window
            button(gui, "Expand to grid", "snap-patch-view") { remember.call; snap_patch_view }
          end
          if has_lane
            button(gui, "Quantize visible", "quantize-patch-lane") { remember.call; quantize_patch_lane }
          end
        end
      end
    end

    private def patch_spacing
      Audio::SAMPLE_RATE * 60.0 / (@patch_bpm * @patch_division) unless @patch_division.zero?
    end

    private def patch_frame_at(x, width, view)
      position = view.position(x, width)
      if spacing = patch_spacing
        return view.snap(position, spacing)
      end
      position.round.to_i64
    end

    private def paint_patch_grid(canvas, width, height, view)
      scale = view.scale(width)
      if spacing = patch_spacing
        stride = {1, (5 / (spacing * scale)).ceil.to_i}.max
        i = ((view.first - 0.5) / (spacing * stride)).ceil.to_i * stride
        while (tick = (i * spacing).round) <= view.last
          inset = (i % @patch_division).zero? ? 4 : 13
          quad(canvas, view.x(tick, width), inset, 1, height - 2 * inset, TRACK)
          i += stride
        end
      else
        1.upto(3) { |i| quad(canvas, 6 + (width - 12) * i / 4, 4, 1, height - 8, TRACK) }
      end
    end

    private def patch_navigation(gui, limit, remember)
      @patch_axis = limit
      overview = U::Interactive.new
      gui.row(gap: 4, align: :center, shrink: 0, wrap: true) do
        button(gui, "−", "zoom-patch-out") { zoom_patch(false) }
        strip = gui.panel(height: 22, grow: 1, min_width: 32, box: CARD)
        strip << U::Semantics.new(:slider, "Drag to zoom or click to center the patch timeline", test_id: "sound-patch-overview")
        strip << overview
        patch_overview(strip)
        button(gui, "+", "zoom-patch-in") { zoom_patch(true) }
        button(gui, "Fit", "fit-patch") { fit_patch_window }
        if multiple_patch_lanes?
          button(gui, "Tracks", "patch-tracks", @show_patch_tracks) { remember.call; toggle_patch_tracks }
        end
        button(gui, "Frames…", "patch-frames", @editing_patch_frames) { edit_patch_frames }
        unless @hit_timeline
          label = @show_patch_grid || @patch_division.zero? ? "Grid" : "Grid · #{@patch_bpm} BPM"
          button(gui, label, "patch-grid", @show_patch_grid || !@patch_division.zero?) { remember.call; @show_patch_grid = !@show_patch_grid; @seen = nil }
        end
      end
      patch_frame_controls(gui) if @editing_patch_frames
      patch_track_rows(gui, limit, remember) if @show_patch_tracks && multiple_patch_lanes?
      if playing_patch_window
        button(gui, "Show playing passage", "show-playing-patch-view") { show_playing_patch_window }
      end
      overview.state
    end

    private def patch_frame_controls(gui)
      document = @reference.to_s
      view = patch_window
      hint = "Frames · Out exclusive"
      gui.row(gap: 5, align: :center, shrink: 0, wrap: true) do
        first = frame_field(gui, "In", view.first, "Patch")
        limit = frame_field(gui, "Out", view.last + 1, "Patch")
        button(gui, "Set range", "set-patch-range", true) do
          start = first.buffer.text.strip.to_i64?
          stop = limit.buffer.text.strip.to_i64?
          raise ArgumentError.new("Enter whole frame numbers") unless start && stop
          set_patch_view(document, start, stop)
        rescue ex : ArgumentError
          hint = ex.message || "Invalid range"
        end
        button(gui, "Cancel", "cancel-patch-range") { @editing_patch_frames = false; @seen = nil }
      end
      gui.label(size: 11, color: PRIMARY, shrink: 0) { hint }
    end

    private def patch_overview(strip)
      selection = range_input(strip, -> { patch_extent }, nil) do |region, frame|
        full = patch_extent
        view = patch_window(full)
        if region && region.limit - region.first > 1
          set_patch_window(PatchWindow.new(region.first, region.limit - 1), full)
        elsif view != full
          set_patch_window(view.centered(frame, view.frames, full.frames), full)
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
        if (frame = @monitor.patch_playhead) && full.includes?(frame)
          quad(canvas, frame * scale, 0, 1, height, PRIMARY)
        end
      end
    end
  end
end
