module Garnet::Editor
  class SoundMode
    # The history belongs to the temporary recording, independent of document
    # undo. Only edit settings and frame bounds are copied, never PCM.
    private record TakeHistory, edit : SoundTake::Edit, selection : Audio::StreamRegion?
    @editing_take_frames = false
    @take_region : Audio::StreamRegion?
    @take_undo = [] of TakeHistory
    @take_redo = [] of TakeHistory

    private def setup_take_editor(commands)
      commands.register("sound.preview_take_selection", "Preview selected take range", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!@take_region }) { preview_take_selection }
      commands.register("sound.loop_take", "Loop selected range or entire take", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { preview_take(region: @take_region, kind: :loop) }
      commands.register("sound.preview_join", "Hear loop join from end to start", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { preview_take(region: @take_region, kind: :join) }
      commands.register("sound.match_loop", "Match loop end across all stems", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { match_loop }
      commands.register("sound.crop_take", "Crop take to selection", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!@take_region }) { crop_take }
      commands.register("sound.clear_take_selection", "Clear take selection", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!@take_region }) { set_take_region(nil) }
      commands.register("sound.undo_take", "Undo take edit", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !@take_undo.empty? }) { restore_take(@take_undo, @take_redo) }
      commands.register("sound.redo_take", "Redo take edit", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !@take_redo.empty? }) { restore_take(@take_redo, @take_undo) }
    end

    private def take_editor_state
      {selection: @take_region.try { |span| {first: span.first, limit: span.limit} },
       preview_kind: @monitor.take_preview.try(&.kind.to_s.downcase),
       position: @monitor.take_position, can_undo: !@take_undo.empty?, can_redo: !@take_redo.empty?}
    end

    private def take_history_entry
      TakeHistory.new(@monitor.mixer.takes.first.edit, @take_region)
    end

    private def finish_take_edit(before)
      track = @monitor.mixer.takes.first
      edit = track.edit
      return if edit == before.edit
      remember_take(before)
      if edit.crop != before.edit.crop || edit.trim != before.edit.trim
        @take_region = nil
        if track.normalize?
          peak = @monitor.mixer.takes.max_of(&.range_peak)
          @monitor.mixer.takes.each(&.link_peak(peak))
        end
      elsif edit.reversed != before.edit.reversed && (region = @take_region)
        first, limit = track.range
        @take_region = Audio::StreamRegion.new(limit - first - region.limit, limit - first - region.first)
      end
    end

    private def remember_take(before)
      @editing_take_frames = false
      @take_undo.shift if @take_undo.size >= 100
      @take_undo << before
      @take_redo.clear
    end

    private def match_loop
      return unless editable_take?
      tracks = @monitor.mixer.takes
      first, limit = tracks.first.range
      span = @take_region || Audio::StreamRegion.new(0, limit - first)
      match = TakeLoop.match_end(tracks, span)
      if match.limit == span.limit
        @notice = "No closer match near this loop end"
        return
      end
      remember_take(take_history_entry)
      set_take_region(match)
      delta = match.limit - span.limit
      @notice = "Out moved #{delta.abs} frames #{delta < 0 ? "earlier" : "later"} · Hear join before cropping"
    rescue error
      problem(error)
    end

    private def restore_take(from, to)
      return unless editable_take? && (entry = from.pop?)
      @monitor.stop if @monitor.previewing_take?
      to << take_history_entry
      @monitor.mixer.takes.each(&.restore(entry.edit))
      @editing_take_frames = false
      @notice = ""
      @take_region = entry.selection
      @seen = nil
    end

    private def set_take_region(span)
      return unless editable_take?
      @monitor.stop if @monitor.previewing_take?
      @editing_take_frames = false
      @notice = ""
      @take_region = span
      @seen = nil
    end

    def preview_take_selection(*, output = true)
      return unless region = @take_region
      preview_take(output: output, region: region)
    end

    private def crop_take
      return unless region = @take_region
      edit_take(&.crop(region))
    end

    private def frame_field(gui, label, value)
      gui.label(label, size: 11, color: MUTED)
      field = U::TextField.new(value.to_s, context.font, 12_f32)
      gui.add(U::Widgets.text_field(field), U::Semantics.new(:text_field, "Take #{label}", test_id: "sound-take-#{label.downcase}"),
        width: 84, height: 26, padding: 4, shrink: 0)
      field
    end

    private def take_frame_controls(gui, frames)
      first = frame_field(gui, "In", @take_region.try(&.first) || 0)
      limit = frame_field(gui, "Out", @take_region.try(&.limit) || frames)
      gui.label("frames · out exclusive", size: 11, color: MUTED)
      button(gui, "Set range", "set-take-range", true) do
        start = first.buffer.text.strip.to_i?
        stop = limit.buffer.text.strip.to_i?
        if start && stop && 0 <= start < stop <= frames
          @notice = ""
          set_take_region(Audio::StreamRegion.new(start, stop))
        else
          @notice = "Use whole frames from 0 to #{frames} with In before Out"
        end
      end
      button(gui, "Cancel", "cancel-take-range") { @editing_take_frames = false; @notice = ""; @seen = nil }
    end

    private def take_range_controls(gui)
      if region = @take_region
        gui.label(wave_range(region), size: 11, color: PRIMARY)
        button(gui, "Play range", "preview-take-selection") { preview_take_selection }
        button(gui, "Crop", "crop-take") { crop_take }
        button(gui, "Clear", "clear-take-selection") { set_take_region(nil) }
      else
        gui.label("Click to listen  ·  Drag to select a range", size: 11, color: MUTED)
      end
      button(gui, @take_region ? "Loop range" : "Loop take", "loop-take") { preview_take(region: @take_region, kind: :loop) }
      button(gui, "Hear join", "preview-join") { preview_take(region: @take_region, kind: :join) }
      button(gui, "Match end", "match-loop") { match_loop }
      button(gui, "Frames…", "take-frames") { @editing_take_frames = true; @seen = nil }
      gui.spacer
      button(gui, "Undo edit", "undo-take") { restore_take(@take_undo, @take_redo) } unless @take_undo.empty?
      button(gui, "Redo edit", "redo-take") { restore_take(@take_redo, @take_undo) } unless @take_redo.empty?
    end

    private def take_timeline(gui, track)
      wave = track.overview
      gui.row(align: :center, gap: 6, shrink: 0, wrap: true) do
        gui.label("Take", size: 12, color: PRIMARY)
        @editing_take_frames ? take_frame_controls(gui, wave.frames) : take_range_controls(gui)
      end
      strip = gui.panel(height: 40, shrink: 0, box: CARD)
      strip << U::Semantics.new(:button, "Preview take from position or drag a selection", test_id: "sound-take-waveform")
      strip << U::Interactive.new
      edit = track.edit
      selection = wave_input(strip, wave, nil) do |region, frame|
        if editable_take? && track.same?(@monitor.mixer.takes[@stem_index]) && track.edit == edit
          set_take_region(region)
          preview_take(region: Audio::StreamRegion.new(frame, wave.frames)) unless region
        end
      end
      strip[U::Interactive].state.on(:click) { |event| event.defer { preview_take; nil } unless event.local_position }
      strip << U::ContentPaint.new do |canvas, width, height|
        x = @monitor.take_position.try { |position| (width * (position / wave.frames)).to_f32 }
        paint_wave(canvas, width, height, wave, selection.call || @take_region, nil, x)
      end
    end
  end
end
