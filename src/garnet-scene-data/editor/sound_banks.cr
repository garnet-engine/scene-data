module Garnet::Editor
  class SoundMode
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
            @monitor.repeating? ? "Repeating" : "Audition only"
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

    private def pattern_controls(gui)
      gui.row(gap: 5, align: :center, wrap: true, shrink: 0) do
        button(gui, "On interval", "interval", !@after_clip) { @after_clip = false; @seen = nil }
        button(gui, "After clip", "after", @after_clip) { @after_clip = true; @seen = nil }
        button(gui, "Fixed seed", "seed", @fixed_seed) { @fixed_seed = !@fixed_seed; @seen = nil }
      end
      slider(gui, @after_clip ? "Gap (s)" : "Interval (s)", "interval", @pattern_interval, 0.05, 5, 0.05) { |v| @pattern_interval = v.round(3).to_f64.clamp(0.05, 5.0) }
      slider(gui, "Timing variation (%)", "jitter", @pattern_jitter * 100, 0, 90, 1) { |v| @pattern_jitter = v.to_f64 / 100 }
      slider(gui, "Attempts (0 loops)", "count", @pattern_count, 0, 64, 1) { |v| @pattern_count = v.to_i }
    end

    private def change_group(data, name, &)
      value = data["groups"][name].clone
      yield value
      edit({op: "set_group", name: name, value: value})
    end

    private def variation(gui, data, group, entry, index)
      gui.column(shrink: 0, gap: 4, padding: 8, box: CARD) do
        gui.row(gap: 6, align: :center, wrap: true, shrink: 0) do
          gui.label(entry.sound)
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

    private def group_controls(gui, data)
      group = Audio::SfxBank.from_json(data).groups[@selected]? || return
      name = group.name
      section(gui, "Selection policy")
      gui.row(gap: 4, wrap: true, shrink: 0) do
        Audio::SelectionMode.each do |mode|
          next if mode.switch? && group.switch_cases.empty?
          button(gui, mode.wire_name.tr("_", " ").capitalize, "policy:#{mode.wire_name}", group.mode == mode) do
            change_group(data, name) { |raw| raw.as_h["mode"] = JSON::Any.new(mode.wire_name) }
          end
        end
      end
      if group.mode.switch?
        section(gui, group.switch_parameter || "Switch")
        gui.row(gap: 4, wrap: true, shrink: 0) do
          group.switch_cases.each_key do |key|
            button(gui, key, "switch:#{key}", key == (@switch.presence || group.switch_cases.keys.first?)) { @monitor.stop if @monitor.repeating?; @switch = key; @seen = nil }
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
      section(gui, "#{music.bpm.round(1)} BPM  ·  #{music.beats_per_bar} beats per bar  →  #{music.bus}")
      gui.row(wrap: true, gap: 5, shrink: 0) do
        music.states.each_key do |name|
          button(gui, name, "state:#{name}", name == @selected) { choose_item(name) }
        end
      end
      state = music.states[@selected]? || return
      gui.row(gap: 8, wrap: true, shrink: 0) do
        button(gui, "Stem levels", "stems", !@show_transitions) { @show_transitions = false; @seen = nil }
        button(gui, "Transitions", "transitions", @show_transitions) { @show_transitions = true; @seen = nil }
      end
      return transition_panel(gui, music, state.name) if @show_transitions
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
