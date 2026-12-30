require "./sound_accents"
require "./sound_transition_timing"

module Garnet::Editor
  class SoundMode
    @transition_source = "*"
    @all_targets = false
    @music_page = :stems

    @stream_job : Job?
    @measured_streams = {} of String => Audio::MusicStream

    private def cancel_stream_scan
      @stream_job.try(&.cancel)
      @stream_job = nil
      @seen = nil
    end

    private def play_music(file, output)
      return audition_playlist(output: output) if @music_page == :playlist
      cancel_stream_scan
      music = Audio::AdaptiveMusic.from_json(file.document.tree)
      target = @selected || music.initial_state
      if player = @monitor.player
        return change_music_state(player, target, output)
      end
      prepare_streams(file, music.stems.map(&.sound), music.loop_sounds) do |streams|
        @monitor.music(music, @loaded, target, streams: streams)
        @monitor.listen if output
      end
    end

    # Resolve only the active rule. An unavailable replacement must leave
    # both the looping stems and any pending pickup and fade intact.
    private def change_music_state(player, target, output)
      name = player.music.transition(player.source_state, target).accent
      if name && !@loaded.has_key?(name)
        stream = Audio::MusicStream.new(resolve_clip(name))
      end
      @monitor.music(player.music, @loaded, target, accent_stream: stream)
      @monitor.listen if output
    rescue error
      problem(error)
    end

    # The worker measures stems, playlist sections and after-clip variations. Opening the playback
    # decoders and starting the voices stays on the mixer owner thread.
    private def prepare_streams(file, sounds, measured, &play : Hash(String, Audio::MusicStream) ->)
      streams = sounds.to_h do |name|
        path = resolve_clip(name)
        {name, @measured_streams[path]? || Audio::MusicStream.new(path)}
      end
      missing = measured.uniq.reject { |name| streams[name].frames }
      return play.call(streams) if missing.empty?
      @monitor.stop
      rate = @monitor.mixer.sample_rate
      revision = file.document.revision
      catalog = context.assets.try(&.revision)
      title = file.kind == "sfxbank" ? "Measure bank clips" : "Measure music clips"
      job = context.jobs.submit(title, category: "audio") do |progress|
        missing.each do |name|
          progress.check!
          progress.message = File.basename(streams[name].path)
          streams[name] = Audio::MusicStream.measure(streams[name].path, rate) { progress.check! }
        end
        streams
      end
      @stream_job = job
      job.on_success do |ready|
        next unless @stream_job == job && current == file && file.document.revision == revision && context.assets.try(&.revision) == catalog
        missing.each { |name| @measured_streams[ready[name].path] = ready[name] }
        begin
          play.call(ready)
        rescue error
          @monitor.stop
          problem(error)
        end
      end
      job.on_failure { |error| problem(error) if @stream_job == job }
      job.on_finish do
        if @stream_job == job
          @stream_job = nil
          @seen = nil
        end
      end
    end

    private def music_snapshot
      player = @monitor.player || return
      {source: player.source_state, target: player.current_state, pending: player.pending?, streamed_stems: player.streamed_stems,
       clock: @monitor.mixer.sample_clock, start_frame: player.start_frame, sample_rate: @monitor.mixer.sample_rate,
       scheduled_from: @monitor.music_from, transition_frame: player.transition_frame, fade_frames: player.fade_frames,
       fade_end_frame: player.transition_frame.try { |frame| frame + player.fade_frames },
       accent: @monitor.music_rule.try(&.accent), accent_frame: player.accent_frame, streamed_accent: player.streamed_accent?,
       accent_active: !!player.accent_voice.try { |voice| @monitor.mixer.active?(voice) }}
    end

    private def music_status(player)
      clock = @monitor.mixer.sample_clock
      beat = player.music.frames_per_beat(@monitor.mixer.sample_rate)
      position = ((clock - player.start_frame) / beat).floor.to_i64
      meter = player.music.beats_per_bar
      label = "Bar #{position // meter + 1}  ·  Beat #{position % meter + 1}  ·  #{player.source_state}"
      if frame = player.transition_frame
        if clock < frame
          return "#{label} → #{player.current_state} in #{((frame - clock) / beat).round(2)} beats"
        elsif clock < frame + player.fade_frames
          return "#{label}  ·  Fading"
        end
      end
      label
    end

    private def transition_panel(gui, music, target)
      @transition_source = "*" unless music.states.has_key?(@transition_source)
      section(gui, "From")
      gui.row(wrap: true, gap: 5, shrink: 0) do
        (["*"] + music.states.keys).each do |name|
          button(gui, name == "*" ? "Any state" : name, "from:#{name}", name == @transition_source) do
            @transition_source = name
            @seen = nil
          end
        end
      end
      gui.row(wrap: true, gap: 5, align: :center, shrink: 0) do
        gui.label("To", color: MUTED)
        button(gui, target, "to-selected", !@all_targets) { @all_targets = false; @seen = nil }
        button(gui, "Any state", "to-all", @all_targets) { @all_targets = true; @seen = nil }
        gui.spacer
        if @transition_source != "*"
          button(gui, "Play source", "play-source") { audition_source(target) }
        end
      end
      destination = @all_targets ? "*" : target
      effective = music.transition(@transition_source, destination)
      rule = effective.copy_with(from: @transition_source, to: destination)
      gui.column(shrink: 0, padding: 10, gap: 6, box: CARD) do
        transition_heading(gui, music, rule, effective)
        transition_timing(gui, rule, effective)
        transition_grid(gui, music, rule)
        transition_fade(gui, rule)
        transition_accent(gui, music, rule)
      end
    end

    # Keep the destination selected so Play state can trigger it immediately.
    private def audition_source(target)
      stop
      @selected = @transition_source
      audition
    ensure
      @selected = target
    end

    private def transition_heading(gui, music, rule, effective)
      gui.row(gap: 5, align: :center, wrap: true, shrink: 0) do
        if !music.transitions.includes?(effective)
          gui.label("Default timing", color: MUTED)
        elsif effective != rule
          gui.label("Inherited from #{effective.from} → #{effective.to}", color: MUTED)
        else
          gui.label("Custom timing", color: PRIMARY)
          gui.spacer
          button(gui, "Reset", "remove-transition") { edit({op: "remove_transition", from: rule.from, to: rule.to}) }
        end
      end
    end

    private def transition_grid(gui, music, rule)
      section(gui, "Start on")
      gui.row(wrap: true, gap: 4, shrink: 0) do
        {"now" => "Immediate", "division" => "Subdivision", "beat" => "Beat", "bar" => "Bar", "loop" => "Stem loop"}.each do |key, label|
          button(gui, label, "grid:#{key}", rule.grid == key) do
            anchor = key == "loop" ? (rule.anchor || music.stems.first.name) : nil
            update_transition(rule.copy_with(grid: key, count: key == "division" ? 2 : 1, anchor: anchor)) unless key == rule.grid
          end
        end
      end
      return if rule.grid == "now"
      if rule.grid == "loop"
        gui.row(wrap: true, gap: 5, shrink: 0) do
          music.stems.each do |stem|
            button(gui, stem.name, "anchor:#{stem.name}", rule.anchor == stem.name) { update_transition(rule.copy_with(anchor: stem.name)) }
          end
        end
      end
      caption = rule.grid == "division" ? "Divisions per beat" : "#{rule.grid.capitalize}s per interval"
      slider(gui, caption, "grid-count", rule.count, 1, {32, rule.count}.max, 1) { |v| update_transition(rule.copy_with(count: v.to_i)) }
    end

    private def transition_fade(gui, rule)
      gui.row(wrap: true, gap: 5, align: :center, shrink: 0) do
        gui.label("Crossfade", color: MUTED)
        button(gui, "Equal power", "curve:power", rule.curve == "equal_power") { update_transition(rule.copy_with(curve: "equal_power")) }
        button(gui, "Linear", "curve:linear", rule.curve == "linear") { update_transition(rule.copy_with(curve: "linear")) }
      end
      slider(gui, "Fade (beats)", "fade", rule.fade_beats, 0, {16.0, rule.fade_beats}.max, 0.125) { |v| update_transition(rule.copy_with(fade_beats: v.to_f64)) }
    end

    private def transition_accent(gui, music, rule)
      gui.row(wrap: true, gap: 5, align: :center, shrink: 0) do
        gui.label("Accent", color: MUTED)
        button(gui, rule.accent ? "Replace with selected clip" : "+ Selected clip", "accent") { update_transition(rule.copy_with(accent: clip_path)) }
        if name = rule.accent
          button(gui, "Listen", "listen-accent") { preview_entry(name, music.bus) }
          button(gui, "Clear", "clear-accent") { update_transition(rule.copy_with(accent: nil, lead_beats: 0.0)) }
        end
      end
      if name = rule.accent
        accent_controls(gui, name)
        slider(gui, "Lead (beats)", "lead", rule.lead_beats, 0, {16.0, rule.lead_beats}.max, 0.125) { |v| update_transition(rule.copy_with(lead_beats: v.to_f64)) }
      end
    end

    private def update_transition(rule)
      edit({op: "set_transition", value: rule.to_json_any})
    end
  end
end
