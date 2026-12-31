module Garnet::Editor
  class SoundMode
    # Reuse the compiled nodes from reset_audition. Command availability
    # must not clone and compile the patch on every palette query.
    @patch_clips = {} of String => Audio::PatchNode

    private def setup_patch_regions
      commands = context.commands
      commands.register("sound.patch_waveform", "Show selected patch clip on waveform", category: "Sound", mode: "sound", enabled: -> { !!selected_patch_clip }) { show_patch_wave }
      commands.register("sound.patch_trim", "Trim patch clip to waveform selection", category: "Sound", mode: "sound", enabled: -> { !!(@region && wave_patch_clip) }) { use_patch_region(false) }
      commands.register("sound.patch_loop_region", "Loop waveform selection in patch clip", category: "Sound", mode: "sound", enabled: -> { can_loop_region? }) { use_patch_region(true) }
      commands.register("sound.patch_reset_region", "Reset patch clip trim and loop points", category: "Sound", mode: "sound", enabled: -> { !!selected_patch_clip }) { reset_patch_range }
    end

    private def selected_patch_clip
      file = current || return
      return unless file.kind == "soundpatch" && @patch_document == file.document.object_id && @patch_revision == file.document.revision
      @patch_clips[@selected]?
    end

    private def wave_patch_clip
      return unless @wave
      node = selected_patch_clip || return
      name = node.clip || return
      node if clip_entry(name).try(&.reference) == @clip
    end

    private def can_loop_region?
      node = wave_patch_clip || return false
      region = @region || return false
      range = Audio::PatchClipRange.new(node, Audio::SAMPLE_RATE)
      range.first <= region.first && region.limit <= range.limit
    end

    private def show_patch_wave
      name = selected_patch_clip.try(&.clip) || return
      entry = clip_entry(name) || raise ArgumentError.new("Missing sound · #{name}")
      if @clip != entry.reference
        clear_wave
        @clip = entry.reference
      end
      show_clip
      waveform(entry)
    rescue error
      problem(error)
    end

    private def write_patch_range(node, values)
      file = current || return
      return unless selected_patch_clip == node
      ops = values.map do |name, value|
        JSON.parse({op: "set_property", node: node.id, name: name, value: value}.to_json)
      end
      file.document.apply_json(ops, expected_revision: @patch_revision)
      @notice = ""
      @seen = nil
    rescue error
      problem(error)
    end

    private def reset_patch_range
      node = selected_patch_clip || return
      write_patch_range(node, Audio::PatchClipRange::FIELDS.to_h { |name| {name, 0} })
    end

    private def use_patch_region(looped)
      region = @region || return
      node = wave_patch_clip || return
      first = region.first / Audio::SAMPLE_RATE
      limit = region.limit / Audio::SAMPLE_RATE
      if looped
        return unless can_loop_region?
        write_patch_range(node, {"loop" => 1, "loop_start" => first, "loop_end" => limit})
      else
        values = {"start_time" => first, "end_time" => limit}
        # An explicit loop survives a trim only if it still fits.
        range = Audio::PatchClipRange.new(node, Audio::SAMPLE_RATE)
        if range.loop_first < region.first || range.loop_limit > region.limit
          values["loop_start"] = values["loop_end"] = 0.0
        end
        write_patch_range(node, values)
      end
    end

    private def patch_range_controls(gui, node)
      gui.row(wrap: true, gap: 4, shrink: 0) do
        button(gui, "Show waveform", "patch-waveform") { show_patch_wave }
        button(gui, "Reset ranges", "patch-reset-region") { reset_patch_range }
      end
      return unless wave_patch_clip
      if @region
        gui.row(wrap: true, gap: 4, shrink: 0) do
          button(gui, "Trim to selection", "patch-trim") { use_patch_region(false) }
          if can_loop_region?
            button(gui, "Loop selection", "patch-loop-region") { use_patch_region(true) }
          end
        end
        gui.label("Select inside the trim to loop", size: 11, color: MUTED) unless can_loop_region?
      else
        gui.label("Drag on the waveform to trim or loop", size: 11, color: MUTED)
      end
    end

    private def patch_range_snapshot
      node = selected_patch_clip || return
      range = Audio::PatchClipRange.new(node, Audio::SAMPLE_RATE)
      frames = @wave.try(&.frames) if wave_patch_clip
      {node: node.id, clip: node.clip, sample_rate: Audio::SAMPLE_RATE, looping: node.values[1] >= 0.5,
       first: range.first, limit: range.limit == Int64::MAX ? frames : range.limit,
       loop_first: range.loop_first, loop_limit: range.loop_limit == Int64::MAX ? frames : range.loop_limit}
    end

    private def paint_patch_range(canvas, width, height, wave, node)
      return unless node
      range = Audio::PatchClipRange.new(node, Audio::SAMPLE_RATE)
      paint_clip_span(canvas, width, wave, range.first, range.limit, 1, PRIMARY)
      if node.values[1] >= 0.5
        paint_clip_span(canvas, width, wave, range.loop_first, range.loop_limit, height - 4, SIGNAL)
      end
    end

    private def paint_clip_span(canvas, width, wave, first, limit, top, color)
      left = first.clamp(wave.first, wave.limit)
      right = limit.clamp(wave.first, wave.limit)
      return if left >= right
      x = (left - wave.first) / wave.frames * width
      size = (right - left) / wave.frames * width
      quad(canvas, x, top, size, 3, color)
    end
  end
end
