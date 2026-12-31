module Garnet::Editor
  class SoundMode
    private record Band, title : String, frequency : String, gain : String?
    private record BandDrag, band : Band, x : Float32, y : Float32, frequency : Float64, gain : Float64?
    private PLOT_HEIGHT = 128
    private PLOT_RANGE  = PLOT_HEIGHT - 32

    private def filter_bands(filter)
      if filter.is_a?(Audio::EQFilter)
        return %w[low mid high].map { |name| Band.new(name.capitalize, "#{name}_freq_hz", "#{name}_gain_db") }
      end
      gain = "gain_db" if filter.mode.in?(Audio::BiquadFilter::Mode::Peaking, Audio::BiquadFilter::Mode::LowShelf, Audio::BiquadFilter::Mode::HighShelf)
      [Band.new("Cutoff", "cutoff_hz", gain)]
    end

    private def filter_plot(gui, key, effect, index)
      case filter = @monitor.mixer.effects(@monitor.buses[key])[index]
      when Audio::EQFilter
        filter_chart(gui, key, effect, index, filter)
      when Audio::BiquadFilter
        filter_chart(gui, key, effect, index, filter)
      end
    end

    private def filter_chart(gui, key, effect, index, filter)
      mixer = @monitor.mixer
      bands = filter_bands(filter)
      hint = bands.first.gain ? "Drag for frequency and gain" : "Drag horizontally for cutoff"
      chart = gui.panel(height: PLOT_HEIGHT, shrink: 0, box: CARD)
      chart << U::Semantics.new(:slider, "#{effect.type} response in dB. #{hint}", test_id: "sound-eq:#{index}")
      active = nil.as(Band?)
      # The audition mixer is owned by this thread. Read the same controls
      # heard during slider previews, snapshot fades and parameter changes.
      previous = nil.as(UInt64?)
      curve = nil.as(Garnet::Vector::Path?)
      chart << U::ContentPaint.new do |canvas, width, _|
        next if width <= 96
        stamp = INSERTS[effect.type].reduce(width.hash) { |memo, row| {memo, filter.control_value(row[0])}.hash }
        if stamp != previous
          curve = filter_curve(width, filter, mixer.sample_rate, bands)
          previous = stamp
        end
        curve.try { |path| paint_filter(canvas, width, filter, path, bands, active) }
      end
      gui.label(size: 11, color: MUTED) do
        if band = active
          gain = band.gain.try { |name| " · #{filter.control_value(name).round(2)} dB" }
          "#{band.title} · #{filter.control_value(band.frequency).round.to_i} Hz#{gain}"
        else
          filter.bypassed? ? "Bypassed · #{hint}" : hint
        end
      end
      bind_filter(chart, key, effect, index, filter, bands) { |band| active = band }
    end

    private def filter_x(frequency, width)
      32_f32 + (width - 44) * (::Math.log10(frequency / 20.0) / 3).clamp(0.0, 1.0).to_f32
    end

    private def filter_y(gain)
      10_f32 + PLOT_RANGE * (24 - gain.clamp(-24.0, 24.0)).to_f32 / 48
    end

    private def band_position(filter, band, width)
      gain = band.gain.try { |name| filter.control_value(name) } || 0.0
      {filter_x(filter.control_value(band.frequency), width), filter_y(gain)}
    end

    private def pick_band(event, filter, bands)
      width = event.target_width
      return if width <= 96
      point = event.local_position || return
      best = 12_f32 ** 2
      selected = nil
      bands.each do |band|
        x, y = band_position(filter, band, width)
        distance = (point[0] - x) ** 2 + (point[1] - y) ** 2
        next if distance > best
        best = distance
        selected = BandDrag.new(band, point[0], point[1], filter.control_value(band.frequency), band.gain.try { |name| filter.control_value(name) })
      end
      selected
    end

    private def bind_filter(chart, key, effect, index, filter, bands, &highlight : Band? ->)
      file = current || return
      revision = file.document.revision
      monitor = @monitor
      chart << U::Interactive.new
      state = chart[U::Interactive].state
      drag = nil.as(BandDrag?)
      state.on(:pointer_down) do |event|
        drag = pick_band(event, filter, bands)
        highlight.call(drag.try(&.band))
      end
      state.on(:pointer_move) do |event|
        values = drag.try { |start| filter_values(start, event, effect.type) } || next
        event.defer do
          preview_band(key, index, effect.type, values) if @monitor.same?(monitor) && file.document.revision == revision
          nil
        end
      end
      {U::EventKind::PointerCancel, U::EventKind::PointerUp}.each do |kind|
        state.on(kind) do |event|
          drag.try do |start|
            drag = nil
            highlight.call(nil)
            values = filter_values(start, event, effect.type, kind.pointer_cancel?)
            event.defer do
              if @monitor.same?(monitor) && file.document.revision == revision
                preview_band(key, index, effect.type, values)
                if kind.pointer_up? && current == file
                  commit_band(key, index, effect, start, values)
                end
              end
              nil
            end
          end
        end
      end
    end

    private def filter_values(start, event, type, cancel = false)
      frequency = start.frequency
      gain = start.gain
      band = start.band
      if !cancel && (point = event.local_position) && event.target_width > 96
        dx, dy = point[0] - start.x, point[1] - start.y
        unless dx.zero?
          frequency = limit_band(type, band.frequency, (frequency * 10.0 ** (3.0 * dx / (event.target_width - 44))).round)
        end
        if gain && (name = band.gain) && !dy.zero?
          gain = limit_band(type, name, (gain - dy * 48.0 / PLOT_RANGE).round(2))
        end
      end
      values = {band.frequency => frequency}
      values[name] = gain if gain && (name = band.gain)
      values
    end

    private def limit_band(type, name, value)
      _, _, low, high = INSERTS[type].find! { |row| row[0] == name }
      value.clamp(low, high)
    end

    private def preview_band(key, index, type, values)
      filter = @monitor.mixer.effects(@monitor.buses[key])[index]
      values.each do |name, value|
        next if filter.control_value(name) == value
        @monitor.preview_control(Audio::InsertTarget.new(key, index, type, name), value)
      end
    end

    private def commit_band(key, index, effect, start, values)
      values.reject! { |name, value| value == (name == start.band.frequency ? start.frequency : start.gain) }
      return if values.empty?
      item = effect.to_json_any.clone
      values.each { |name, value| item["params"].as_h[name] = JSON::Any.new(value) }
      edit({op: "set_effect", bus: key, index: index, effect: item})
    end

    private def filter_curve(width, filter, rate, bands)
      steps = (width - 44).ceil.to_i.clamp(96, 1024)
      frequencies = Array.new(steps + 1) { |i| 20.0 * 10.0 ** (3.0 * i / steps) }
      # A deep, narrow notch can otherwise disappear between pixels.
      bands.each do |band|
        center = filter.control_value(band.frequency)
        frequencies << center if (20..20000).includes?(center)
      end
      frequencies.sort!.uniq!
      Garnet::Vector::Path.build do |path|
        path.move_to(32, filter_y(filter.response_db(20, rate)))
        frequencies.each_with_index do |frequency, i|
          next if i.zero?
          path.line_to(filter_x(frequency, width), filter_y(filter.response_db(frequency, rate)))
        end
      end
    end

    private def paint_filter(canvas, width, filter, curve, bands, active)
      span = width - 44
      {24, 12, 0, -12, -24}.each do |level|
        y = filter_y(level)
        quad(canvas, 32, y, span, 1, level.zero? ? MUTED : ScopeDraw::GRID_LINE)
        ScopeDraw.draw_text(canvas, context.font, level.to_s, 4_f32, y - 5, 26_f32, color: MUTED)
      end
      {20, 100, 1000, 10000, 20000}.each do |frequency|
        next if frequency == 10000 && span < 340
        x = filter_x(frequency, width)
        quad(canvas, x, 10, 1, PLOT_RANGE, ScopeDraw::GRID_LINE)
        label = frequency >= 1000 ? "#{frequency // 1000}k" : frequency.to_s
        ScopeDraw.draw_text(canvas, context.font, label, x - 9, PLOT_RANGE + 13_f32, 32_f32, color: MUTED)
      end
      canvas.stroke(curve, filter.bypassed? ? MUTED : SIGNAL, Garnet::Vector::Stroke.new(width: 1.5))
      bands.each do |band|
        x, y = band_position(filter, band, width)
        canvas.fill(Garnet::Vector::Path.circle(x, y, 6), TRACK)
        canvas.fill(Garnet::Vector::Path.circle(x, y, band == active ? 5 : 4), PRIMARY)
      end
    end
  end
end
