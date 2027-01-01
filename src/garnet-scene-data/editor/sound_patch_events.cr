module Garnet::Editor
  # A batch is shared by the history entries it creates. A later edit on
  # any participating lane must be undone before the batch can be undone.
  module PatchEventHistory
    def event_batch(back)
      (back ? undo : redo).last?.try(&.batch)
    end

    def restorable?(back)
      entry = (back ? undo : redo).last? || return false
      batch = entry.batch || return true
      batch.lanes.each_value.all? { |lane| batch.same?(lane.event_batch(back)) }
    end
  end

  class PatchEventBatch
    enum Action
      Copy
      Move
      Quantize
      Clear
    end

    getter source : PatchWindow
    getter target : PatchWindow
    getter lanes = {} of String => PatchLane | PatchHitLane

    def initialize(@source : PatchWindow, @target : PatchWindow, @action : Action, @spacing : Float64? = nil)
    end

    # Keep source indices while sorting so stepped segments and values
    # travel with their keys, including on overlapping moves.
    def arrange(events : Array(T), frames, maximum, & : T, Int64 -> T) forall T
      indices = frames.each_index.select { |i| source.includes?(frames[i]) }.to_a
      return if indices.empty?
      if @action.clear?
        # Both lanes are sorted and the passage is contiguous. Select the
        # following event, falling back to the preceding one at the end.
        remaining = events.dup
        remaining.delete_at(indices.first, indices.size)
        return {remaining, frames[indices.last + 1]? || (frames[indices.first - 1] if indices.first > 0)}
      end
      if @action.copy? && events.size + indices.size > maximum
        raise ArgumentError.new("Use up to #{maximum} events per lane")
      end
      times = indices.map { |i| frames[i] }
      moved = if spacing = @spacing
                source.quantize(times, spacing)
              else
                times.map { |frame| frame - source.first + target.first }
              end
      return if moved == times
      order = [] of Tuple(Int64, T)
      events.each_with_index do |event, i|
        order << {frames[i], event} if @action.copy? || !source.includes?(frames[i])
      end
      indices.each_with_index do |index, i|
        order << {moved[i], yield events[index], moved[i]}
      end
      order.sort_by!(&.first)
      order.each_cons_pair do |a, b|
        raise ArgumentError.new("An event already exists at frame #{a.first}") if a.first == b.first
      end
      {order.map(&.last), moved.first}
    end

    def apply(curves, hits, selected = nil)
      # Build all versions before publishing any of them, including undo.
      changes = [] of Proc(Nil)
      {curves, hits}.each do |tracks|
        tracks.each do |id, lane|
          next if selected && !selected.includes?(id)
          if apply = lane.plan_events(self)
            @lanes[id] = lane
            changes << apply
          end
        rescue error : ArgumentError
          raise ArgumentError.new("#{id} · #{error.message}")
        end
      end
      raise ArgumentError.new("No events to change in this passage") if changes.empty?
      changes.each(&.call)
    end
  end

  class SoundMode
    @show_patch_events = false
    @patch_event_lanes : Set(String)?

    private def setup_patch_events(commands)
      available = -> { !!(@patch_window && patch_view_bounds && !@patch_render_job && has_patch_lanes?) }
      commands.register("sound.patch_events", "Edit patch passage events", category: "Sound", mode: "sound",
        enabled: available) { toggle_patch_events }
      commands.register("sound.all_patch_event_lanes", "Include all lanes in passage edits", category: "Sound", mode: "sound",
        enabled: available) { select_all_patch_event_lanes }
      commands.register("sound.only_patch_event_lane", "Limit passage edits to the active lane", category: "Sound", mode: "sound",
        enabled: -> { available.call && !!current_patch_lane }) { only_patch_event_lane }
      commands.register("sound.toggle_patch_event_lane", "Toggle active lane in passage edits", category: "Sound", mode: "sound",
        enabled: -> { available.call && !!current_patch_lane && multiple_patch_lanes? && !sole_patch_event_lane?(current_patch_lane) }) { toggle_patch_event_lane(current_patch_lane.to_s) }
      commands.register("sound.duplicate_patch_events", "Duplicate passage events on included lanes", category: "Sound", mode: "sound",
        enabled: available) { run_patch_events("copy", patch_window.last + 1) }
      commands.register("sound.clear_patch_events", "Clear passage events on included lanes", category: "Sound", mode: "sound",
        enabled: available) { run_patch_events("clear") }
      commands.register("sound.quantize_patch_events", "Quantize passage events on included lanes", category: "Sound", mode: "sound",
        enabled: -> { available.call && !!patch_spacing }) { run_patch_events("quantize") }
    end

    private def has_patch_lanes?
      !!@footprint.try { |graph| !graph.lanes.empty? }
    end

    private def sole_patch_event_lane?(id)
      !!@patch_event_lanes.try { |selected| selected.size == 1 && selected.first == id }
    end

    private def patch_event_ids
      @footprint.try(&.lanes.map(&.id)) || [] of String
    end

    private def included_patch_lanes
      ids = patch_event_ids
      if selected = @patch_event_lanes
        ids.select! { |id| selected.includes?(id) }
      end
      ids
    end

    private def select_all_patch_event_lanes
      @patch_event_lanes = nil
      @seen = nil
    end

    private def only_patch_event_lane
      id = current_patch_lane || return
      @patch_event_lanes = multiple_patch_lanes? ? Set{id} : nil
      @seen = nil
    end

    private def toggle_patch_event_lane(id)
      ids = patch_event_ids
      return unless ids.includes?(id)
      selected = @patch_event_lanes.try(&.dup) || ids.to_set
      if selected.includes?(id)
        return if selected.size == 1
        selected.delete(id)
      else
        selected << id
      end
      @patch_event_lanes = selected.size == ids.size ? nil : selected
      @seen = nil
    end

    private def patch_event_scope
      selected = @patch_event_lanes || return "All lanes"
      return patch_track_title(selected.first) if selected.size == 1
      "#{selected.size} of #{patch_event_ids.size} lanes"
    end

    private def toggle_patch_events
      @show_patch_events = !@show_patch_events
      @seen = nil
    end

    private def patch_event_controls(gui, remember)
      if multiple_patch_lanes?
        gui.row(gap: 4, wrap: true, shrink: 0, align: :center) do
          button(gui, "All", "all-patch-event-lanes", @patch_event_lanes.nil?) { remember.call; select_all_patch_event_lanes }
          if current_patch_lane
            button(gui, "Only active", "only-patch-event-lane") { remember.call; only_patch_event_lane }
          end
          button(gui, "Choose tracks", "choose-patch-event-lanes", @show_patch_tracks) { remember.call; toggle_patch_tracks }
        end
      end
      gui.label("Edit · #{patch_event_scope}", size: 11, color: MUTED, shrink: 0)
      gui.row(gap: 4, wrap: true, shrink: 0, align: :center) do
        field = frame_field(gui, "Destination", patch_window.last + 1, "Patch")
        button(gui, "Copy", "copy-patch-events") { remember.call; run_patch_events("copy", field.buffer.text.strip.to_i64?) }
        button(gui, "Move", "move-patch-events") { remember.call; run_patch_events("move", field.buffer.text.strip.to_i64?) }
        if patch_spacing
          button(gui, "Quantize", "quantize-patch-events") { remember.call; run_patch_events("quantize") }
        end
        button(gui, "Clear events", "clear-patch-events") { remember.call; run_patch_events("clear") }
      end
    end

    private def run_patch_events(action, destination = nil)
      edit_patch_events(@reference.to_s, action, destination)
    rescue error : ArgumentError
      problem(error)
    end

    private def validate_patch_lanes(ids)
      selected = ids.to_set
      raise ArgumentError.new("Choose one or more distinct lanes") if selected.empty? || selected.size != ids.size
      live = patch_event_ids
      selected.each { |id| raise ArgumentError.new("Unknown live lane #{id}") unless live.includes?(id) }
      selected
    end

    def edit_patch_events(document : String, action : String, destination : Int64? = nil, lanes : Array(String)? = nil)
      axis = patch_view_axis(document)
      if !@patch_window || !@render_options || @patch_render_job
        raise ArgumentError.new("Select a patch passage before editing events")
      end
      limit = axis.call
      full = patch_extent(limit)
      source = patch_window(full)
      raise ArgumentError.new("Passage exceeds the render limit") if source.last >= limit
      batch = plan_patch_events(action, source, destination, limit)
      batch.apply(@render_lanes, @hit_lanes, lanes ? validate_patch_lanes(lanes) : @patch_event_lanes)
      set_patch_window(batch.target, full, keep_passage: true)
      unless batch.lanes.has_key?(current_patch_lane)
        select_patch_lane(document, batch.lanes.first_key)
      end
      @notice = ""
      @seen = nil
      patch_view_snapshot
    end

    private def plan_patch_events(action, source, destination, limit)
      case action
      when "copy", "move"
        unless destination && 0 <= destination <= limit - source.frames
          raise ArgumentError.new("Enter a destination frame from 0 to #{limit - source.frames}")
        end
        raise ArgumentError.new("Choose a different destination") if destination == source.first
        target = PatchWindow.new(destination, destination + source.frames - 1)
        PatchEventBatch.new(source, target, action == "copy" ? PatchEventBatch::Action::Copy : PatchEventBatch::Action::Move)
      when "quantize"
        raise ArgumentError.new("Quantize uses the current passage") if destination
        spacing = patch_spacing || raise ArgumentError.new("Choose a beat grid before quantizing")
        PatchEventBatch.new(source, source, :quantize, spacing)
      when "clear"
        raise ArgumentError.new("Clear uses the current passage") if destination
        PatchEventBatch.new(source, source, :clear)
      else
        raise ArgumentError.new("Choose copy, move, quantize or clear")
      end
    end

    private def patch_history_buttons(gui, lane, suffix)
      {true, false}.each do |back|
        action = back ? "Undo" : "Redo"
        batch = lane.event_batch(back)
        if lane.restorable?(back)
          label = batch && batch.lanes.size > 1 ? "#{action} #{batch.lanes.size} lanes" : action
          button(gui, label, "#{action.downcase}-#{suffix}") { restore_patch_lane(lane, back) }
        elsif batch
          patch_history_blocker(gui, batch, back, action)
        end
      end
    end

    private def patch_history_blocker(gui, batch, back, action)
      # A discarded redo branch or expired entry cannot be reached again.
      blocked = nil
      batch.lanes.each do |id, lane|
        next if batch.same?(lane.event_batch(back))
        history = back ? lane.undo : lane.redo
        return unless history.any? { |entry| batch.same?(entry.batch) }
        blocked ||= id
      end
      if id = blocked
        document = @reference.to_s
        button(gui, "Go to #{id} to #{action.downcase} first", "patch-history-#{action.downcase}") { select_patch_lane(document, id) }
      end
    end
  end
end
