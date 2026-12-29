module Garnet::Editor
  class SoundMode
    @curve_snapshot : String?
    @curve_target : Audio::MixTarget?

    private SHAPES = {
      "Linear" => Audio::MixCurve.new(1.0 / 3, 2.0 / 3),
      "Smooth" => Audio::MixCurve.new(0.0, 1.0),
      "Early"  => Audio::MixCurve.new(1.0, 1.0),
      "Late"   => Audio::MixCurve.new(0.0, 0.0),
    }

    private def snapshot_curves(gui, name, snapshot)
      controls = {} of Audio::MixTarget => String
      snapshot.bus_gains.each_key { |bus| controls[bus] = "Gain" }
      snapshot.sends.each_key { |key| controls[key] = "Send → #{key.target}" }
      snapshot.inserts.each_key { |key| controls[key] = "#{key.index + 1} · #{key.type} / #{key.param}".tr("_", " ") }
      if controls.empty?
        gui.label("Update this snapshot to capture controls.", color: MUTED, size: 11)
        return
      end
      buses = controls.keys.map { |key| control_bus(key) }.uniq!
      bus = buses.includes?(@route) ? @route : buses.first
      controls.select! { |key, _| control_bus(key) == bus }
      selected = @curve_target
      target = selected && controls.has_key?(selected) ? selected : controls.keys.first
      gui.column(padding: 8, gap: 6, shrink: 0, box: CARD) do
        section(gui, "Transition into #{name}")
        gui.row(gap: 4, wrap: true, shrink: 0) do
          buses.each do |id|
            button(gui, id, "curve-bus:#{id}", id == bus) { @curve_target = nil; choose_item(id) }
          end
        end
        gui.row(gap: 4, wrap: true, shrink: 0) do
          controls.each do |key, label|
            title = snapshot.curves.has_key?(key) ? "#{label} •" : label
            button(gui, title, "curve-control:#{label}", key == target) { @curve_target = key; @seen = nil }
          end
        end
        shape_panel(gui, name, target, snapshot.curves[target]?)
      end
    end

    private def control_bus(target)
      target.is_a?(String) ? target : target.bus
    end

    private def save_curve(name, target, curve)
      control = case target
                in String              then {kind: "gain", bus: target}
                in Audio::SendTarget   then {kind: "send", bus: target.bus, target: target.target}
                in Audio::InsertTarget then {kind: "insert", bus: target.bus, index: target.index, type: target.type, param: target.param}
                end
      edit({op: "set_snapshot_curve", name: name, control: control, curve: curve.try(&.to_json_any)})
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
