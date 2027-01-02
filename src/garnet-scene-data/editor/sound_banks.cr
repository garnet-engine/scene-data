module Garnet::Editor
  class SoundMode
    private def play_group(file, pattern, output)
      cancel_stream_scan
      bank = Audio::SfxBank.from_json(file.document.tree)
      name = @selected || raise ArgumentError.new("Create a group from a clip first")
      group = bank.groups[name]
      files = prepare_clips(group.entries.map(&.sound).uniq!)
      params = {} of String => String
      group.switch_parameter.try { |key| params[key] = @switch.presence || group.switch_cases.keys.first? || "" }
      settings = @draft_pattern
      unless pattern
        @monitor.trigger(bank, @loaded, name, params, streams: @clip_streams)
        @monitor.listen if output
        return
      end
      measured = settings.after_clip ? files : [] of String
      prepare_streams(file, measured, measured) do |streams|
        @clip_streams.merge!(streams)
        @monitor.run_pattern(bank, @loaded, name, params, settings: settings, intensity: @pattern_intensity, streams: @clip_streams)
        @monitor.listen if output
      end
    end

    private def bank_panel(gui, data)
      bank = Audio::SfxBank.from_json(data)
      section(gui, "Variation groups")
      gui.row(gap: 5, shrink: 0, wrap: true) do
        bank.groups.each_key do |name|
          button(gui, name, "group:#{name}", name == @selected) { choose_item(name) }
        end
      end
      field = input(gui, "Group name", "") { |_| }
      button(gui, "+ Group from selected clip", "add-group") do
        name = field.buffer.text.strip
        raise ArgumentError.new("Group already exists") if bank.groups.has_key?(name)
        entry = Audio::VariationEntry.new(clip_path)
        edit({op: "set_group", name: name, value: Audio::SfxGroup.new(name, [entry]).to_json_any})
        choose_item(name) if @notice.empty?
      end
      group = bank.groups[@selected]? || return
      pattern_panel(gui)
      section(gui, "#{group.name}  →  #{group.bus}")
      group.entries.each_with_index do |entry, index|
        variation(gui, data, group, entry, index)
      end
      button(gui, "+ Add selected clip", "add-entry") do
        change_group(data, group.name) { |value| value["entries"].as_a << Audio::VariationEntry.new(clip_path).to_json_any }
      end
    end

    private def pattern_panel(gui)
      gui.column(shrink: 0, padding: 8, gap: 5, box: CARD) do
        gui.row(align: :center, wrap: true, gap: 6, shrink: 0) do
          button(gui, "Run pattern", "repeat", true) { audition(pattern: true) }
          button(gui, @show_pattern ? "Hide settings" : "Timing & history", "timing", @show_pattern) { @show_pattern = !@show_pattern; @seen = nil }
          gui.spacer
          gui.label(size: 11, color: MUTED, revision: -> { @monitor.revision }) do
            @monitor.repeating? ? "Repeating" : pattern_status
          end
        end
        if @show_pattern
          pattern_controls(gui)
          gui.label(size: 11, color: MUTED, revision: -> { @monitor.revision }) do
            "Recent triggers  ·  #{@monitor.attempts} attempts  ·  #{@monitor.skipped} skipped"
          end
          5.times do |index|
            gui.label(size: 11, shrink: 0, color: index.zero? ? SIGNAL : MUTED, revision: -> { @monitor.revision }) do
              @monitor.events[-index - 1]?.try(&.summary(@monitor.mixer.sample_rate, @monitor.history_start)) || "—"
            end
          end
        end
      end
    end

    private def sync_pattern(file)
      key = {@reference, @selected}
      saved = nil
      if file && file.kind == "sfxbank" && (name = @selected)
        saved = file.document.tree["groups"][name]?.try(&.["pattern"]?).try { |raw| Audio::BankPattern.from_json_any(raw) }
      end
      return if key == @pattern_key && @saved_pattern == saved
      @pattern_key = key
      @saved_pattern = saved
      revert_pattern
    end

    private def revert_pattern
      preview_intensity(0.0)
      self.pattern_draft = @saved_pattern || Audio::BankPattern.new
    end

    private def apply_pattern
      return unless current.try(&.kind) == "sfxbank" && @selected
      edit({op: "set_pattern", name: @selected, value: @draft_pattern.to_json_any})
    end

    private def pattern_status
      return "Audition only" unless @saved_pattern
      @saved_pattern == @draft_pattern ? "On group" : "Preview edited"
    end

    private def pattern_draft=(value)
      cancel_stream_scan if value != @draft_pattern && current.try(&.kind) == "sfxbank"
      @monitor.stop if @monitor.repeating? && value != @draft_pattern
      @draft_pattern = value
      @seen = nil
    end

    private def preview_intensity(value)
      @pattern_intensity = value
      @monitor.run.try(&.intensity=(value))
    end

    private def dynamics_controls(gui, settings, minimum)
      dynamics = settings.dynamics
      gui.row(wrap: true, align: :center, gap: 6, shrink: 0) do
        button(gui, dynamics ? "Disable intensity" : "+ Gameplay intensity", "dynamics", !!dynamics) do
          target = dynamics ? nil : Audio::BankDynamics.new({settings.interval / 2, minimum}.max)
          @pattern_intensity = 0.0
          self.pattern_draft = settings.copy_with(dynamics: target)
        end
        if dynamics
          Audio::BankDynamics::CURVES.each do |key|
            button(gui, key.tr("_", " ").capitalize, "curve:#{key}", dynamics.curve == key) do
              self.pattern_draft = settings.copy_with(dynamics: dynamics.copy_with(curve: key))
            end
          end
        end
      end
      return unless dynamics
      slider(gui, settings.after_clip ? "Gap at 100% (s)" : "Interval at 100% (s)", "full-interval", dynamics.interval, minimum, 10, 0.05) do |v|
        self.pattern_draft = settings.copy_with(dynamics: dynamics.copy_with(interval: v.to_f64.round(3).clamp(minimum, 10.0)))
      end
      {false, true}.each do |full|
        endpoint = full ? "100%" : "0%"
        gui.row(gap: 8, shrink: 0) do
          gui.column(grow: 1, basis: 0, min_width: 0) do
            slider(gui, "Gain #{endpoint}", "gain-#{endpoint}", full ? dynamics.gain_to : dynamics.gain_from) do |v|
              change = full ? dynamics.copy_with(gain_to: v.to_f64.round(3)) : dynamics.copy_with(gain_from: v.to_f64.round(3))
              self.pattern_draft = settings.copy_with(dynamics: change)
            end
          end
          gui.column(grow: 1, basis: 0, min_width: 0) do
            slider(gui, "Pitch #{endpoint}", "pitch-#{endpoint}", full ? dynamics.pitch_to : dynamics.pitch_from, 0.1, 4) do |v|
              change = full ? dynamics.copy_with(pitch_to: v.to_f64.round(3)) : dynamics.copy_with(pitch_from: v.to_f64.round(3))
              self.pattern_draft = settings.copy_with(dynamics: change)
            end
          end
        end
      end
      intensity_preview(gui, settings, dynamics)
    end

    private def intensity_preview(gui, settings, dynamics)
      # Sample the runtime curve with normalized endpoints, even for a flat authored interval.
      curve = dynamics.copy_with(interval: 1.0)
      graph = gui.panel(height: 50, shrink: 0, box: CARD)
      graph << U::Semantics.new(:image, "Intensity response", test_id: "sound-intensity-response")
      graph << U::ContentPaint.new do |canvas, width, height|
        step = (width - 8) / 80
        81.times do |index|
          y = 4 + (1 - curve.at(0.0, index / 80.0).interval) * (height - 8)
          quad(canvas, 4 + index * step, y - 1, step, 2, SIGNAL)
        end
        x = 4 + @pattern_intensity * (width - 8)
        y = 4 + (1 - curve.at(0.0, @pattern_intensity).interval) * (height - 8)
        quad(canvas, x, 0, 1, height, PRIMARY)
        quad(canvas, x - 3, y - 3, 6, 6, PRIMARY)
      end
      slider(gui, "Live intensity (%)", "intensity", @pattern_intensity * 100, 0, 100, 1, live: true) do |value|
        preview_intensity(value.to_f64 / 100)
      end
      gui.label(size: 11, color: SIGNAL, shrink: 0) do
        point = settings.at(@pattern_intensity)
        "#{settings.after_clip ? "Gap" : "Interval"} #{point.interval.round(3)} s  ·  Gain ×#{point.gain.round(2)}  ·  Pitch ×#{point.pitch.round(2)}"
      end
    end

    private def spacing_label(settings)
      name = settings.after_clip ? "Gap" : "Interval"
      settings.dynamics ? "#{name} at 0% (s)" : "#{name} (s)"
    end

    private def pattern_controls(gui)
      settings = @draft_pattern
      gui.row(gap: 5, align: :center, wrap: true, shrink: 0) do
        button(gui, "On interval", "interval", !settings.after_clip) do
          dynamics = @draft_pattern.dynamics
          dynamics = dynamics.copy_with(interval: 0.05) if dynamics && dynamics.interval < 0.05
          self.pattern_draft = @draft_pattern.copy_with(after_clip: false, interval: {0.05, @draft_pattern.interval}.max, dynamics: dynamics)
        end
        button(gui, "After clip", "after", settings.after_clip) { self.pattern_draft = @draft_pattern.copy_with(after_clip: true) }
        button(gui, "Fixed seed", "seed", !settings.seed.nil?) do
          self.pattern_draft = @draft_pattern.copy_with(seed: @draft_pattern.seed ? nil : 1_i64)
        end
      end
      minimum = settings.after_clip ? 0.0 : 0.05
      slider(gui, spacing_label(settings), "interval", settings.interval, minimum, 10, 0.05) do |v|
        self.pattern_draft = @draft_pattern.copy_with(interval: v.to_f64.round(3).clamp(minimum, 10.0))
      end
      slider(gui, "Start delay (s)", "delay", settings.delay, 0, 10, 0.05) { |v| self.pattern_draft = @draft_pattern.copy_with(delay: v.to_f64.round(3)) }
      slider(gui, "Timing variation (%)", "jitter", settings.jitter * 100, 0, 90, 1) { |v| self.pattern_draft = @draft_pattern.copy_with(jitter: v.to_f64 / 100) }
      slider(gui, "Attempts (0 loops)", "count", settings.count, 0, 128, 1) { |v| self.pattern_draft = @draft_pattern.copy_with(count: v.to_i) }
      dynamics_controls(gui, settings, minimum)
      gui.row(gap: 5, align: :center, wrap: true, shrink: 0) do
        button(gui, "Apply to group", "apply-pattern", true) { apply_pattern }
        button(gui, "Revert", "reset-pattern") { revert_pattern }
        if @saved_pattern
          button(gui, "Remove pattern", "remove-pattern") { edit({op: "remove_pattern", name: @selected}) }
        end
      end
    end

    private def change_group(data, name, &)
      value = data["groups"][name].clone
      yield value
      edit({op: "set_group", name: name, value: value})
    end

    private def variation(gui, data, group, entry, index)
      gui.column(shrink: 0, gap: 4, padding: 8, box: CARD) do
        gui.row(gap: 6, align: :center, wrap: true, shrink: 0) do
          gui.label("#{index + 1}. #{entry.sound}")
          if @clip_streams.has_key?(entry.sound)
            gui.label("Stream", size: 11, color: SIGNAL)
          elsif @loaded.has_key?(entry.sound)
            gui.label("PCM", size: 11, color: MUTED)
          end
          gui.spacer
          button(gui, "Listen", "entry:#{index}") { preview_entry(entry.sound, group.bus) }
          if group.entries.size > 1 && group.switch_cases.empty?
            button(gui, "Remove", "remove-entry:#{index}") do
              change_group(data, group.name) { |value| value["entries"].as_a.delete_at(index) }
            end
          end
        end
        {"weight" => {entry.weight, 0.01, 10.0}, "gain" => {entry.gain.to_f64, 0.0, 1.0}, "pitch" => {entry.pitch.to_f64, 0.1, 4.0}}.each do |key, bounds|
          slider(gui, key.capitalize, "#{key}:#{index}", bounds[0], bounds[1], bounds[2]) do |value|
            change_group(data, group.name) { |raw| raw["entries"][index].as_h[key] = JSON::Any.new(value.to_f64) }
          end
        end
      end
    end

    private VOICE_ACTIONS = {"reject" => "Skip new", "stop_oldest" => "Stop oldest", "stop_quietest" => "Stop quietest"}

    private def selected_bank_group
      file = current || return
      return unless file.kind == "sfxbank"
      name = @selected || return
      value = file.document.tree["groups"][name]? || return
      Audio::SfxGroup.from_json_any(name, value)
    end

    private def setup_bank_selection
      Audio::SelectionMode.each do |mode|
        key = mode.wire_name
        context.commands.register("sound.select_#{key}", "Variation selection · #{key.tr("_", " ").capitalize}", category: "Sound", mode: "sound",
          enabled: -> { current.try(&.kind) == "sfxbank" && !@selected.nil? && (!mode.switch? || !!selected_bank_group.try { |group| !group.switch_cases.empty? }) }) do
          edit({op: "set_selection", name: @selected, mode: key})
        end
      end
    end

    private def repeat_controls(gui, group)
      return unless group.mode.weighted_no_repeat? || group.mode.shuffle?
      if group.mode.shuffle?
        gui.label("Each entry plays once per cycle.", size: 11, color: MUTED)
      end
      last = group.repeat_window
      if last.zero?
        gui.label("Add another entry to avoid repeats.", size: 11, color: MUTED)
        return
      end
      gui.row(wrap: true, gap: 4, align: :center, shrink: 0) do
        gui.label("Avoid last #{last}", size: 12)
        if last > 1
          button(gui, "Fewer", "avoid-less") { set_avoidance(group, last - 1) }
        end
        if last < group.entries.size - 1
          button(gui, "More", "avoid-more") { set_avoidance(group, last + 1) }
        end
        if group.avoid_last != last
          button(gui, "Reset saved #{group.avoid_last}", "avoid-reset") { set_avoidance(group, last) }
        end
      end
    end

    private def set_avoidance(group, count)
      edit({op: "set_selection", name: group.name, mode: group.mode.wire_name, avoid_last: count})
    end

    private def setup_voice_policies
      VOICE_ACTIONS.each do |key, label|
        context.commands.register("sound.voice_#{key}", "Full variation group · #{label}", category: "Sound", mode: "sound",
          enabled: -> { current.try(&.kind) == "sfxbank" && !@selected.nil? }) do
          edit({op: "set_voice_policy", name: @selected, policy: key})
        end
      end
    end

    private def voice_controls(gui, group)
      section(gui, "When the group is full")
      gui.row(wrap: true, gap: 4, shrink: 0) do
        VOICE_ACTIONS.each do |key, label|
          button(gui, label, "voice-policy:#{key}", group.voice_policy == key) do
            edit({op: "set_voice_policy", name: group.name, policy: key})
          end
        end
      end
      return if group.voice_policy == "reject"
      gui.row(wrap: true, gap: 4, align: :center, shrink: 0) do
        gui.label("Fade out", size: 11, color: MUTED)
        {0, 10, 50, 100}.each do |duration|
          button(gui, duration.zero? ? "Cut" : "#{duration} ms", "voice-release:#{duration}", group.voice_release_ms == duration) do
            set_voice_release(group, duration)
          end
        end
      end
      gui.row(wrap: true, gap: 4, align: :center, shrink: 0) do
        field = input(gui, "Voice release", "", caption: "#{group.voice_release_ms} ms", min_width: 60) { |_| }
        button(gui, "Set ms", "voice-release-set") do
          duration = field.buffer.text.strip.to_f? || raise ArgumentError.new("Enter the fade duration in milliseconds")
          raise ArgumentError.new("Fade must be 0 to 60000 ms") unless (0.0..60000.0).includes?(duration)
          set_voice_release(group, duration)
        end
      end
    end

    private def set_voice_release(group, duration)
      edit({op: "set_voice_policy", name: group.name, policy: group.voice_policy, release_ms: duration})
    end

    private def group_controls(gui, data)
      group = Audio::SfxBank.from_json(data).groups[@selected]? || return
      name = group.name
      section(gui, "Bank audition")
      loading_controls(gui, "sfxbank", "bank")
      section(gui, "Selection policy")
      gui.row(gap: 4, wrap: true, shrink: 0) do
        Audio::SelectionMode.each do |mode|
          next if mode.switch? && group.switch_cases.empty?
          button(gui, mode.wire_name.tr("_", " ").capitalize, "policy:#{mode.wire_name}", group.mode == mode) do
            edit({op: "set_selection", name: name, mode: mode.wire_name})
          end
        end
      end
      repeat_controls(gui, group)
      if group.mode.switch?
        section(gui, group.switch_parameter || "Switch")
        gui.row(gap: 4, wrap: true, shrink: 0) do
          group.switch_cases.each_key do |key|
            button(gui, key, "switch:#{key}", key == (@switch.presence || group.switch_cases.keys.first?)) { cancel_stream_scan; @monitor.stop if @monitor.repeating?; @switch = key; @seen = nil }
          end
        end
      end
      switch_controls(gui, data, group)
      section(gui, "Playback")
      {"gain" => {group.gain.to_f64, 0.0, 1.0}, "pitch" => {group.pitch.to_f64, 0.1, 4.0},
       "pitch_jitter" => {group.pitch_jitter.to_f64, 0.0, 1.0}, "gain_jitter" => {group.gain_jitter.to_f64, 0.0, 1.0},
       "cooldown_seconds" => {group.cooldown_seconds, 0.0, 5.0}, "max_voices" => {group.max_voices.to_f64, 1.0, 64.0}}.each do |key, bounds|
        slider(gui, key.tr("_", " ").capitalize, key, bounds[0], bounds[1], bounds[2], key == "max_voices" ? 1 : 0.01) do |v|
          change_group(data, name) { |raw| raw.as_h[key] = key == "max_voices" ? JSON::Any.new(v.to_i64) : JSON::Any.new(v.to_f64) }
        end
      end
      voice_controls(gui, group)
      section(gui, "Route  ·  #{group.bus}")
      gui.row(wrap: true, gap: 4, shrink: 0) do
        @monitor.buses.each_key do |key|
          button(gui, key, "route:#{key}", key == group.bus) do
            change_group(data, name) { |raw| raw.as_h["bus"] = JSON::Any.new(key) }
          end
        end
      end
      button(gui, "Remove group", "remove-group") { edit({op: "remove_group", name: name}) }
    end

    private def switch_controls(gui, data, group)
      section(gui, "Switch routing")
      parameter = input(gui, "Game parameter", group.switch_parameter || "") { |_| }
      choice = input(gui, "Case value", "") { |_| }
      group.entries.each_with_index do |entry, index|
        button(gui, "Assign to #{File.basename(entry.sound)}", "assign:#{index}") do
          param = parameter.buffer.text.strip.presence || raise ArgumentError.new("Enter a parameter")
          key = choice.buffer.text.strip.presence || raise ArgumentError.new("Enter a case value")
          change_group(data, group.name) do |raw|
            raw.as_h["mode"] = JSON::Any.new("switch")
            raw.as_h["switch_parameter"] = JSON::Any.new(param)
            (raw.as_h["switch_cases"] ||= JSON.parse("{}")).as_h[key] = JSON::Any.new(index.to_i64)
          end
          @switch = key
        end
      end
      group.switch_cases.each do |key, index|
        gui.row(gap: 4, align: :center, wrap: true, shrink: 0) do
          gui.label("#{key} → #{File.basename(group.entries[index].sound)}", size: 11)
          button(gui, "Unassign", "unassign:#{key}") do
            change_group(data, group.name) do |raw|
              cases = raw["switch_cases"].as_h
              cases.delete(key)
              raw.as_h["mode"] = JSON::Any.new("weighted_no_repeat") if cases.empty? && group.mode.switch?
            end
            @switch = ""
          end
        end
      end
    end

    private def music_panel(gui, data)
      music = Audio::AdaptiveMusic.from_json(data)
      tempo = @music_page == :playlist ? "Section tempos" : "#{music.bpm.round(1)} BPM"
      section(gui, "#{tempo}  ·  #{music.beats_per_bar} beats per bar  →  #{music.bus}")
      gui.row(gap: 8, wrap: true, shrink: 0) do
        button(gui, "Stem levels", "stems", @music_page == :stems) { music_page(:stems) }
        button(gui, "Transitions", "transitions", @music_page == :transitions) { music_page(:transitions) }
        button(gui, "Playlist", "playlist", @music_page == :playlist) { music_page(:playlist) }
      end
      return playlist_panel(gui, music) if @music_page == :playlist
      gui.row(wrap: true, gap: 5, shrink: 0) do
        music.states.each_key do |name|
          button(gui, name, "state:#{name}", name == @selected) { choose_item(name) }
        end
      end
      state = music.states[@selected]? || return
      return transition_panel(gui, music, state.name) if @music_page == :transitions
      section(gui, "Stem levels  ·  #{state.name}")
      music.stems.each do |stem|
        gui.column(shrink: 0, padding: 8, gap: 4, box: CARD) do
          gui.row(gap: 5, align: :center, wrap: true, shrink: 0) do
            gui.label(stem.name)
            gui.label(stem.sound, color: MUTED)
            gui.spacer
            button(gui, "Listen", "stem:#{stem.name}") { preview_entry(stem.sound, music.bus) }
            if music.stems.size > 1
              button(gui, "Remove", "remove-stem:#{stem.name}") { edit({op: "remove_stem", name: stem.name}) }
            end
          end
          slider(gui, "Level", "stem:#{stem.name}", state.stem_gains[stem.name]? || 0_f32) do |v|
            value = data["states"][state.name].clone
            (value.as_h["stem_gains"] ||= JSON.parse("{}")).as_h[stem.name] = JSON::Any.new(v.to_f64)
            edit({op: "set_state", name: state.name, value: value})
          end
        end
      end
      gui.label("Play another state during playback to hear its transition.", color: MUTED, size: 11)
    end

    private def music_controls(gui, data)
      music = Audio::AdaptiveMusic.from_json(data)
      return section_controls(gui, music) if @music_page == :playlist
      state = music.states[@selected]? || return
      section(gui, "Tempo")
      slider(gui, "BPM", "tempo", music.bpm, 30, 300, 1) { |v| edit({op: "set_tempo", bpm: v, beats_per_bar: music.beats_per_bar}) }
      slider(gui, "Beats per bar", "beats", music.beats_per_bar, 1, 16, 1) { |v| edit({op: "set_tempo", bpm: music.bpm, beats_per_bar: v.to_i}) }
      section(gui, "Route  ·  #{music.bus}")
      gui.row(gap: 4, wrap: true, shrink: 0) do
        @monitor.buses.each_key do |key|
          button(gui, key, "route:#{key}", key == music.bus) { edit({op: "set_bus", bus: key}) }
        end
      end
      section(gui, "Start  ·  #{music.initial_state}")
      if state.name != music.initial_state
        button(gui, "Make initial state", "initial") { edit({op: "set_initial_state", name: state.name}) }
        button(gui, "Remove state", "remove-state") { edit({op: "remove_state", name: state.name}) }
      end
      field = input(gui, "New state or stem name", "") { |_| }
      button(gui, "Duplicate state", "duplicate-state") do
        name = field.buffer.text.strip
        raise ArgumentError.new("State already exists") if music.states.has_key?(name)
        edit({op: "set_state", name: name, value: data["states"][state.name]})
        choose_item(name) if @notice.empty?
      end
      button(gui, "+ Stem from selected clip", "add-stem") do
        name = field.buffer.text.strip
        raise ArgumentError.new("Stem already exists") if music.stems.any? { |stem| stem.name == name }
        edit({op: "set_stem", name: name, value: Audio::MusicStem.new(name, clip_path).to_json_any})
      end
    end
  end
end
