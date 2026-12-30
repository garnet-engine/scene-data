module Garnet::Editor
  # The recorded file and the waveform share the mixer's sample rate.
  # As in PlaylistSource, the first beat starts at the rounded entry frame.
  private record SectionGrid, item : Audio::MusicSection, meter : Int32, frames : Int64 do
    def beat
      Audio::SAMPLE_RATE * 60.0 / item.bpm
    end

    def first
      (item.entry_beats * beat).round.clamp(0.0, frames.to_f64).to_i64
    end

    def limit
      return frames unless length = item.length_beats
      first + (length * beat).round.clamp(0.0, (frames - first).to_f64).to_i64
    end

    def valid?
      return false unless beat.finite? && beat >= 1 && first < frames
      return true unless length = item.length_beats
      duration = length * beat
      duration >= 1 && duration.round <= frames - first
    end

    def snap(region, wave, grid)
      return region if grid == "free"
      step = grid == "bar" ? beat * meter : beat
      return region unless step.finite?
      left = boundary(region.first, wave, step)
      right = boundary(region.limit, wave, step)
      if left == right
        # A short drag still selects the interval under the pointer.
        index = ((region.first - first) / step).floor
        left = edge(index, wave, step)
        right = edge(index + 1, wave, step)
      end
      left < right ? Audio::StreamRegion.new(left, right) : region
    end

    private def boundary(frame, wave, step)
      return frame if frame == wave.first || frame == wave.limit
      edge(((frame - first) / step).round, wave, step)
    end

    private def edge(index, wave, step)
      (first + index * step).round.clamp(wave.first.to_f64, wave.limit.to_f64).to_i64
    end
  end

  class SoundMode
    @section_snap = "free"

    private def setup_section_wave
      commands = context.commands
      commands.register("sound.add_section_region", "Add waveform region to playlist", category: "Sound", mode: "sound", enabled: -> { !!(@region && section_room?) }) { append_region }
      commands.register("sound.section_waveform", "Show playlist section on waveform", category: "Sound", mode: "sound", enabled: -> { !!playlist_section }) { show_section_wave }
      commands.register("sound.use_section_region", "Use waveform region for selected section", category: "Sound", mode: "sound", enabled: -> { !!(@region && section_grid) }) { use_section_region }
      commands.register("sound.split_section", "Split playlist section at region start", category: "Sound", mode: "sound", enabled: -> { can_split_section? }) { split_section }
      %w[free beat bar].each do |grid|
        commands.register("sound.section_snap_#{grid}", "Playlist selection grid · #{grid.capitalize}", category: "Sound", mode: "sound", enabled: -> { !!section_grid }) { section_snap(grid) }
      end
    end

    private def section_snap(grid)
      @section_snap = grid
      @seen = nil
    end

    private def section_grid
      wave = @wave || return
      section = playlist_section || return
      item = Audio::MusicSection.from_json_any(section)
      return unless clip_entry(item.sound).try(&.reference) == @clip
      meter = current.try(&.document.tree["beats_per_bar"]?.try(&.as_i)) || 4
      grid = SectionGrid.new(item, meter, wave.frames)
      grid if grid.beat.finite? && grid.beat >= 1
    end

    private def show_section_wave
      section = playlist_section || return
      name = section["sound"].as_s
      entry = clip_entry(name) || raise ArgumentError.new("Missing sound · #{name}")
      @notice = ""
      if @clip == entry.reference && @wave
        show_clip
        return select_section_range
      end
      clear_wave
      @clip = entry.reference
      file = current || return
      revision = file.document.revision
      index = @section_index
      waveform(entry, ready: -> {
        select_section_range if current == file && file.document.revision == revision && @section_index == index
        nil
      })
    rescue error
      problem(error)
    end

    private def select_section_range
      grid = section_grid
      if grid && grid.valid?
        select_region(grid.first, grid.limit)
      elsif playlist_section
        clear_region
        @notice = "Section outside clip · drag a new range"
      end
    end

    private def section_room?
      file = current || return false
      return false unless file.kind == "music" && @music_page == :playlist
      count = file.document.tree["playlist"]?.try(&.["sections"].as_a.size) || 0
      count < Audio::MusicPlaylist::MAX_SECTIONS
    end

    private def append_region
      region = @region || return
      file = current || return
      append_section(Audio::AdaptiveMusic.from_json(file.document.tree), region) if section_room?
    rescue error
      problem(error)
    end

    private def write_section_region(fields, region, bpm)
      beat = Audio::SAMPLE_RATE * 60.0 / bpm
      fields["entry_beats"] = JSON::Any.new(region.first / beat)
      if region.limit == @wave.try(&.frames)
        fields.delete("length_beats")
      else
        fields["length_beats"] = JSON::Any.new((region.limit - region.first) / beat)
      end
    end

    private def use_section_region
      grid = section_grid || return
      region = @region || return
      change_playlist do |_, items|
        write_section_region(items[@section_index].as_h, region, grid.item.bpm)
      end
    end

    private def can_split_section?
      region = @region || return false
      grid = section_grid || return false
      section_room? && grid.valid? && grid.first < region.first < grid.limit
    end

    # Keep the outgoing fade on the original exit. A new fade at the cut
    # would skip music and pull every following section forward.
    private def split_section
      return unless can_split_section?
      grid = section_grid || return
      cut = @region.try(&.first) || return
      change_playlist do |_, items|
        left = items[@section_index].as_h
        right = items[@section_index].clone
        right.as_h["name"] = JSON::Any.new(section_name(items, grid.item.name))
        right.as_h["entry_beats"] = JSON::Any.new(cut / grid.beat)
        before = (cut - grid.first) / grid.beat
        if length = grid.item.length_beats
          # Keep fractional-frame timing across repeats unless the final
          # part would be shorter than one playable frame.
          after = {length - before, 1.0 / grid.beat}.max
          right.as_h["length_beats"] = JSON::Any.new(after)
        end
        left["length_beats"] = JSON::Any.new(before)
        left.delete("fade_beats")
        left.delete("curve")
        items.insert(@section_index + 1, right)
      end
    end

    # Keep the number of lines bounded even on a whole soundtrack. Zoom
    # reveals the beat subdivisions without shifting the grid origin.
    private def section_ticks(canvas, width, wave, grid)
      return if width <= 0
      pixels = grid.beat * width / wave.frames
      bars_only = pixels < 12 || grid.meter * pixels < 44 || @section_snap == "bar"
      step = bars_only ? grid.meter.to_f64 : 1.0
      while bars_only && step * pixels < 44
        step *= 2
      end
      period = grid.beat * step
      return unless period.finite?
      index = ((wave.first - grid.first) / period).ceil
      frame = grid.first + index * period
      while frame < wave.limit
        x = width * (frame - wave.first) / wave.frames
        bar = index * step / grid.meter
        if bar == bar.floor
          quad(canvas, x, 2, 1, 14, MUTED)
          label = bar >= 0 ? (bar.to_i64 + 1).to_s : bar.to_i64.to_s
          ScopeDraw.draw_text(canvas, context.font, label, x.to_f32 + 4, 2_f32, {width - x - 4, 40}.min.to_f32)
        else
          quad(canvas, x, 11, 1, 5, SIGNAL)
        end
        index += 1
        frame = grid.first + index * period
      end
    end

    private def section_wave_controls(gui, grid)
      gui.row(align: :center, gap: 6, wrap: true, shrink: 0) do
        gui.label(grid.item.name, size: 12, color: PRIMARY)
        gui.label("Snap", size: 11, color: MUTED)
        %w[free beat bar].each do |key|
          button(gui, key.capitalize, "snap:#{key}", @section_snap == key) { section_snap(key) }
        end
        if region = @region
          gui.label("#{((region.limit - region.first) / grid.beat).round(3)} beats", size: 11)
          gui.spacer
          button(gui, "Split at start", "split-section") { split_section } if can_split_section?
          button(gui, "Use region", "use-section-region", true) { use_section_region }
        end
      end
    end
  end
end
