module Garnet::Editor
  # Keep the seconds field verbatim (including incomplete input). The timeline
  # and scheduler share the same parser and duplicate-frame rule.
  class PatchHitLane
    private record Version, text : String, selected : Int64?
    getter frames = [] of Int64
    getter selected : Int64?
    getter text = ""
    getter error : String?
    getter undo = [] of Version
    getter redo = [] of Version

    def initialize(@name : String, @frames = [] of Int64)
      @selected = @frames.first?
      @text = seconds(@frames)
    end

    def snapshot
      {frames: @frames, selected: @selected, error: @error}
    end

    private def seconds(frames)
      frames.join(", ") { |frame| (frame / Audio::SAMPLE_RATE).to_s }
    end

    private def load(@text, selected)
      @frames = PatchRenderPreset.hit_frames(@name, @text, SoundTake::LIMIT)
      @selected = @frames.includes?(selected) ? selected : @frames.first?
      @error = nil
    rescue error : ArgumentError
      @error = error.message
      @frames = [] of Int64
      @selected = nil
    end

    def edit(text, selected = @selected)
      return if text == @text
      @undo.shift if @undo.size >= 64
      @undo << Version.new(@text, @selected)
      @redo.clear
      load(text, selected)
    end

    def restore(back)
      from, to = back ? {@undo, @redo} : {@redo, @undo}
      version = from.pop? || return
      to << Version.new(@text, @selected)
      load(version.text, version.selected)
    end

    def step(delta)
      return unless index = @frames.index(@selected)
      @selected = @frames[(index + delta) % @frames.size]
    end

    def remove
      return unless index = @frames.index(@selected)
      remaining = @frames.dup
      remaining.delete_at(index)
      edit(seconds(remaining), remaining[index]? || remaining.last?)
    end

    def place(frame : Int64, limit, old : Int64? = nil)
      if message = @error
        raise ArgumentError.new(message)
      end
      if old == frame && @frames.includes?(frame)
        @selected = frame
        return
      end
      raise ArgumentError.new("Enter a frame between 0 and #{limit - 1}") unless 0 <= frame < limit
      raise ArgumentError.new("A hit already exists at frame #{frame}") if @frames.includes?(frame)
      revised = @frames.reject { |hit| hit == old }
      raise ArgumentError.new("Too many hits for #{@name}") if revised.size >= Audio::PatchSource::MAX_HITS
      edit(seconds((revised << frame).sort!), frame)
    end
  end

  class SoundMode
    @hit_lanes = {} of String => PatchHitLane
    @hit_trigger : String?
    @hit_timeline = false
    @hit_division = 0
    @hit_bpm = 120

    private def active_hit_lane
      @hit_trigger.try { |id| @hit_lanes[id]? } if @render_options && @hit_timeline && can_preview_patch?(mix: true)
    end

    private def setup_patch_hits(commands)
      commands.register("sound.undo_patch_hits", "Undo timed trigger edit", category: "Sound", mode: "sound",
        enabled: -> { !!active_hit_lane.try(&.undo.last?) }) { restore_patch_lane(active_hit_lane, true) }
      commands.register("sound.redo_patch_hits", "Redo timed trigger edit", category: "Sound", mode: "sound",
        enabled: -> { !!active_hit_lane.try(&.redo.last?) }) { restore_patch_lane(active_hit_lane, false) }
      commands.register("sound.next_patch_hit", "Select next timed hit", category: "Sound", mode: "sound",
        enabled: -> { !!active_hit_lane.try { |lane| lane.frames.size > 1 } }) { active_hit_lane.try { |lane| lane.step(1); reveal_patch_frame(lane.selected) } }
      commands.register("sound.remove_patch_hit", "Remove selected timed hit", category: "Sound", mode: "sound",
        enabled: -> { !!active_hit_lane.try(&.selected) }) { active_hit_lane.try { |lane| lane.remove; reveal_patch_frame(lane.selected) } }
    end

    private def render_hits
      @hit_lanes.transform_values(&.text)
    end

    # Accessibility activation can invoke a button without blurring a field.
    private def remember_hit_fields(fields)
      fields.each { |id, field| @hit_lanes[id].edit(field.buffer.text) }
    end

    private def hit_panel(gui, triggers, duration, field, fields, &)
      id = @hit_trigger ||= triggers.first.id
      lane = @hit_lanes[id] ||= PatchHitLane.new(id)
      gui.row(gap: 4, wrap: true, shrink: 0, align: :center) do
        button(gui, "Hit timeline", "hit-timeline", @hit_timeline) do
          remember_hit_fields(fields)
          @hit_timeline = !@hit_timeline
          @seen = nil
        end
        triggers.each do |node|
          name = node.id
          button(gui, name, "hit-trigger:#{name}", name == id) do
            remember_hit_fields(fields)
            @hit_trigger = name
            @seen = nil
          end
        end
      end
      if @hit_timeline
        hit_grid(gui, fields)
        limit = -> { PatchLane.frame_count(field.buffer.text, duration) }
        hit_graph(gui, id, lane, limit)
        hit_controls(gui, lane, limit)
      else
        yield
      end
      fields[id] = input(gui, "Fire #{id} at", lane.text, max_bytes: 8192, caption: "Fire #{id} at · seconds, comma-separated") { |text| lane.edit(text) }
    end

    private def hit_grid(gui, fields)
      gui.row(gap: 4, wrap: true, shrink: 0, align: :center) do
        gui.label("Snap", size: 11, color: MUTED)
        {"Free", "Beat", "½", "⅓", "¼"}.each_with_index do |label, division|
          button(gui, label, "hit-grid:#{division}", @hit_division == division) do
            remember_hit_fields(fields)
            @hit_division = division
            @seen = nil
          end
        end
      end
      unless @hit_division.zero?
        slider(gui, "BPM", "hit-bpm", @hit_bpm, 30, 300, 1) { |value| @hit_bpm = value.round.to_i; @seen = nil }
      end
    end

    private def hit_controls(gui, lane, limit)
      gui.row(gap: 4, wrap: true, shrink: 0, align: :center) do
        button(gui, "Previous", "previous-hit") { lane.step(-1); reveal_patch_frame(lane.selected) }
        gui.label(size: 11, color: MUTED) { lane.selected.try { |hit| "Frame #{hit}" } || "No hit" }
        button(gui, "Next", "next-hit") { lane.step(1); reveal_patch_frame(lane.selected) }
      end
      at = input(gui, "Hit frame", lane.selected.to_s) { }
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Add hit", "add-hit") { lane.place(read_hit_frame(at), limit.call); reveal_patch_frame(lane.selected) }
        button(gui, "Move", "move-hit") do
          hit = lane.selected || raise ArgumentError.new("Select a hit first")
          lane.place(read_hit_frame(at), limit.call, hit)
          reveal_patch_frame(lane.selected)
        end
        button(gui, "Remove", "remove-hit") { lane.remove; reveal_patch_frame(lane.selected) }
        button(gui, "Undo", "undo-hit") { restore_patch_lane(lane, true) }
        button(gui, "Redo", "redo-hit") { restore_patch_lane(lane, false) }
        button(gui, "Clear hits", "clear-hits") { lane.edit(""); @seen = nil }
      end
    end

    private def read_hit_frame(field)
      field.buffer.text.strip.to_i64? || raise ArgumentError.new("Enter a whole number in Hit frame")
    end

    private def hit_spacing
      Audio::SAMPLE_RATE * 60.0 / (@hit_bpm * @hit_division) unless @hit_division.zero?
    end

    private def hit_frame_at(x, width, view)
      position = view.position(x, width)
      if spacing = hit_spacing
        return view.snap(position, spacing)
      end
      position.round.to_i64
    end

    private def nearby_hit(lane, x, width, view)
      nearest = nil
      distance = 6.0
      lane.frames.each do |hit|
        next unless view.includes?(hit)
        delta = (view.x(hit, width) - x).abs
        if delta <= distance
          distance = delta
          nearest = hit
        end
      end
      nearest
    end

    private def hit_graph(gui, id, lane, limit)
      overview = patch_navigation(gui, limit)
      graph = gui.panel(height: 48, shrink: 0, box: CARD)
      graph << U::Interactive.new
      graph << U::Semantics.new(:slider, "Click to add or drag a #{id} hit", test_id: "sound-hit-lane:#{id}")
      state = graph[U::Interactive].state
      drag = original = nil.as(Int64?)
      state.on(:pointer_down) do |event|
        next unless point = event.local_position
        width = event.target_width
        view = patch_window
        original = nearby_hit(lane, point[0], width, view)
        drag = original || hit_frame_at(point[0], width, view)
      end
      state.on(:pointer_move) do |event|
        if drag && (point = event.local_position)
          drag = hit_frame_at(point[0], event.target_width, patch_window) || original
        end
      end
      state.on(:pointer_cancel) { |_| drag = original = nil }
      state.on(:pointer_up) do |event|
        if frame = drag
          old = original
          drag = original = nil
          event.defer do
            begin
              if active_hit_lane.same?(lane)
                lane.place(frame, limit.call, old)
                @notice = ""
                @seen = nil
              end
            rescue error
              problem(error)
            end
            nil
          end
        end
      end
      graph << U::ContentPaint.new do |canvas, width, height|
        view = patch_window
        paint_hits(canvas, width, height, lane, view, render_axis(limit), original, drag)
        paint_render_playhead(canvas, width, height, view)
      end
      gui.label(size: 11, color: MUTED) do
        overview.hovered? ? "Drag to zoom · Click to center" : hit_status(id, lane, render_axis(limit), drag)
      end
    end

    private def hit_status(id, lane, limit, drag)
      return "Check the seconds list for #{id}" if lane.error
      return "Enter a valid render length" if limit.zero?
      return "Frame #{drag} · #{(drag / Audio::SAMPLE_RATE).round(5)} s" if drag
      if (last = lane.frames.last?) && last >= limit
        return "Check the render limit · last hit at #{last}"
      end
      view = patch_window
      if (spacing = hit_spacing) && !view.snap(view.first, spacing)
        return "No grid line in view · Choose Free or zoom out"
      end
      "#{view.first} – #{view.last} frames · #{lane.frames.size} #{lane.frames.size == 1 ? "hit" : "hits"}"
    end

    private def paint_hits(canvas, width, height, lane, view, limit, original, drag)
      return if width <= 12
      scale = view.scale(width)
      if limit <= view.last
        x = view.x({limit, view.first}.max, width)
        quad(canvas, x, 3, width - x, height - 6, TRACK)
      end
      if spacing = hit_spacing
        stride = {1, (5 / (spacing * scale)).ceil.to_i}.max
        i = ((view.first - 0.5) / (spacing * stride)).ceil.to_i * stride
        while (tick = (i * spacing).round) <= view.last
          inset = (i % @hit_division).zero? ? 4 : 13
          quad(canvas, view.x(tick, width), inset, 1, height - 2 * inset, TRACK)
          i += stride
        end
      else
        1.upto(3) { |i| quad(canvas, 6 + (width - 12) * i / 4, 4, 1, height - 8, TRACK) }
      end
      quad(canvas, 6, height - 9, width - 12, 1, MUTED)
      selected = drag || lane.selected
      lane.frames.each do |frame|
        next if frame == original || frame == selected
        next unless view.includes?(frame)
        x = view.x(frame, width)
        quad(canvas, x - 1, 14, 2, height - 22, SIGNAL)
        canvas.fill(Garnet::Vector::Path.circle(x, 14, 3), SIGNAL)
      end
      if selected && view.includes?(selected)
        x = view.x(selected, width)
        quad(canvas, x - 1, 10, 2, height - 18, PRIMARY)
        canvas.fill(Garnet::Vector::Path.circle(x, 10, 5), PRIMARY)
      end
    end
  end
end
