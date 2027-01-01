require "./sound_patch_comparison"

module Garnet::Editor
  class SoundMode
    # Transfer the lane objects together. Their histories share batch entries
    # across tracks, and a serialized preset cannot represent unfinished input.
    private record PatchDraft,
      values : Hash(String, Float64), seconds : String?, stream : Bool,
      hits : Hash(String, PatchHitLane), curves : Hash(String, PatchLane),
      trigger : String?, control : String?, hit_timeline : Bool,
      window : PatchWindow?, event_lanes : Set(String)?, bpm : Int32, division : Int32,
      options : Bool, tracks : Bool, events : Bool, grid : Bool

    # The active slot lives in the inspector. No widgets, audio buffers or
    # closures over an old document belong in a parked draft.
    private class PatchDrafts
      LIMIT = 8
      @slots = [nil] of PatchDraft?
      getter index = 0
      @reference : Int32?

      def reference
        @reference || (@index.zero? ? 1 : @index - 1)
      end

      def snapshot
        {number: @index + 1, count: size, limit: LIMIT, comparison_reference: (reference + 1 if size > 1)}
      end

      def next_reference
        candidate = (reference + 1) % size
        @reference = candidate == @index ? (candidate + 1) % size : candidate
      end

      def comparison_draft
        @slots[reference] || raise "Choose another draft to compare"
      end

      def size
        @slots.size
      end

      def park(draft)
        @slots[@index] = draft
      end

      def take(index = @index)
        @reference = nil if index != @index
        @index = index
        draft = @slots[@index] || raise "Cannot resume the active patch draft"
        @slots[@index] = nil
        draft
      end

      # At capacity keep the original next to its new variation, even
      # when the designer is branching from the first slot.
      def replacement
        return if size < LIMIT
        @index.zero? ? size - 1 : 0
      end

      def append(draft)
        @reference = nil
        park(draft)
        if discard = replacement
          @slots.delete_at(discard)
          @index -= 1 if discard < @index
        end
        @index += 1
        @slots.insert(@index, nil)
      end
    end

    PARKED_PATCH_LIMIT = 8
    @parked_patches = {} of String => Tuple(UInt64, PatchDrafts)
    @drafts = PatchDrafts.new
    @flush_patch_inputs : Proc(Nil)?

    # Palette and MCP actions can bypass blur. Only commit text changed
    # since this inspector was built, so an old field cannot undo a later
    # timeline edit made between frames.
    private def track_patch_inputs(duration, fields)
      initial = duration.buffer.text
      times = fields.transform_values(&.buffer.text)
      @flush_patch_inputs = -> {
        @render_seconds = duration.buffer.text if duration.buffer.text != initial
        fields.each do |id, field|
          @hit_lanes[id].edit(field.buffer.text) if field.buffer.text != times[id]
        end
        nil
      }
    end

    private def current_patch_draft
      @flush_patch_inputs.try(&.call)
      @flush_patch_inputs = nil
      PatchDraft.new(@patch_values, @render_seconds, @stream_all, @hit_lanes, @render_lanes,
        @hit_trigger, @render_control, @hit_timeline, @patch_window, @patch_event_lanes,
        @patch_bpm, @patch_division, @render_options, @show_patch_tracks, @show_patch_events, @show_patch_grid)
    end

    private def park_patch_drafts
      stamp = @signal_stamp || return
      id = @reference || return
      @drafts.park(current_patch_draft)
      @parked_patches[id] = {stamp, @drafts}
      @signal_stamp = nil
      reset_patch_drafts
    end

    private def reset_patch_drafts
      @flush_patch_inputs = nil
      @drafts = PatchDrafts.new
      @patch_values = {} of String => Float64
      @render_seconds = nil
      @patch_axis = nil
      @patch_window = nil
      @patch_event_lanes = nil
      @editing_patch_frames = false
      @hit_lanes = {} of String => PatchHitLane
      @hit_trigger = nil
      @hit_timeline = false
      @render_lanes = {} of String => PatchLane
      @render_control = nil
    end

    private def open_patch_drafts(file)
      reset_audition(file) if file.try(&.kind) == "soundpatch"
      # Resume the destination before evicting the least recently used patch.
      @parked_patches.shift if @parked_patches.size > PARKED_PATCH_LIMIT
    end

    private def resume_patch_drafts(file, stamp, patch)
      parked = @parked_patches.delete(file.reference) || return
      return unless parked[0] == stamp
      @drafts = parked[1]
      apply_patch_draft(@drafts.take, patch)
    end

    private def apply_patch_draft(draft, patch)
      @patch_values = draft.values
      @render_seconds = draft.seconds
      @stream_all = draft.stream
      @hit_lanes = draft.hits
      @render_lanes = draft.curves
      @hit_trigger = draft.trigger
      @render_control = draft.control
      @hit_timeline = draft.hit_timeline
      @patch_window = draft.window
      @patch_event_lanes = draft.event_lanes
      @patch_bpm = draft.bpm
      @patch_division = draft.division
      @render_options = draft.options
      @show_patch_tracks = draft.tracks
      @show_patch_events = draft.events
      @show_patch_grid = draft.grid
      @editing_patch_frames = false
      seconds = render_limit(patch)
      duration = patch.duration
      @patch_axis = -> { PatchLane.frame_count(seconds, duration) }
      @seen = nil
    end

    private def draft_available?(offset)
      0 <= @drafts.index + offset < @drafts.size && !@patch_render_job && can_preview_patch?
    end

    private def duplicate_patch_draft
      file = current || return
      reset_audition(file)
      return unless draft_available?(0)
      patch = Audio::SoundPatch.from_json(file.document.tree)
      original = current_patch_draft
      copy = original.copy_with(values: @patch_values.dup, event_lanes: @patch_event_lanes.try(&.dup),
        hits: @hit_lanes.transform_values(&.duplicate), curves: @render_lanes.transform_values(&.duplicate))
      stop(keep_profile: false)
      @drafts.append(original)
      apply_patch_draft(copy, patch)
    end

    private def visit_patch_draft(offset)
      file = current || return
      reset_audition(file)
      return unless draft_available?(offset)
      patch = Audio::SoundPatch.from_json(file.document.tree)
      stop(keep_profile: false)
      clear_clips
      @drafts.park(current_patch_draft)
      apply_patch_draft(@drafts.take(@drafts.index + offset), patch)
    end

    private def setup_patch_drafts(commands)
      setup_patch_comparison(commands)
      commands.register("sound.duplicate_patch_draft", "Duplicate current patch draft", category: "Sound", mode: "sound",
        enabled: -> { draft_available?(0) }) { duplicate_patch_draft }
      commands.register("sound.previous_patch_draft", "Return to previous patch draft", category: "Sound", mode: "sound",
        enabled: -> { draft_available?(-1) }) { visit_patch_draft(-1) }
      commands.register("sound.next_patch_draft", "Go to next patch draft", category: "Sound", mode: "sound",
        enabled: -> { draft_available?(1) }) { visit_patch_draft(1) }
    end

    private def patch_draft_controls(gui)
      return unless @render_options || @render_library || @drafts.size > 1
      gui.row(gap: 5, wrap: true, align: :center, shrink: 0) do
        gui.label("Draft #{@drafts.index + 1} of #{@drafts.size}", size: 11, color: MUTED)
        if draft_available?(-1)
          button(gui, "Previous draft", "previous-patch-draft") { visit_patch_draft(-1) }
        end
        if draft_available?(1)
          button(gui, "Next draft", "next-patch-draft") { visit_patch_draft(1) }
        end
        if draft_available?(0)
          button(gui, "Duplicate draft", "duplicate-patch-draft") { duplicate_patch_draft }
        end
      end
      if discard = @drafts.replacement
        gui.label("Loading or duplicating will replace draft #{discard + 1}", size: 11, color: PRIMARY, shrink: 0)
      end
    end
  end
end
