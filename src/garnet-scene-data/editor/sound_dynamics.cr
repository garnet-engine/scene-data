module Garnet::Editor
  class SoundMode
    private def dynamics_reading(processor)
      return Audio::DynamicsMeter.new if @monitor.previewing_take? || @monitor.patch_preview || (!@monitor.playing? && @monitor.tracks.empty?)
      processor.dynamics_meter
    end

    private def dynamics_snapshot(bus)
      @monitor.mixer.effects(bus).each_with_index.compact_map do |effect, index|
        next unless effect.is_a?(Audio::DynamicsEffect)
        meter = dynamics_reading(effect)
        {index: index, type: effect.control_type, bypassed: effect.bypassed?,
         input_peak: meter.input_peak, output_peak: meter.output_peak, reduction_db: meter.reduction_db}
      end.to_a
    end

    private def dynamics_panel(gui, key, effect, index, processor)
      limiter = effect.type.ends_with?("limiter")
      param = limiter ? "ceiling_db" : "threshold_db"
      label = limiter ? "Ceiling" : "Threshold"
      gui.label(size: 11, color: MUTED) do
        "#{label}  #{processor.control_value(param).round(1)} dB  ·  Drag to adjust"
      end
      chart = gui.panel(height: 138, shrink: 0, box: CARD)
      chart << U::Semantics.new(:slider, "#{label} on input/output curve in dB", test_id: "sound-dynamics:#{index}")
      chart << U::ContentPaint.new do |canvas, width, _|
        paint_transfer(canvas, width, processor, param) if width >= 112
      end
      bind_threshold(chart, key, effect, index, processor, param)
      meter = gui.panel(height: 51, shrink: 0)
      meter << U::Semantics.new(:image, "Input and output peaks and gain reduction", test_id: "sound-reduction:#{index}")
      meter << U::ContentPaint.new do |canvas, width, _|
        reading = dynamics_reading(processor)
        dynamics_level(canvas, width, "In", 0_f32, reading.input_peak)
        dynamics_level(canvas, width, "Out", 17_f32, reading.output_peak)
        amount = reading.reduction_db
        dynamics_bar(canvas, width, "Cut", 34_f32, (amount / 24).clamp(0.0, 1.0), "#{amount.round(1)} dB", PRIMARY, true)
      end
    end

    private def bind_threshold(chart, key, effect, index, processor, param)
      file = current || return
      revision = file.document.revision
      monitor = @monitor
      control = Audio::InsertTarget.new(key, index, effect.type, param)
      chart << U::Interactive.new
      state = chart[U::Interactive].state
      previous = nil.as(Float64?)
      {U::EventKind::PointerDown, U::EventKind::PointerMove, U::EventKind::PointerUp, U::EventKind::PointerCancel}.each do |kind|
        state.on(kind) do |event|
          previous = processor.control_value(param) if kind.pointer_down?
          previous.try do |start|
            previous = nil if kind.pointer_up? || kind.pointer_cancel?
            value = threshold_at(event, effect.type, param, start)
            event.defer do
              if current == file && file.document.revision == revision && monitor.same?(@monitor)
                monitor.preview_control(control, value)
                if kind.pointer_up? && value != start
                  set_param(key, effect, index, param, JSON::Any.new(value))
                end
              end
              nil
            end
          end
        end
      end
    end

    private def threshold_at(event, type, param, previous)
      return previous if event.kind.pointer_cancel? || event.target_width < 112
      point = event.local_position || return previous
      db = (point[0].to_f64 - 32) * 60.0 / (event.target_width - 46) - 60.0
      limit_insert_control(type, param, db.round(1))
    end

    # Input spans -60..0 dBFS. Leave 12 dB above unity for makeup gain.
    private def transfer_x(level, width)
      32_f32 + (width - 46) * (level + 60).clamp(0, 60).to_f32 / 60
    end

    private def transfer_y(level)
      9_f32 + (12 - level).clamp(0, 72).to_f32 * 1.5_f32
    end

    private def paint_transfer(canvas, width, processor, param)
      {-60, -40, -20, 0}.each do |level|
        x, y = transfer_x(level, width), transfer_y(level)
        quad(canvas, x, 9, 1, 108, ScopeDraw::GRID_LINE)
        quad(canvas, 32, y, width - 46, 1, level.zero? ? MUTED : ScopeDraw::GRID_LINE)
        ScopeDraw.draw_text(canvas, context.font, level.to_s, 5_f32, y - 5, 25_f32, color: MUTED)
        ScopeDraw.draw_text(canvas, context.font, level.to_s, x - 8, 120_f32, 26_f32, color: MUTED)
      end
      ScopeDraw.draw_text(canvas, context.font, "+12", 5_f32, 4_f32, 25_f32, color: MUTED)
      reference = Garnet::Vector::Path.build do |path|
        path.move_to(32, transfer_y(-60))
        path.line_to(width - 14, transfer_y(0))
      end
      canvas.stroke(reference, MUTED, Garnet::Vector::Stroke.new(width: 1))
      curve = Garnet::Vector::Path.build do |path|
        path.move_to(32, transfer_y(processor.output_db(-60)))
        (-119).upto(0) do |half|
          level = half / 2.0
          path.line_to(transfer_x(level, width), transfer_y(processor.output_db(level)))
        end
      end
      canvas.stroke(curve, processor.bypassed? ? MUTED : SIGNAL, Garnet::Vector::Stroke.new(width: 2))
      threshold = processor.control_value(param)
      x = transfer_x(threshold, width)
      quad(canvas, x, 9, 1, 108, PRIMARY)
      canvas.fill(Garnet::Vector::Path.circle(x, transfer_y(processor.output_db(threshold)), 4), PRIMARY)
    end

    private def dynamics_level(canvas, width, label, y, peak)
      level = 20 * ::Math.log10(peak) if peak > 0
      fraction = level ? (1 + level / 60).clamp(0.0, 1.0) : 0.0
      text = level ? "#{level.round(1)} dB" : "−∞ dB"
      dynamics_bar(canvas, width, label, y, fraction, text, peak > 1 ? ScopeDraw::RED : SIGNAL)
    end

    private def dynamics_bar(canvas, width, label, y, fraction, text, color, reverse = false)
      return if width < 112
      span = width - 96
      fill = span * fraction
      ScopeDraw.draw_text(canvas, context.font, label, 2_f32, y, 26_f32, color: MUTED)
      quad(canvas, 32, y + 4, span, 5, TRACK)
      quad(canvas, reverse ? 32 + span - fill : 32, y + 4, fill, 5, color)
      ScopeDraw.draw_text(canvas, context.font, text, width - 58, y, 58_f32, color: color)
    end
  end
end
