module Garnet::Editor
  class SoundMode
    private def sync_distance(file)
      profile = file && file.kind == "falloff" ? Audio::Falloff.from_json(file.document.tree) : Audio::Falloff.new
      @monitor.place(falloff: profile) if profile != @monitor.falloff
    end

    private def spatial_snapshot
      gain, pan = @monitor.spatial
      {x: @monitor.x, y: @monitor.y, range: @monitor.range, obstruction: @monitor.obstruction,
       gain: gain, pan: pan, falloff: @monitor.falloff.to_json_any}
    end

    private def distance_controls(gui)
      profile = @monitor.falloff
      section(gui, "Distance profile")
      slider(gui, "Inner radius %", "inner", profile.inner * 100, 0, 99, 1) do |percent|
        edit({op: "set_inner", value: percent.to_f64 / 100})
      end
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Squared", "distance-reset", profile.curve.nil?) { edit({op: "reset_curve"}) }
        SHAPES.each do |name, preset|
          label = {"Early" => "Carry", "Late" => "Drop fast"}.fetch(name, name)
          button(gui, label, "distance:#{name}", preset == profile.curve) { distance_curve(preset) }
        end
      end
      if curve = profile.curve
        slider(gui, "Near handle", "near", curve.late) do |value|
          distance_curve(Audio::MixCurve.new(curve.early, value.to_f64, curve.influence))
        end
        slider(gui, "Far handle", "far", curve.early) do |value|
          distance_curve(Audio::MixCurve.new(value.to_f64, curve.late, curve.influence))
        end
        slider(gui, "Influence", "distance-weight", curve.influence) do |value|
          distance_curve(Audio::MixCurve.new(curve.early, curve.late, value.to_f64))
        end
      end
    end

    private def distance_curve(shape)
      edit({op: "set_curve", value: shape.to_json_any})
    end

    private def distance_panel(gui)
      section(gui, "Gain by distance")
      gui.label("Drag across the graph to move the source straight ahead.", size: 12, color: MUTED)
      graph = gui.panel(height: 210, shrink: 0, box: CARD)
      graph << U::Interactive.new
      graph << U::Semantics.new(:slider, "Audition distance", test_id: "sound-distance")
      graph << U::ContentPaint.new do |canvas, width, height|
        draw_distance(canvas, width, height)
      end
      state = graph[U::Interactive].state
      {U::EventKind::PointerDown, U::EventKind::PointerMove}.each do |kind|
        state.on(kind) do |event|
          next unless kind.pointer_down? || state.pressed?
          point = event.local_position || next
          next unless event.target_width > 0
          ratio = (point[0] / event.target_width).clamp(0_f32, 1_f32)
          event.defer { @monitor.place(0_f32, -ratio * @monitor.range); nil }
        end
      end
      gui.row(align: :center, shrink: 0) do
        gui.label("0  ·  Full gain", size: 11, color: MUTED)
        gui.spacer
        gui.label(size: 11, color: MUTED) { "Full to #{(@monitor.falloff.inner * @monitor.range).round(2)} units" }
        gui.spacer
        gui.label(size: 11, color: MUTED) { "Silent at #{@monitor.range.round(1)}" }
      end
      gui.label(size: 13, color: SIGNAL) do
        distance = ::Math.hypot(@monitor.x, @monitor.y)
        "#{distance.round(2)} units  ·  #{(100 * @monitor.spatial[0]).round(1)}% gain"
      end
      gui.label("Preview range and position are temporary.", size: 11, color: MUTED)
    end

    private def draw_distance(canvas, width, height)
      profile = @monitor.falloff
      h = height - 12
      1.upto(3) { |i| quad(canvas, 0, 6 + h * i / 4, width, 1, TRACK) }
      quad(canvas, profile.inner * width, 0, 1, height, MUTED)
      previous = 6.0
      1.upto(180) do |i|
        ratio = i / 180.0
        y = 6 + h * (1 - profile.gain(ratio))
        quad(canvas, (i - 1) * width / 180, previous - 1, width / 180 + 1, y - previous + 2, SIGNAL)
        previous = y
      end
      distance = ::Math.hypot(@monitor.x, @monitor.y) / @monitor.range
      x = distance.clamp(0.0, 1.0) * width
      quad(canvas, x.clamp(0.0, {0.0, width - 1}.max), 0, 1, height, PRIMARY)
      quad(canvas, (x - 4).clamp(0.0, {0.0, width - 8}.max), 2 + h * (1 - profile.gain(distance.to_f64)), 8, 8, PRIMARY)
    end
  end
end
