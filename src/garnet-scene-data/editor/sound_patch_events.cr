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
    getter source : PatchWindow
    getter target : PatchWindow
    getter lanes = {} of String => PatchLane | PatchHitLane

    def initialize(@source : PatchWindow, @target : PatchWindow, @copy : Bool, @spacing : Float64? = nil)
    end

    # Keep source indices while sorting so stepped segments and values
    # travel with their keys, including on overlapping moves.
    def arrange(events : Array(T), frames, maximum, & : T, Int64 -> T) forall T
      indices = frames.each_index.select { |i| source.includes?(frames[i]) }.to_a
      return if indices.empty?
      if @copy && events.size + indices.size > maximum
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
        order << {frames[i], event} if @copy || !source.includes?(frames[i])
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

    def apply(curves, hits)
      # Build all versions before publishing any of them, including undo.
      changes = [] of Proc(Nil)
      {curves, hits}.each do |tracks|
        tracks.each do |id, lane|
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

    private def setup_patch_events(commands)
      available = -> { !!(@patch_window && patch_view_snapshot && !@patch_render_job) }
      commands.register("sound.patch_events", "Edit passage events on all patch lanes", category: "Sound", mode: "sound",
        enabled: available) { toggle_patch_events }
      commands.register("sound.duplicate_patch_events", "Duplicate passage events on all patch lanes", category: "Sound", mode: "sound",
        enabled: available) { run_patch_events("copy", patch_window.last + 1) }
      commands.register("sound.quantize_patch_events", "Quantize passage events on all patch lanes", category: "Sound", mode: "sound",
        enabled: -> { available.call && !!patch_spacing }) { run_patch_events("quantize") }
    end

    private def toggle_patch_events
      @show_patch_events = !@show_patch_events
      @seen = nil
    end

    private def patch_event_controls(gui, remember)
      gui.label("All lanes · hits and keys in view", size: 11, color: MUTED, shrink: 0)
      gui.row(gap: 4, wrap: true, shrink: 0, align: :center) do
        field = frame_field(gui, "Destination", patch_window.last + 1, "Patch")
        button(gui, "Copy", "copy-patch-events") { remember.call; run_patch_events("copy", field.buffer.text.strip.to_i64?) }
        button(gui, "Move", "move-patch-events") { remember.call; run_patch_events("move", field.buffer.text.strip.to_i64?) }
        if patch_spacing
          button(gui, "Quantize all", "quantize-patch-events") { remember.call; run_patch_events("quantize") }
        end
      end
    end

    private def run_patch_events(action, destination = nil)
      edit_patch_events(@reference.to_s, action, destination)
    rescue error : ArgumentError
      problem(error)
    end

    def edit_patch_events(document : String, action : String, destination : Int64? = nil)
      axis = patch_view_axis(document)
      if !@patch_window || !@render_options || @patch_render_job
        raise ArgumentError.new("Select a patch passage before editing events")
      end
      limit = axis.call
      full = patch_extent(limit)
      source = patch_window(full)
      raise ArgumentError.new("Passage exceeds the render limit") if source.last >= limit
      batch = plan_patch_events(action, source, destination, limit)
      batch.apply(@render_lanes, @hit_lanes)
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
        PatchEventBatch.new(source, target, action == "copy")
      when "quantize"
        raise ArgumentError.new("Quantize uses the current passage") if destination
        spacing = patch_spacing || raise ArgumentError.new("Choose a beat grid before quantizing")
        PatchEventBatch.new(source, source, false, spacing)
      else
        raise ArgumentError.new("Choose copy, move or quantize")
      end
    end

    private def patch_history_buttons(gui, lane, suffix)
      {true, false}.each do |back|
        action = back ? "Undo" : "Redo"
        batch = lane.event_batch(back)
        if lane.restorable?(back)
          label = batch ? "#{action} all lanes" : action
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
