module Garnet::Editor
  class SoundMode
    # The history belongs to the temporary recording, independent of document
    # undo. Only edit settings and frame bounds are copied, never PCM.
    private record TakeHistory, edit : SoundTake::Edit, selection : Audio::StreamRegion?, view : Audio::StreamRegion?
    @take_tool : Symbol?
    @take_region : Audio::StreamRegion?
    @take_view : Audio::StreamRegion?
    @take_undo = [] of TakeHistory
    @take_redo = [] of TakeHistory

    private def setup_take_editor(commands)
      commands.register("sound.zoom_take", "Zoom to selected take range", category: "Sound", mode: "sound",
        enabled: -> { can_zoom_take? }) { set_take_view(@take_region) }
      commands.register("sound.fit_take", "Show entire edited take", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!@take_view }) { set_take_view(nil) }
      commands.register("sound.pan_take_left", "Show earlier take frames", category: "Sound", mode: "sound",
        enabled: -> { can_pan_take?(-1) }) { pan_take(-1) }
      commands.register("sound.pan_take_right", "Show later take frames", category: "Sound", mode: "sound",
        enabled: -> { can_pan_take?(1) }) { pan_take(1) }
      commands.register("sound.preview_take_selection", "Preview selected take range", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!@take_region }) { preview_take_selection }
      commands.register("sound.loop_take", "Loop selected range or entire take", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { preview_take(region: @take_region, kind: :loop) }
      commands.register("sound.preview_join", "Hear loop join from end to start", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { preview_take(region: @take_region, kind: :join) }
      commands.register("sound.match_loop", "Match loop end across all stems", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { match_loop }
      commands.register("sound.crossfade_loop", "Crossfade selected loop without changing duration", category: "Sound", mode: "sound",
        enabled: -> { !!@take_region && blend_limit >= 2 }) { blend_loop }
      commands.register("sound.overlap_loop", "Overlap whole take ends to form a shorter loop", category: "Sound", mode: "sound",
        enabled: -> { !@take_region && blend_limit >= 2 }) { blend_loop }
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
       view: @take_view.try { |span| {first: span.first, limit: span.limit} },
       preview_kind: @monitor.take_preview.try(&.kind.to_s.downcase),
       position: @monitor.take_position, can_undo: !@take_undo.empty?, can_redo: !@take_redo.empty?}
    end

    private def take_history_entry
      TakeHistory.new(@monitor.mixer.takes.first.edit, @take_region, @take_view)
    end

    private def finish_take_edit(before)
      track = @monitor.mixer.takes.first
      edit = track.edit
      return if edit == before.edit
      clear_take_analysis
      remember_take(before)
      @notice = before.edit.blend && !edit.blend ? "New boundaries removed the loop crossfade · Undo edit to restore" : ""
      if edit.crop != before.edit.crop || edit.trim != before.edit.trim || edit.blend != before.edit.blend
        @take_region = nil
        @take_view = nil
        if track.normalize?
          peak = @monitor.mixer.takes.max_of(&.range_peak)
          @monitor.mixer.takes.each(&.link_peak(peak))
        end
      elsif edit.reversed != before.edit.reversed
        first, limit = track.range
        @take_region = mirror_region(@take_region, limit - first)
        @take_view = mirror_region(@take_view, limit - first)
      end
    end

    private def mirror_region(region, frames)
      region.try { |span| Audio::StreamRegion.new(frames - span.limit, frames - span.first) }
    end

    private def remember_take(before)
      @take_tool = nil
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
      return unless editable_take? && (entry = from.last?)
      @monitor.stop if @monitor.previewing_take?
      tracks = @monitor.mixer.takes
      blends = tracks.map(&.blend_for(entry.edit))
      from.pop
      to << take_history_entry
      clear_take_analysis
      tracks.each_with_index { |track, i| track.restore(entry.edit, blends[i]) }
      @take_tool = nil
      @notice = ""
      @take_region = entry.selection
      @take_view = entry.view
      @seen = nil
    end

    private def set_take_region(span)
      return unless editable_take?
      @monitor.stop if @monitor.previewing_take?
      @take_tool = nil
      @notice = ""
      if span && (view = @take_view) && (span.first < view.first || span.limit > view.limit)
        @take_view = nil
      end
      @take_region = span
      @seen = nil
    end

    private def take_frames
      first, limit = @monitor.mixer.takes.first.range
      limit - first
    end

    private def can_zoom_take?
      return false unless editable_take? && (region = @take_region)
      region != @take_view && region.limit - region.first < take_frames
    end

    private def set_take_view(view)
      return unless editable_take?
      @take_view = view
      @seen = nil
    end

    private def can_pan_take?(direction)
      return false unless editable_take? && (view = @take_view)
      direction < 0 ? view.first > 0 : view.limit < take_frames
    end

    private def pan_take(direction)
      view = @take_view || return
      size = view.limit - view.first
      step = {size // 2, 1_i64}.max
      left = (view.first + step * direction).clamp(0_i64, take_frames - size)
      set_take_view(Audio::StreamRegion.new(left, left + size))
    end

    private def take_view_controls(gui)
      button(gui, "Zoom range", "zoom-take") { set_take_view(@take_region) } if can_zoom_take?
      return unless view = @take_view
      button(gui, "Earlier", "pan-take-left") { pan_take(-1) } if can_pan_take?(-1)
      gui.label("View · #{wave_range(view)}", size: 11, color: SIGNAL)
      button(gui, "Later", "pan-take-right") { pan_take(1) } if can_pan_take?(1)
      button(gui, "Fit", "fit-take") { set_take_view(nil) }
    end

    def preview_take_selection(*, output = true)
      return unless region = @take_region
      preview_take(output: output, region: region)
    end

    private def crop_take
      return unless region = @take_region
      edit_take(&.crop(region))
    end

    private def blend_limit
      return 0 unless editable_take?
      @monitor.mixer.takes.first.blend_limit(@take_region)
    end

    private def default_blend
      {Audio::SAMPLE_RATE // 100, blend_limit}.min
    end

    private def blend_loop(frames = default_blend)
      return unless editable_take?
      unless 2 <= frames <= blend_limit
        @notice = "Choose a crossfade from 2 to #{blend_limit} frames"
        return
      end
      @monitor.stop if @monitor.previewing_take?
      tracks = @monitor.mixer.takes
      # Read every window before changing any stem or its undo history.
      blends = tracks.map(&.prepare_blend(@take_region, frames))
      before = take_history_entry
      tracks.each_with_index { |track, i| track.apply_blend(blends[i]) }
      finish_take_edit(before)
      @seen = nil
    rescue error
      problem(error)
    end

    private def blend_controls(gui)
      field = frame_field(gui, "Blend", default_blend)
      gui.label("frames · 2–#{blend_limit} · 48 per ms", size: 11, color: MUTED)
      label = @take_region ? "Keep selection length" : "Shorten by overlap"
      gui.label("#{label} · replaces fades", size: 11, color: MUTED)
      button(gui, "Apply", "apply-blend", true) { blend_loop(field.buffer.text.strip.to_i? || 0) }
      button(gui, "Cancel", "cancel-blend") { @take_tool = nil; @notice = ""; @seen = nil }
    end

    private def frame_field(gui, label, value, scope = "Take")
      gui.label(label, size: 11, color: MUTED)
      field = U::TextField.new(value.to_s, context.font, 12_f32)
      gui.add(U::Widgets.text_field(field), U::Semantics.new(:text_field, "#{scope} #{label}", test_id: "sound-#{scope.downcase}-#{label.downcase}"),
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
      button(gui, "Cancel", "cancel-take-range") { @take_tool = nil; @notice = ""; @seen = nil }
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
      take_view_controls(gui)
      button(gui, @take_region ? "Loop range" : "Loop take", "loop-take") { preview_take(region: @take_region, kind: :loop) }
      button(gui, "Hear join", "preview-join") { preview_take(region: @take_region, kind: :join) }
      button(gui, "Match end", "match-loop") { match_loop }
      if blend_limit >= 2
        button(gui, @take_region ? "Crossfade…" : "Overlap ends…", "blend-loop") { @take_tool = :blend; @seen = nil }
      end
      button(gui, "Frames…", "take-frames") { @take_tool = :frames; @seen = nil }
      gui.spacer
      button(gui, "Undo edit", "undo-take") { restore_take(@take_undo, @take_redo) } unless @take_undo.empty?
      button(gui, "Redo edit", "redo-take") { restore_take(@take_redo, @take_undo) } unless @take_redo.empty?
    end

    private def take_timeline_controls(gui, track, frames, summed)
      gui.row(align: :center, gap: 6, shrink: 0, wrap: true) do
        gui.label(summed ? "Stem sum" : "Take", size: 12, color: PRIMARY)
        case @take_tool
        when :frames then take_frame_controls(gui, frames)
        when :blend  then blend_controls(gui)
        else
          if blend = track.crossfade
            gui.label("Crossfade · #{blend[:frames]} frames at #{blend[:edge]}", size: 11, color: SIGNAL)
          end
          take_range_controls(gui)
        end
      end
    end

    private def take_timeline(gui, track)
      summed = @stem_sum.try(&.sum_peaks)
      view = @take_view
      frames = take_frames
      wave = if summed
               summed.overview(view) { @monitor.take_source(@stem_index, nil, sum_indices) }
             else
               track.overview(region: view)
             end
      take_timeline_controls(gui, track, frames, summed)
      strip = gui.panel(height: 40, shrink: 0, box: CARD)
      strip << U::Semantics.new(:button, "Preview take from position or drag a selection", test_id: "sound-take-waveform")
      strip << U::Interactive.new
      edit = track.edit
      selection = wave_input(strip, wave, nil) do |region, frame|
        if editable_take? && view == @take_view && summed == @stem_sum.try(&.sum_peaks) && track.same?(@monitor.mixer.takes[@stem_index]) && track.edit == edit
          set_take_region(region)
          preview_take(region: Audio::StreamRegion.new(frame, frames)) unless region
        end
      end
      strip[U::Interactive].state.on(:click) { |event| event.defer { preview_take; nil } unless event.local_position }
      blend = track.crossfade
      strip << U::ContentPaint.new do |canvas, width, height|
        paint_wave(canvas, width, height, wave, selection.call || @take_region, nil, take_playhead(wave, width))
        paint_take_blend(canvas, width, wave, frames, blend) if blend
      end
    end

    private def take_playhead(wave, width)
      if (position = @monitor.take_position) && wave.first <= position < wave.limit
        (width * ((position - wave.first) / wave.frames)).to_f32
      end
    end

    private def paint_take_blend(canvas, width, wave, frames, blend)
      start = blend[:edge] == "end" ? frames - blend[:frames] : 0
      left = {start, wave.first}.max
      right = {start + blend[:frames], wave.limit}.min
      return if right <= left
      span = {2.0, width * ((right - left) / wave.frames)}.max
      quad(canvas, {width - span, width * ((left - wave.first) / wave.frames)}.min, 0, span, 3, SIGNAL)
    end
  end
end
