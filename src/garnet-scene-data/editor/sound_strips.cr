module Garnet::Editor
  class SoundMode
    # Each control carries the runtime default and the useful editing range.
    private INSERTS = {
      "reverb" => [{"mix", 0.25, 0.0, 1.0}, {"room_size", 0.6, 0.0, 1.0}, {"damping", 0.4, 0.0, 1.0}],
      "delay"  => [{"mix", 0.3, 0.0, 1.0}, {"delay_seconds", 0.25, 0.01, 5.0}, {"feedback", 0.35, 0.0, 0.99}, {"damping", 0.2, 0.0, 1.0}],
      "eq"     => [{"low_gain_db", 0.0, -18.0, 18.0}, {"mid_gain_db", 0.0, -18.0, 18.0}, {"high_gain_db", 0.0, -18.0, 18.0},
               {"low_freq_hz", 120.0, 30.0, 500.0}, {"mid_freq_hz", 1000.0, 120.0, 8000.0}, {"high_freq_hz", 6000.0, 1000.0, 20000.0},
               {"low_q", 0.707, 0.1, 10.0}, {"mid_q", 1.0, 0.1, 10.0}, {"high_q", 0.707, 0.1, 10.0}],
      "biquad"               => [{"cutoff_hz", 1000.0, 30.0, 20000.0}, {"q", 0.7071, 0.1, 12.0}, {"gain_db", 0.0, -24.0, 24.0}],
      "compressor"           => [{"threshold_db", -12.0, -60.0, 0.0}, {"ratio", 4.0, 1.0, 20.0}, {"attack_ms", 5.0, 0.1, 100.0}, {"release_ms", 80.0, 1.0, 1000.0}, {"makeup_db", 0.0, -12.0, 24.0}],
      "limiter"              => [{"ceiling_db", -1.0, -24.0, 0.0}, {"release_ms", 40.0, 1.0, 500.0}],
      "distortion"           => [{"drive", 2.0, 1.0, 12.0}, {"mix", 1.0, 0.0, 1.0}, {"bit_depth", 8.0, 1.0, 24.0}],
      "panning"              => [{"pan", 0.0, -1.0, 1.0}, {"smoothing_seconds", 0.005, 0.0, 1.0}],
      "volume"               => [{"gain", 1.0, 0.0, 1.0}, {"smoothing_seconds", 0.005, 0.0, 1.0}],
      "waveshaper"           => [{"mix", 1.0, 0.0, 1.0}, {"drive", 4.0, 1.0, 16.0}],
      "lookahead_compressor" => [{"threshold_db", -12.0, -60.0, 0.0}, {"ratio", 4.0, 1.0, 20.0}, {"attack_ms", 3.0, 0.1, 100.0},
                                 {"release_ms", 80.0, 1.0, 1000.0}, {"knee_db", 6.0, 0.0, 24.0}, {"lookahead_ms", 6.0, 0.0, 20.0}, {"makeup_db", 0.0, -12.0, 24.0}],
      "lookahead_limiter"  => [{"ceiling_db", -1.0, -24.0, 0.0}, {"knee_db", 0.0, 0.0, 24.0}, {"release_ms", 40.0, 1.0, 500.0}, {"lookahead_ms", 6.0, 0.0, 20.0}],
      "convolution_reverb" => [{"mix", 0.35, 0.0, 1.0}, {"duration_seconds", 0.6, 0.05, 3.0}, {"decay", 3.5, 0.1, 12.0}],
      "hrtf_panner"        => [{"azimuth", 0.0, -::Math::PI, ::Math::PI}, {"elevation", 0.0, -::Math::PI / 2, ::Math::PI / 2}, {"distance_gain", 1.0, 0.0, 1.0}],
    }
    private OPTIONS = {
      "biquad"     => {"mode", %w[low_pass high_pass band_pass notch peaking low_shelf high_shelf]},
      "distortion" => {"kind", %w[soft_clip hard_clip foldback bit_crush]},
      "waveshaper" => {"oversample", %w[x2 x4 none]},
    }

    private def mixer_panel(gui, editable)
      unless editable
        section(gui, "Clip audition")
        gui.label("Choose a bus to hear the pinned clip. Open a mixer to edit its processing.", color: MUTED)
      end
      config = @monitor.config
      if editable
        mix_navigation(gui)
        case @mix_page
        when :routing    then return routing_panel(gui, config)
        when :automation then return automation_panel(gui, config)
        end
      end
      strip(gui, "master", "Output", config.master_gain, config.master_effects, editable)
      config.buses.each do |bus|
        strip(gui, bus.name, "→ #{bus.parent}", bus.gain, bus.effects, editable)
      end
      return unless editable
      snapshot_panel(gui, config)
    end

    private def snapshot_panel(gui, config)
      section(gui, "Mix snapshots")
      config.snapshots.each_key do |name|
        gui.row(wrap: true, gap: 5, align: :center, shrink: 0) do
          gui.label(name)
          gui.spacer
          button(gui, "Recall", "recall:#{name}") { edit({op: "recall_snapshot", name: name}) }
          button(gui, "Update", "update:#{name}") { edit({op: "capture_snapshot", name: name}) }
          button(gui, "Remove", "delete-snapshot:#{name}") { edit({op: "remove_snapshot", name: name}) }
        end
      end
      field = input(gui, "Bus or snapshot name", "") { |_| }
      gui.row(wrap: true, gap: 6, shrink: 0) do
        button(gui, "+ Bus", "add-bus") { edit({op: "add_bus", name: field.buffer.text}) }
        button(gui, "Capture mix", "capture") do
          name = field.buffer.text.strip
          raise ArgumentError.new("Use Update to overwrite this snapshot") if config.snapshots.has_key?(name)
          edit({op: "capture_snapshot", name: name})
        end
      end
    end

    private def strip(gui, name, destination, level, effects, editable)
      selected = @route == name
      gui.column(shrink: 0, padding: 8, gap: 4, box: CARD) do
        gui.row(gap: 6, align: :center, shrink: 0, wrap: true) do
          button(gui, name, "bus:#{name}", selected) { editable ? choose_item(name) : (@route = name) }
          gui.label(destination, color: MUTED, size: 11)
          gui.spacer
          button(gui, "Mute", "mute:#{name}", @monitor.muted.includes?(name)) { mute(name) }
          button(gui, "Solo", "solo:#{name}", @monitor.solo == name) { solo(name) }
          gui.label(size: 11, width: 66, revision: -> { @monitor.revision }) { db_label(name) }
        end
        meter(gui, name)
        if editable
          slider(gui, "Gain", "gain:#{name}", level, fader: name) { |value| edit({op: "set_gain", bus: name, gain: value}) }
        end
        unless effects.empty?
          gui.label(effects.join("  →  ") { |effect| effect.bypassed ? "(#{effect.type})" : effect.type }, color: MUTED, size: 11)
        end
      end
    end

    private def strip_controls(gui)
      key = @route
      config = @monitor.config
      strip = config.buses.find { |bus| bus.name == key }
      gui.label(key, size: 15, color: PRIMARY)
      if strip
        section(gui, "Output")
        choices = ["master"] + config.buses.take_while { |item| item.name != key }.map(&.name)
        gui.row(wrap: true, gap: 4, shrink: 0) do
          choices.each do |parent|
            button(gui, parent, "parent:#{parent}", strip.parent == parent) { edit({op: "set_parent", bus: key, parent: parent}) }
          end
        end
        send_panel(gui, strip)
        duck_controls(gui, strip)
      end
      section(gui, "Insert chain")
      (strip ? strip.effects : config.master_effects).each_with_index do |effect, index|
        effect_controls(gui, key, effect, index)
      end
      gui.row(wrap: true, gap: 4, shrink: 0) do
        INSERTS.each_key do |type|
          button(gui, "+ #{type.tr("_", " ")}", "insert:#{type}") { edit({op: "add_effect", bus: key, effect: {type: type}}) }
        end
      end
      button(gui, "Remove bus", "remove-bus") { edit({op: "remove_bus", bus: key}) } if strip
    end

    private def send_panel(gui, strip)
      section(gui, "Aux sends")
      strip.sends.each do |route|
        target = route.target
        gui.row(gap: 5, align: :center, wrap: true, shrink: 0) do
          gui.label(target)
          button(gui, route.pre_fader ? "Pre" : "Post", "tap:#{target}") do
            edit({op: "set_send", bus: strip.name, target: target, gain: route.gain, pre_fader: !route.pre_fader})
          end
          button(gui, "Remove", "remove-send:#{target}") { edit({op: "remove_send", bus: strip.name, target: target}) }
        end
        slider(gui, "Level", "send:#{target}", route.gain) do |v|
          edit({op: "set_send", bus: strip.name, target: target, gain: v, pre_fader: route.pre_fader})
        end
      end
      gui.row(wrap: true, gap: 4, shrink: 0) do
        @monitor.buses.each_key do |name|
          next if name.in?(strip.name, strip.parent, "master") || strip.sends.any?(&.target.==(name))
          button(gui, "+ #{name}", "send:#{name}") { edit({op: "set_send", bus: strip.name, target: name, gain: 0.25}) }
        end
      end
    end

    private def effect_controls(gui, key, effect, index)
      gui.column(shrink: 0, gap: 4, padding: 6, box: CARD) do
        gui.label("#{index + 1}  ·  #{effect.type.tr("_", " ").capitalize}")
        gui.row(wrap: true, gap: 4, shrink: 0) do
          button(gui, effect.bypassed ? "Enable" : "Bypass", "bypass:#{index}", effect.bypassed) do
            edit({op: "set_effect", bus: key, index: index, effect: effect.copy_with(bypassed: !effect.bypassed).to_json_any})
          end
          if index > 0
            button(gui, "Up", "up:#{index}") { edit({op: "move_effect", bus: key, index: index, to: index - 1}) }
          end
          button(gui, "Remove", "remove-effect:#{index}") { edit({op: "remove_effect", bus: key, index: index}) }
        end
        effect_options(gui, key, effect, index)
        INSERTS[effect.type]?.try &.each do |name, default, low, high|
          raw = effect.params[name]?
          value = raw.try(&.as_f?) || raw.try(&.as_i64?.try(&.to_f64)) || default
          step = name == "bit_depth" || name.ends_with?("_hz") ? 1.0 : 0.01
          slider(gui, name.tr("_", " ").capitalize, "effect:#{index}:#{name}", value, low, high, step) do |v|
            set_param(key, effect, index, name, JSON::Any.new(v.to_f64))
          end
        end
      end
    end

    private def effect_options(gui, key, effect, index)
      name, choices = OPTIONS[effect.type]? || return
      current = effect.params[name]?.try(&.as_s?) || choices.first
      gui.row(wrap: true, gap: 4, shrink: 0) do
        choices.each do |option|
          button(gui, option.tr("_", " "), "option:#{index}:#{option}", option == current) do
            set_param(key, effect, index, name, JSON::Any.new(option))
          end
        end
      end
    end

    private def set_param(key, effect, index, name, value)
      item = effect.to_json_any
      item["params"].as_h[name] = value
      edit({op: "set_effect", bus: key, index: index, effect: item})
    end
  end
end
