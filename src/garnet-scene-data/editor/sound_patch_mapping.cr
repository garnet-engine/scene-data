module Garnet::Editor
  class SoundMode
    # Preview the authored default before adding any wires. The two endpoints
    # follow source order even when the destination runs backwards.
    private def mapping_preview(bounds, pin, first, last, curve)
      low = first.buffer.text.strip.to_f64?
      high = last.buffer.text.strip.to_f64?
      power = curve.buffer.text.strip.to_f64?
      range = pin.min..pin.max
      return "Check target range" unless low && high && range.includes?(low) && range.includes?(high)
      return "Curve must be 0.1 to 8" unless power && 0.1 <= power <= 8
      fraction = (bounds[:value] - bounds[:minimum]) / (bounds[:maximum] - bounds[:minimum])
      value = Audio::PatchSource.adsr_level(low, high, fraction, power)
      "Default  ·  #{bounds[:value]} → #{value.round(4)}"
    end

    private def mapping_chart(gui, node)
      _, first, last, low, high, power = node.values
      modulated = node.inputs[1..].any? { |index| index >= 0 }
      midpoint = first == last ? low : Audio::PatchSource.adsr_level(low, high, 0.5, power)
      caption = "Midpoint  ·  #{((first + last) / 2).round(4)} → #{midpoint.round(4)}"
      label = "#{first} to #{last} maps to #{low} to #{high}. #{caption}"
      chart = gui.panel(height: 82, shrink: 0, box: CARD)
      chart << U::Semantics.new(:image, modulated ? "Base values: #{label}" : label, test_id: "sound-map-curve")
      chart << U::ContentPaint.new { |canvas, width, height| paint_mapping(canvas, width, height, node.values) }
      gui.label(caption, size: 11, color: SIGNAL)
      gui.label("Base values · before modulation", size: 11, color: MUTED) if modulated
    end

    # X increases left to right, even if the input endpoints are reversed.
    private def paint_mapping(canvas, width, height, values)
      return if width <= 12 || height <= 12
      _, first, last, low, high, power = values
      span = width - 12.0
      rise = height - 12.0
      quad(canvas, width / 2, 6, 1, rise, TRACK)
      quad(canvas, 6, height / 2, span, 1, TRACK)
      path = Garnet::Vector::Path.build do |line|
        0.upto(64) do |i|
          t = i / 64
          fraction = first > last ? 1 - t : t
          level = Audio::PatchSource.adsr_level(low, high, fraction, power)
          scaled = first == last || high == low ? 0.5 : (level - {low, high}.min) / (high - low).abs
          x = 6 + t * span
          y = 6 + rise * (1 - scaled)
          i.zero? ? line.move_to(x, y) : line.line_to(x, y)
        end
      end
      canvas.stroke(path, SIGNAL, Garnet::Vector::Stroke.new(width: 2))
    end
  end
end
