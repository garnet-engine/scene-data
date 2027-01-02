module Garnet::Editor
  class SoundMode
    @snapshot_links = {} of String => Array(Array(String))
    @snapshot_replacement : String?
    @curve_snapshot : String?
    @curve_target : Audio::MixTarget?

    private SHAPES = {
      "Linear" => Audio::MixCurve.new(1.0 / 3, 2.0 / 3),
      "Smooth" => Audio::MixCurve.new(0.0, 1.0),
      "Early"  => Audio::MixCurve.new(1.0, 1.0),
      "Late"   => Audio::MixCurve.new(0.0, 0.0),
    }

    private def next_snapshot
      names = @monitor.config.snapshots.keys
      mix_page(:channels)
      open_snapshot(names[((names.index(@curve_snapshot) || -1) + 1) % names.size])
    end

    private def open_snapshot(name)
      @snapshot_replacement = nil
      @curve_snapshot = name
      @curve_target = nil
      if name
        snapshot = @monitor.config.snapshots[name]
        buses = snapshot.bus_gains.keys + snapshot.sends.keys.map(&.bus) + snapshot.inserts.keys.map(&.bus)
        choose_item(buses.first) unless buses.empty? || buses.includes?(@route)
      end
      @seen = nil
    end

    private def snapshot_value(snapshot, target)
      case target
      in String              then snapshot.bus_gains[target]?.try(&.to_f64)
      in Audio::SendTarget   then snapshot.sends[target]?.try(&.to_f64)
      in Audio::InsertTarget then snapshot.inserts[target]?
      end
    end

    private def snapshot_selection(snapshot)
      base = @monitor.config.capture_snapshot("Base")
      controls = {} of Audio::MixTarget => String
      controls[@route] = "Gain"
      base.sends.each_key { |key| controls[key] = "Send → #{key.target}" if key.bus == @route }
      base.inserts.each_key do |key|
        controls[key] = "#{key.index + 1} · #{key.type} / #{key.param}".tr("_", " ") if key.bus == @route
      end
      selected = @curve_target
      target = if selected && controls.has_key?(selected)
                 selected
               else
                 controls.each_key.find { |key| snapshot_value(snapshot, key) } || @route
               end
      authored = snapshot_value(base, target) || raise ArgumentError.new("Unknown mixer control")
      {controls, target, authored, snapshot_value(snapshot, target)}
    end

    private def editing_snapshot?
      rack_editable? && @mix_page.in?(:channels, :automation) && @monitor.config.snapshots.has_key?(@curve_snapshot)
    end

    private def duplicate_selected_snapshot
      name = @curve_snapshot || return
      name_snapshot(name, "", true)
    end

    private def name_snapshot(name, text, duplicate)
      target = text.strip
      if duplicate && target.empty?
        target = "#{name} copy"
        number = 2
        while @monitor.config.snapshots.has_key?(target)
          target = "#{name} copy #{number}"
          number += 1
        end
      end
      edit({op: duplicate ? "duplicate_snapshot" : "rename_snapshot", name: name, to: target})
      return unless @notice.empty?
      redirect_endpoints(name, target) unless duplicate
      @curve_snapshot = target
    end

    private def redirect_endpoints(name, target)
      @param_from = target if @param_from == name
      @param_to = target if @param_to == name
    end

    private def snapshot_library(gui, name)
      gui.row(wrap: true, gap: 5, align: :center, shrink: 0) do
        field = input(gui, "Snapshot name", "", min_width: 120) { |_| }
        button(gui, "Rename", "snapshot-rename") { name_snapshot(name, field.buffer.text, false) }
        button(gui, "Duplicate", "snapshot-duplicate") { name_snapshot(name, field.buffer.text, true) }
      end
      links = @snapshot_links[name]? || return
      section(gui, "Used in this mixer")
      links.each do |path|
        label = if path.first == "parameters"
                  "Parameter · #{path[1]} · #{path.last}"
                elsif path.last == "outside"
                  "Outside all zones"
                else
                  "Zone · #{path[2]}"
                end
        gui.label(label, size: 12, shrink: 0)
      end
      replacement_panel(gui, name)
    end

    private def replacement_panel(gui, name)
      config = @monitor.config
      options = config.snapshots.keys.reject do |id|
        id == name || config.parameters.any? do |_, param|
          (param.from == name && param.to == id) || (param.to == name && param.from == id)
        end
      end
      if options.empty?
        gui.label("Add a snapshot or change parameter endpoints before removal.", size: 11, color: MUTED)
        return
      end
      gui.row(wrap: true, gap: 5, align: :center, shrink: 0) do
        gui.label("Replace uses with", size: 11, color: MUTED)
        options.each do |id|
          button(gui, id, "snapshot-replace:#{id}", @snapshot_replacement == id) { @snapshot_replacement = id; @seen = nil }
        end
      end
      return unless target = @snapshot_replacement
      gui.row(wrap: true, gap: 5, align: :center, shrink: 0) do
        gui.label("#{name} → #{target}", size: 12)
        button(gui, "Replace and remove", "snapshot-confirm-replace") do
          edit({op: "remove_snapshot", name: name, replacement: target})
          if @notice.empty?
            redirect_endpoints(name, target)
            open_snapshot(target)
          end
        end
        button(gui, "Cancel", "snapshot-cancel-replace") { @snapshot_replacement = nil; @seen = nil }
      end
    end

    private def snapshot_editor_state
      name = @curve_snapshot || return
      return unless editing_snapshot?
      snapshot = @monitor.config.snapshots[name]? || return
      _, target, base, saved = snapshot_selection(snapshot)
      {name: name, uses: @snapshot_links[name]? || [] of Array(String), control: control_json(target), base: base, saved: saved, curve: snapshot.curves[target]?.try(&.to_json_any)}
    end

    private def snapshot_curves(gui, name, snapshot)
      controls, target, base, saved = snapshot_selection(snapshot)
      gui.column(padding: 8, gap: 6, shrink: 0, box: CARD) do
        section(gui, "Edit #{name}")
        snapshot_library(gui, name)
        gui.row(gap: 4, wrap: true, shrink: 0) do
          @monitor.buses.each_key do |id|
            button(gui, id, "curve-bus:#{id}", id == @route) { @curve_target = nil; choose_item(id) }
          end
        end
        gui.row(gap: 4, wrap: true, shrink: 0) do
          controls.each do |key, label|
            title = snapshot.curves.has_key?(key) ? "#{label} •" : label
            title = "+ #{label}" unless snapshot_value(snapshot, key)
            button(gui, title, "curve-control:#{label}", key == target) { @curve_target = key; @seen = nil }
          end
        end
        snapshot_value_panel(gui, name, target, base, saved)
        if saved
          section(gui, "Transition into #{name}")
          shape_panel(gui, name, target, snapshot.curves[target]?)
        end
      end
    end

    private def control_json(target)
      case target
      in String              then {kind: "gain", bus: target}
      in Audio::SendTarget   then {kind: "send", bus: target.bus, target: target.target}
      in Audio::InsertTarget then {kind: "insert", bus: target.bus, index: target.index, type: target.type, param: target.param}
      end
    end

    private def save_curve(name, target, curve)
      edit({op: "set_snapshot_curve", name: name, control: control_json(target), curve: curve.try(&.to_json_any)})
    end

    private def save_snapshot_value(name, target, value)
      @curve_target = target
      edit({op: "set_snapshot_value", name: name, control: control_json(target), value: value})
    end

    private def hear_snapshot_value(target, value)
      sample = Audio::MixerSnapshot.new("Compare", {} of String => Float32)
      case target
      in String              then sample.bus_gains[target] = value.to_f32
      in Audio::SendTarget   then sample.sends[target] = value.to_f32
      in Audio::InsertTarget then sample.inserts[target] = value
      end
      @monitor.preview_mix(sample, Audio::Tween.instant)
    end

    private def audition_value(target)
      buses = @monitor.buses
      mixer = @monitor.mixer
      case target
      in String
        mixer.gain(buses[target]).to_f64
      in Audio::SendTarget
        mixer.sends(buses[target.bus]).find!(&.to_bus.==(buses[target.target])).gain.to_f64
      in Audio::InsertTarget
        mixer.effects(buses[target.bus])[target.index].control_value(target.param)
      end
    end

    # The saved position can differ from both the base mix and the sound
    # currently playing. Escape restores the latter without recalling a mix.
    private def snapshot_drag(bar, state, target, saved)
      start = nil.as(Float64?)
      state.on(:pointer_down) { |_| start = audition_value(target) }
      state.on(:pointer_move) do |event|
        event.defer { @monitor.preview_control(target, bar[U::Amount].value); nil } if state.pressed?
      end
      state.on(:pointer_cancel) do |event|
        event.defer do
          bar << U::Amount.new(saved)
          start.try { |value| @monitor.preview_control(target, value) }
          nil
        end
      end
      state.on(:pointer_up) do |event|
        event.defer do
          start.try { |value| @monitor.preview_control(target, value) } if bar[U::Amount]?.try(&.value) == saved
          nil
        end
      end
    end

    private def snapshot_value_panel(gui, name, target, base, saved)
      gui.row(gap: 6, align: :center, wrap: true, shrink: 0) do
        button(gui, "Hear base  #{base.round(4)}", "snapshot-hear-base") { hear_snapshot_value(target, base) }
        if saved
          button(gui, "Hear saved  #{saved.round(4)}", "snapshot-hear-saved") { hear_snapshot_value(target, saved) }
          button(gui, "Use base", "snapshot-use-base") { save_snapshot_value(name, target, base) }
          button(gui, "Exclude", "snapshot-exclude") { save_snapshot_value(name, target, nil) }
        else
          button(gui, "Include base value", "snapshot-include") { save_snapshot_value(name, target, base) }
        end
      end
      return unless saved
      low, high = 0.0, 1.0
      if target.is_a?(Audio::InsertTarget)
        _, _, low, high = INSERTS[target.type].find! { |row| row[0] == target.param }
      end
      slider(gui, "Saved", "snapshot-value", saved, {low, saved}.min, {high, saved}.max, snapshot: target) do |value|
        save_snapshot_value(name, target, value)
      end
      gui.row(gap: 6, align: :center, wrap: true, shrink: 0) do
        field = input(gui, "Snapshot value", "", caption: "Exact value", min_width: 92) { |_| }
        button(gui, "Set", "snapshot-set") do
          value = field.buffer.text.strip.to_f64?
          raise ArgumentError.new("Enter a finite number") unless value && value.finite?
          save_snapshot_value(name, target, value)
        end
      end
    end

    private def shape_panel(gui, name, target, override)
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Inherit", "curve-inherit", override.nil?) { save_curve(name, target, nil) }
        SHAPES.each do |label, preset|
          button(gui, label, "curve-preset:#{label}", preset == override) { save_curve(name, target, preset) }
        end
      end
      unless override
        gui.label("Uses the transition easing. Choose a shape to customize it.", color: MUTED, size: 11)
        return
      end
      shape_graph(gui, override) { |curve| save_curve(name, target, curve) }
      slider(gui, "Early handle", "curve-early", override.early) do |value|
        save_curve(name, target, Audio::MixCurve.new(value.to_f64, override.late, override.influence))
      end
      slider(gui, "Late handle", "curve-late", override.late) do |value|
        save_curve(name, target, Audio::MixCurve.new(override.early, value.to_f64, override.influence))
      end
      slider(gui, "Influence", "curve-influence", override.influence) do |value|
        save_curve(name, target, Audio::MixCurve.new(override.early, override.late, value.to_f64))
      end
    end

    private def shape_graph(gui, curve, &commit : Audio::MixCurve ->)
      graph = gui.panel(height: 100, shrink: 0, box: CARD)
      graph << U::Interactive.new
      graph << U::Semantics.new(:slider, "Drag the early or late handle vertically", test_id: "sound-control-curve")
      state = graph[U::Interactive].state
      first = nil.as(Bool?)
      draft = curve
      graph << U::ContentPaint.new do |canvas, width, height|
        paint_shape(canvas, width, height, draft)
      end
      gui.label(size: 11, color: MUTED) { "Drag either handle  ·  #{(100 * draft.apply(0.5)).round(1)}% at halfway with linear easing" }
      state.on(:pointer_down) do |event|
        first = event.local_position.try { |point| point[0] < event.target_width / 2 }
      end
      state.on(:pointer_move) do |event|
        next if first.nil?
        point = event.local_position || next
        value = (1.0 - (point[1] - 6) / 88.0).clamp(0.0, 1.0)
        draft = Audio::MixCurve.new(first ? value : curve.early, first ? curve.late : value, curve.influence)
      end
      state.on(:pointer_cancel) { |_| first = nil; draft = curve }
      state.on(:pointer_up) do |event|
        next if first.nil?
        first = nil
        event.defer { commit.call(draft); nil } unless draft == curve
      end
    end

    private def paint_shape(canvas, width, height, curve)
      w = width - 12
      h = height - 12
      return if w <= 0 || h <= 0
      {curve.early, curve.late}.each_with_index do |value, i|
        x = 6 + w * (i + 1) / 3
        quad(canvas, x, 6, 1, h, MUTED)
        quad(canvas, x - 4, 6 + h * (1 - value) - 4, 8, 8, PRIMARY)
      end
      121.times do |i|
        t = i / 120.0
        x = 6 + w * t
        quad(canvas, x, 6 + (1 - t) * h, 2, 1, MUTED) if i % 3 == 0
        quad(canvas, x, 5 + (1 - curve.apply(t)) * h, w / 120 + 1, 2, SIGNAL)
      end
    end
  end
end
