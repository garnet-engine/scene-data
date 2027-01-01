module Garnet::Editor
  class SoundMode
    @show_patch_tracks = false
    TRACKS_PER_PAGE = 4

    private def multiple_patch_lanes?
      !!@footprint.try { |graph| graph.lanes.size > 1 }
    end

    private def setup_patch_tracks(commands)
      available = -> { multiple_patch_lanes? && can_preview_patch?(mix: true) }
      commands.register("sound.patch_tracks", "Compare patch tracks", category: "Sound", mode: "sound",
        enabled: available) { toggle_patch_tracks }
      commands.register("sound.next_patch_lane", "Select next patch lane", category: "Sound", mode: "sound",
        enabled: available) { step_patch_lane(1) }
      commands.register("sound.previous_patch_lane", "Select previous patch lane", category: "Sound", mode: "sound",
        enabled: available) { step_patch_lane(-1) }
    end

    private def toggle_patch_tracks
      @show_patch_tracks = !(@show_patch_tracks && @render_options)
      @render_options = true
      @seen = nil
    end

    private def current_patch_lane
      @hit_timeline ? @hit_trigger : @render_control
    end

    private def step_patch_lane(delta)
      lanes = @footprint.try(&.lanes) || return
      return if lanes.empty?
      index = lanes.index { |node| node.id == current_patch_lane }
      index ||= delta > 0 ? -1 : 0
      select_patch_lane(@reference.to_s, lanes[(index + delta) % lanes.size].id)
    end

    def select_patch_lane(document : String, id : String)
      # Revalidate against the current program even between editor frames.
      axis = patch_view_axis(document)
      node = @footprint.try(&.lanes.find { |lane| lane.id == id })
      raise ArgumentError.new("Select a live patch parameter or trigger") unless node
      @patch_axis = axis
      @render_options = true
      @hit_timeline = node.live_trigger?
      if @hit_timeline
        @hit_trigger = id
        @hit_lanes[id] ||= PatchHitLane.new(id)
      else
        @render_control = id
        @render_lanes[id] ||= PatchLane.new
      end
      @seen = nil
      patch_view_snapshot
    end

    # Keep the active lane on screen when a command changes selection.
    # Each plot uses the full editor width so times line up vertically.
    private def patch_track_rows(gui, limit, remember)
      lanes = @footprint.try(&.lanes) || return
      selected = current_patch_lane
      first = ((lanes.index { |node| node.id == selected } || 0) // TRACKS_PER_PAGE) * TRACKS_PER_PAGE
      visible = lanes[first, TRACKS_PER_PAGE]
      document = @reference.to_s
      choose = ->(id : String) do
        begin
          remember.call
          select_patch_lane(document, id)
        rescue error
          problem(error)
        end
        nil
      end
      if lanes.size > TRACKS_PER_PAGE
        gui.row(gap: 5, align: :center, shrink: 0) do
          gui.label("Tracks #{first + 1}–#{first + visible.size} of #{lanes.size}", size: 11, color: MUTED)
          if first > 0
            button(gui, "Earlier", "earlier-patch-tracks") { choose.call(lanes[first - TRACKS_PER_PAGE].id) }
          end
          if later = lanes[first + TRACKS_PER_PAGE]?
            button(gui, "Later", "later-patch-tracks") { choose.call(later.id) }
          end
        end
      end
      visible.each do |node|
        patch_track_row(gui, node, limit, node.id == selected, choose, remember)
      end
    end

    private def patch_track_title(id)
      current.try(&.document.tree["nodes"][id]?.try(&.["title"]?).try(&.as_s)) || id
    end

    private def track_detail(lane : PatchHitLane)
      return "Check times" if lane.error
      lane.frames.size == 1 ? "1 hit" : "#{lane.frames.size} hits"
    end

    private def track_detail(lane : PatchLane)
      lane.keys.size == 1 ? "1 key" : "#{lane.keys.size} keys"
    end

    private def patch_track_header(gui, id, title, lane, selected, remember)
      color = selected ? PRIMARY : MUTED
      gui.row(gap: 5, align: :center, shrink: 0) do
        if @show_patch_events && @patch_window && sole_patch_event_lane?(id)
          gui.label("Only lane", size: 11, color: PRIMARY, shrink: 0)
        elsif @show_patch_events && @patch_window
          included = @patch_event_lanes.nil? || !!@patch_event_lanes.try(&.includes?(id))
          button(gui, included ? "Included" : "Include", "patch-event-lane:#{id}", included) do
            remember.call
            toggle_patch_event_lane(id)
          end
        end
        gui.label(size: 11, color: color) { "#{title} · #{track_detail(lane)}" }
      end
    end

    private def patch_track_row(gui, node, limit, selected, choose, remember)
      id = node.id
      # An empty comparison row must not create a lane in a render preset.
      lane = node.live_trigger? ? (@hit_lanes[id]? || PatchHitLane.new(id)) : (@render_lanes[id]? || PatchLane.new)
      title = patch_track_title(id)
      patch_track_header(gui, id, title, lane, selected, remember)
      plot = gui.panel(height: 38, shrink: 0, box: CARD)
      plot << U::Semantics.new(:button, "Edit #{title} (#{id})", test_id: "sound-patch-track:#{id}")
      plot << U::Interactive.new
      state = plot[U::Interactive].state
      state.on(:click) do |event|
        event.defer { choose.call(id) }
      end
      plot << U::ContentPaint.new do |canvas, width, height|
        view = patch_window
        if lane.is_a?(PatchHitLane)
          paint_hits(canvas, width, height, lane, view, render_axis(limit), nil, nil)
        else
          default, low, high = node.values
          paint_render_curve(canvas, width, height, lane, @patch_values.fetch(id, default), view, low, high, nil, nil)
        end
        paint_render_playhead(canvas, width, height, view)
        quad(canvas, 0, 0, 2, height, selected ? PRIMARY : MUTED) if selected || state.hovered?
      end
    end
  end
end
