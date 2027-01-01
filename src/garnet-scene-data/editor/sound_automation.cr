module Garnet::Editor
  class SoundMode
    @mix_page = :channels
    private record Blend, weights : Hash(String, Float64), shares : Hash(String, Float64), target : Audio::MixerSnapshot do
      def self.build(config, weights)
        target = config.blend(weights)
        total = weights.values.sum
        new(weights, weights.transform_values { |v| v / total }, target)
      end

      def snapshot
        {weights: weights, shares: shares, target: target.to_json_any}
      end
    end

    @blend : Blend?
    @blend_name = ""
    @param_from : String?
    @param_to : String?
    @param_name = ""
    @duration_ms = 250.0
    @new_curve = "linear"

    private def reset_mix
      @zone_player = nil
      @monitor.reset_mix
      @scene_audition.try(&.reset_environment(@monitor))
      clear_blend
      @seen = nil
    end

    private def mix_navigation(gui)
      gui.row(wrap: true, gap: 5, align: :center, shrink: 0) do
        {:channels => "Channels", :routing => "Routing", :automation => "Automation", :zones => "Zones"}.each do |page, title|
          button(gui, title, page.to_s, @mix_page == page) { mix_page(page) }
        end
        gui.spacer
        button(gui, "Reset audition", "reset-mix") { reset_mix }
      end
    end

    private def routing_panel(gui, config)
      section(gui, "Signal paths  ·  Select either end to inspect")
      config.buses.each do |bus|
        gui.column(gap: 4, padding: 8, shrink: 0, box: CARD) do
          route_row(gui, bus.name, bus.parent, "#{bus.name}:parent", "Output")
          meter(gui, bus.name)
          bus.sends.each do |send|
            tap = send.pre_fader ? "Pre" : "Post"
            route_row(gui, bus.name, send.target, "#{bus.name}:send:#{send.target}", "#{tap}  ·  #{send.gain.round(2)}")
          end
          if duck = bus.duck
            route_row(gui, duck.source, bus.name, "#{bus.name}:duck", "Sidechain")
            duck_meter(gui, bus.name)
          end
        end
      end
      section(gui, "Master  →  Output")
      meter(gui, "master")
    end

    private def route_row(gui, source, target, id, label)
      gui.row(gap: 6, align: :center, shrink: 0, wrap: true) do
        button(gui, source, "source:#{id}", source == @route) { choose_item(source) }
        gui.panel(grow: 1, height: 1, box: U::BoxStyle.new(fill: MUTED))
        gui.label(label, size: 11, color: MUTED)
        gui.panel(grow: 1, height: 1, box: U::BoxStyle.new(fill: MUTED))
        gui.label("→", color: SIGNAL)
        button(gui, target, "target:#{id}", target == @route) { choose_item(target) }
      end
    end

    private def duck_meter(gui, name)
      gui.label(size: 11, color: SIGNAL, revision: -> { @monitor.revision }) do
        gain = @monitor.mixer.duck_gain(@monitor.buses[name])
        "Gain reduction  ·  #{(-20 * ::Math.log10(gain)).round(1).abs} dB"
      end
    end

    private def duck_controls(gui, bus)
      section(gui, "Duck when active")
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Off", "duck:off", !bus.duck) { edit({op: "remove_duck", bus: bus.name}) }
        @monitor.config.buses.each do |source|
          next if source.name == bus.name
          button(gui, source.name, "duck:#{source.name}", source.name == bus.duck.try(&.source)) do
            settings = bus.duck || Audio::DuckConfig.new(source.name)
            change_duck(bus.name, settings, "source", JSON::Any.new(source.name))
          end
        end
      end
      duck = bus.duck || return
      duck_meter(gui, bus.name)
      {"threshold_db" => {"Threshold (dB)", duck.threshold_db, -96, 0}, "depth_db" => {"Depth (dB)", duck.depth_db, 0, 60},
       "attack_ms" => {"Attack (ms)", duck.attack_ms, 0, 500}, "release_ms" => {"Release (ms)", duck.release_ms, 0, 3000}}.each do |key, setting|
        caption, value, low, high = setting
        slider(gui, caption, "duck:#{key}", value, low, high, 1) do |v|
          change_duck(bus.name, duck, key, JSON::Any.new(v.to_f64))
        end
      end
    end

    private def change_duck(bus, duck, key, value)
      op = duck.to_json_any.as_h
      op["op"] = JSON::Any.new("set_duck")
      op["bus"] = JSON::Any.new(bus)
      op[key] = value
      edit(op)
    end

    private def automation_panel(gui, config)
      section(gui, "Live mix  ·  audition only")
      config.buses.each do |bus|
        gui.row(gap: 6, align: :center, shrink: 0, wrap: true) do
          button(gui, bus.name, "audition:#{bus.name}", @route == bus.name) { choose_item(bus.name) }
          gui.spacer
          gui.label(size: 11, revision: -> { @monitor.revision }) do
            "Gain  #{@monitor.mixer.gain(@monitor.buses[bus.name]).round(2)}"
          end
          meter(gui, bus.name, 110)
        end
      end
      if config.snapshots.size >= 2
        section(gui, "Game parameters")
        config.parameters.each { |name, parameter| parameter_row(gui, name, parameter) }
        new_parameter(gui, config.snapshots.keys)
        blend_panel(gui, config)
      else
        gui.label("Capture two different mixes to create a parameter.", color: MUTED, size: 11)
      end
      snapshot_panel(gui, config)
    end

    private def clear_blend
      @blend = nil
      @blend_name = ""
    end

    private def replay_blend
      sync_mixer_document
      blend = @blend || return
      @monitor.preview_mix(blend.target, Audio::Tween.linear(0.05))
    end

    # Validate the complete request before changing the page or the audition.
    def preview_sound_blend(document : String, weights : Hash(String, Float64))
      file = current
      unless file && file.kind == "mixer" && file.reference == document && @mix == document
        raise ArgumentError.new("Select the open mixer")
      end
      sync_mixer_document
      raise ArgumentError.new("Capture two snapshots first") if @monitor.config.snapshots.size < 2
      raise ArgumentError.new("Use weights from zero to one") unless weights.values.all? { |v| 0.0 <= v <= 1.0 }
      blend = Blend.build(@monitor.config, weights.dup)
      mix_page(:automation)
      @blend = blend
      replay_blend
      blend.snapshot
    end

    private def change_weight(name, value)
      weights = @blend.try(&.weights.dup) || {} of String => Float64
      weights[name] = value.to_f64
      if weights.values.any?(&.positive?)
        @blend = Blend.build(@monitor.config, weights)
        replay_blend
      else
        @blend = nil
        @monitor.reset_mix
      end
    end

    private def blend_panel(gui, config)
      section(gui, "Blend  ·  relative weights")
      gui.column(padding: 8, gap: 5, shrink: 0, box: CARD) do
        config.snapshots.each_key do |name|
          gui.row(gap: 6, align: :center, shrink: 0) do
            gui.column(grow: 1, min_width: 0) do
              slider(gui, name, "weight:#{name}", @blend.try(&.weights[name]?) || 0.0, live: true) { |value| change_weight(name, value) }
            end
            gui.label(width: 52, size: 11, color: SIGNAL, revision: -> { @monitor.revision }) do
              if share = @blend.try(&.shares[name]?)
                "#{(100 * share).round(1)}%"
              else
                "—"
              end
            end
          end
        end
        field = input(gui, "Blend name", @blend_name) { |name| @blend_name = name }
        gui.row(wrap: true, gap: 6, align: :center, shrink: 0) do
          button(gui, "Replay blend", "preview-blend") { replay_blend }
          button(gui, "Save blend", "save-blend", true) do
            sync_mixer_document
            blend = @blend || raise ArgumentError.new("Set a blend weight first")
            edit({op: "capture_blend", name: field.buffer.text, weights: blend.weights})
          end
          gui.label(size: 11, color: MUTED, revision: -> { @monitor.revision }) do
            if target = @blend.try(&.target)
              "#{target.bus_gains.size} gains · #{target.sends.size} sends · #{target.inserts.size} controls"
            else
              "Raise a weight to preview"
            end
          end
        end
      end
    end

    private def parameter_row(gui, name, parameter)
      gui.column(shrink: 0, padding: 8, gap: 5, box: CARD) do
        gui.row(gap: 5, align: :center, wrap: true, shrink: 0) do
          gui.label(name, size: 14)
          gui.spacer
          button(gui, parameter.from, "from:#{name}") { audition_endpoint(name, 0.0) }
          gui.label("→", color: MUTED)
          button(gui, parameter.to, "to:#{name}") { audition_endpoint(name, 1.0) }
          button(gui, "Remove", "remove-param:#{name}") { edit({op: "remove_parameter", name: name}) }
        end
        slider(gui, "Preview", "preview:#{name}", @monitor.parameter_values[name]? || 0.0, live: true) { |v| @monitor.preview_parameter(name, v) }
        curve_editor(gui, name, parameter.curve) do |curve|
          edit({op: "set_parameter", name: name, from: parameter.from, to: parameter.to, transition_ms: parameter.transition_ms, curve: curve})
        end
        slider(gui, "Transition (ms)", "time:#{name}", parameter.transition_ms, 0, 5000, 10) do |value|
          edit({op: "set_parameter", name: name, from: parameter.from, to: parameter.to, transition_ms: value, curve: parameter.curve})
        end
      end
    end

    private def curve_editor(gui, id, selected, &change : String ->)
      curve = Audio::MixParameter::CURVES[selected]
      gui.row(gap: 8, align: :center, shrink: 0, wrap: true) do
        graph = gui.panel(width: 74, height: 36, shrink: 0, box: CARD)
        graph << U::Semantics.new(:image, "Transition easing · #{selected.tr("_", " ")}", test_id: "sound-transition:#{id}")
        graph << U::ContentPaint.new do |canvas, width, height|
          step = (width - 8) / 64
          65.times do |i|
            y = 4 + (1 - curve.apply(i / 64.0)) * (height - 8)
            quad(canvas, 4 + i * step, y - 1, step + 1, 2, SIGNAL)
          end
        end
        Audio::MixParameter::CURVES.each_key do |key|
          button(gui, key.tr("_", " ").capitalize, "easing:#{id}:#{key}", key == selected) { change.call(key) }
        end
      end
    end

    private def audition_endpoint(name, value)
      @monitor.preview_parameter(name, value)
      @seen = nil
    end

    private def new_parameter(gui, names)
      @param_from = names.first unless names.includes?(@param_from)
      @param_to = names[1] unless names.includes?(@param_to)
      name = input(gui, "New game parameter", @param_name) { |value| @param_name = value }
      {"From" => @param_from, "To" => @param_to}.each do |label, selected|
        gui.row(gap: 5, wrap: true, align: :center, shrink: 0) do
          gui.label(label, width: 42, size: 11)
          names.each do |key|
            button(gui, key, "endpoint:#{label}:#{key}", key == selected) do
              label == "From" ? (@param_from = key) : (@param_to = key)
              @seen = nil
            end
          end
        end
      end
      curve_editor(gui, "draft", @new_curve) do |key|
        @new_curve = key
        @seen = nil
      end
      slider(gui, "Transition (ms)", "duration", @duration_ms, 0, 5000, 10) { |v| @duration_ms = v.to_f64 }
      button(gui, "+ Parameter", "add-parameter") do
        key = name.buffer.text.strip
        raise ArgumentError.new("Parameter already exists") if @monitor.config.parameters.has_key?(key)
        edit({op: "set_parameter", name: key, from: @param_from, to: @param_to, transition_ms: @duration_ms, curve: @new_curve})
        @param_name = "" if @notice.empty?
      end
    end
  end
end
