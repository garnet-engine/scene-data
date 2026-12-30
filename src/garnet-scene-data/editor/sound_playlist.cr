require "./sound_section_wave"

module Garnet::Editor
  class SoundMode
    @section_index = 0

    private def music_page(page)
      stop if (@music_page == :playlist) != (page == :playlist)
      @music_page = page
      @seen = nil
    end

    private def choose_section(index)
      @section_index = index
      @seen = nil
    end

    private def playlist_section
      file = current || return
      return unless file.kind == "music" && @music_page == :playlist
      file.document.tree["playlist"]?.try(&.["sections"].as_a[@section_index]?)
    end

    def audition_playlist(*, output = true, start = 0)
      file = current || return
      return unless file.kind == "music"
      music_page(:playlist)
      stop
      music = Audio::AdaptiveMusic.from_json(file.document.tree)
      list = music.playlist || raise ArgumentError.new("Add a section first")
      sounds = list.sounds
      prepare_streams(file, sounds, sounds) do |streams|
        @monitor.play_playlist(music, streams, start)
        @monitor.listen if output
      end
    rescue error
      @monitor.stop
      problem(error)
    end

    private def queue_section(grid)
      player = @monitor.playlist || raise ArgumentError.new("Play the playlist first")
      item = playlist_section || raise ArgumentError.new("Select a section")
      player.queue(item["name"].as_s, grid)
      @notice = ""
    rescue error
      problem(error)
    end

    private def playlist_snapshot
      list = @monitor.playlist || return
      {section: list.current.name, sound: list.current.sound, bpm: list.current.bpm,
       outgoing: list.outgoing.try(&.name), curve: list.outgoing.try(&.curve), fade_frames: list.fade_frames, fade_remaining: list.fade_remaining,
       position: list.position, remaining: list.remaining, queued: list.queued.try(&.name), sample_rate: @monitor.mixer.sample_rate}
    end

    private def playlist_status(list)
      elapsed = list.position / @monitor.mixer.sample_rate
      label = "#{list.current.name}  ·  #{list.current.bpm.round(2)} BPM  ·  Beat #{(elapsed * list.current.bpm / 60).floor.to_i64 + 1}"
      if prior = list.outgoing
        label = "#{prior.name} → #{list.current.name}  ·  Fading  #{(list.fade_remaining / @monitor.mixer.sample_rate).round(2)} s"
      end
      if target = list.queued
        label += " → #{target.name} in #{(list.remaining / @monitor.mixer.sample_rate).round(2)} s"
      end
      label
    end

    # Preserve unrecognized section and playlist metadata during edits.
    private def change_playlist(&)
      file = current || return
      data = file.document.tree["playlist"]?.try(&.clone) || JSON.parse(%({"sections":[]}))
      items = data["sections"].as_a
      yield data, items
      if items.empty?
        edit({op: "remove_playlist"})
      else
        edit({op: "set_playlist", value: data})
      end
    end

    private def section_name(items, base)
      name = base
      index = 1
      while items.any? { |item| item["name"].as_s == name }
        index += 1
        name = "#{base} #{index}"
      end
      name
    end

    private def append_section(music, region = nil)
      path = clip_path
      tempo = region ? (section_grid.try(&.item.bpm) || music.bpm) : music.bpm
      change_playlist do |_, items|
        base = File.basename(path, File.extname(path))
        name = section_name(items, base)
        item = Audio::MusicSection.new(name, path, tempo).to_json_any
        write_section_region(item.as_h, region, tempo) if region
        items << item
        choose_section(items.size - 1)
      end
    end

    private def move_section(target)
      change_playlist do |_, items|
        items.insert(target, items.delete_at(@section_index))
        choose_section(target)
      end
    end

    private def playlist_panel(gui, music)
      list = music.playlist
      gui.row(gap: 6, align: :center, wrap: true, shrink: 0) do
        if section_room?
          button(gui, "+ Pinned clip", "add-section") { append_section(music) }
          button(gui, "+ From region", "add-section-region") { append_region } if @region
        end
        if list
          button(gui, "Loop playlist", "playlist-loop", list.loop?) do
            change_playlist { |data, _| data.as_h["loop"] = JSON::Any.new(!list.loop?) }
          end
        end
      end
      unless list
        section(gui, "Pin a recording, then add it as the first section.")
        return
      end
      @section_index = @section_index.clamp(0, list.sections.size - 1)
      list.sections.each_with_index do |item, index|
        gui.column(shrink: 0, padding: 8, gap: 3, box: CARD) do
          gui.row(shrink: 0, wrap: true, gap: 6, align: :center) do
            button(gui, "#{index + 1}   #{item.name}", "section:#{index}", index == @section_index) { choose_section(index) }
            gui.label("#{item.bpm} BPM", color: MUTED)
            gui.spacer
            button(gui, "Start here", "start-section:#{index}") { choose_section(index); audition_playlist(start: index) }
          end
          length = item.length_beats.try { |beats| "#{beats.round(4)} beats" } || "To end"
          gui.row(shrink: 0, wrap: true, gap: 6) do
            gui.label("#{File.basename(item.sound)}   ·   Offset #{item.entry_beats.round(4)}   ·   #{length}", size: 11, color: MUTED)
            if item.fade_beats > 0
              gui.label("#{item.curve == "linear" ? "Linear" : "Equal power"}  ·  #{item.fade_beats} beats", size: 11, color: SIGNAL)
            end
          end
        end
      end
    end

    private def section_controls(gui, music)
      list = music.playlist || return
      item = list.sections[@section_index]? || return
      section(gui, "Section #{@section_index + 1} of #{list.sections.size}")
      gui.row(gap: 5, wrap: true, shrink: 0) do
        button(gui, "Up", "section-up") { move_section(@section_index - 1) } if @section_index > 0
        button(gui, "Down", "section-down") { move_section(@section_index + 1) } if @section_index + 1 < list.sections.size
        button(gui, "Remove", "remove-section") { change_playlist { |_, items| items.delete_at(@section_index) } }
      end
      gui.label(item.sound, color: MUTED, size: 11)
      button(gui, "Show on waveform", "section-waveform") { show_section_wave }
      button(gui, "Replace with pinned clip", "section-replace") do
        change_playlist { |_, items| items[@section_index].as_h["sound"] = JSON::Any.new(clip_path) }
      end
      section_fields(gui, item)
      section_fade(gui, item)
      section(gui, "Jump to selection")
      gui.row(gap: 5, wrap: true, shrink: 0) do
        %w[beat bar end].each do |grid|
          button(gui, grid == "end" ? "At end" : "Next #{grid}", "queue:#{grid}") { queue_section(grid) }
        end
        button(gui, "Cancel", "cancel-jump") { @monitor.playlist.try(&.cancel_jump) }
      end
    end

    private def section_fade(gui, item)
      section(gui, "Crossfade to next section")
      gui.row(gap: 5, wrap: true, shrink: 0) do
        button(gui, "Cut", "section-cut", item.fade_beats == 0) { change_fade(0.0, item.curve) }
        Audio::MusicTransition::CURVES.each do |key|
          caption = key == "linear" ? "Linear" : "Equal power"
          button(gui, caption, "section-curve:#{key}", item.fade_beats > 0 && item.curve == key) do
            change_fade(item.fade_beats > 0 ? item.fade_beats : 1.0, key)
          end
        end
      end
      return if item.fade_beats == 0
      slider(gui, "Fade (beats)", "section-fade", item.fade_beats, 0, {16.0, item.fade_beats}.max, 0.125) do |beats|
        change_fade(beats.to_f64, item.curve)
      end
    end

    private def change_fade(beats, curve)
      change_playlist do |_, items|
        fields = items[@section_index].as_h
        if beats > 0
          fields["fade_beats"] = JSON::Any.new(beats)
          fields["curve"] = JSON::Any.new(curve)
        else
          fields.delete("fade_beats")
          fields.delete("curve")
        end
      end
    end

    private def section_fields(gui, item)
      name = input(gui, "Section name", item.name) { |_| }
      bpm = input(gui, "Clip BPM", item.bpm.to_s) { |_| }
      entry = input(gui, "Skip beats", item.entry_beats.to_s) { |_| }
      length = input(gui, "Play beats · blank to end", item.length_beats.to_s) { |_| }
      button(gui, "Apply section", "apply-section", true) do
        change_playlist do |_, items|
          fields = items[@section_index].as_h
          fields["name"] = JSON::Any.new(name.buffer.text.strip)
          fields["bpm"] = JSON::Any.new(bpm.buffer.text.to_f64)
          fields["entry_beats"] = JSON::Any.new(entry.buffer.text.to_f64)
          if beats = length.buffer.text.strip.presence
            fields["length_beats"] = JSON::Any.new(beats.to_f64)
          else
            fields.delete("length_beats")
          end
        end
      end
    end
  end
end
